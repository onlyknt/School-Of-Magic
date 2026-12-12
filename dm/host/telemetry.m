// Phase 0 & runtime telemetry spine (Mac / iOS): startup capability & hygiene check, 5-phase timeline slicing
// (os_signpost + dynamic StateReporting), and low-overhead 1 Hz telemetry.tsv off-thread writer.
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#undef I
#include <TargetConditionals.h>
#include <dispatch/dispatch.h>
#include <dlfcn.h>
#include <mach/mach.h>
#include <mach/mach_time.h>
#include <objc/message.h>
#include <os/lock.h>
#include <os/signpost.h>
#include <stdatomic.h>
#include <sys/resource.h>
#include <sys/sysctl.h>
#include <unistd.h>
#if TARGET_OS_IPHONE
#import <UIKit/UIKit.h>
#include <os/proc.h>
#endif
#include "dm.h"
#include "telemetry.h"
#define DM_PIPELINE_IMPLEMENTATION
#include "pipeline_telemetry.h"
#include "pipeline_telemetry.inc"

int proc_pid_rusage(int pid, int flavor, rusage_info_t *buffer);
int dm_thermal_now(void);
int dm_low_power_now(void);
__attribute__((weak)) int dm_thermal_now(void) { return (int)NSProcessInfo.processInfo.thermalState; }
__attribute__((weak)) int dm_low_power_now(void) { return NSProcessInfo.processInfo.lowPowerModeEnabled ? 1 : 0; }
__attribute__((weak)) void dm_fs_io_stats(dm_fs_io_stats_t *out) { if (out) memset(out, 0, sizeof *out); }
__attribute__((weak)) void dm_guest_file_stats(dm_gf_stats_t *out) { if (out) memset(out, 0, sizeof *out); }
__attribute__((weak)) void mtl_pso_telemetry(dm_mtl_telem_t *out) { if (out) memset(out, 0, sizeof *out); }
__attribute__((weak)) void dm_pipeline_pso_snapshot(uint64_t values[4]) { memset(values, 0, 4 * sizeof *values); }
__attribute__((weak)) void dm_memstat_start_late(void) {}
__attribute__((weak)) void dm_memstat_phase_sample(double t_s) { (void)t_s; }
__attribute__((weak)) void dm_memstat_flush(void) {}

static const char *const k_phase_names[6] = {
    "P0_BOOT", "P1_PREPARE", "P2_TITLE", "P3_LOAD_STREAM", "P4_SETTLED_GAMEPLAY", "P5_DONE"
};

typedef struct {
    double t_s;
    uint64_t frame;
    uint64_t footprint, avail, metal_alloc, metal_rec_ws, gfx_ledger, compressed, peak_fp;
    uint64_t disk_r, disk_w, log_w, pageins;
    dm_fs_io_stats_t fs;
    dm_gf_stats_t gf;
    dm_mtl_telem_t mtl;
    uint64_t proc_cpu_ns, proc_pcore_ns, gpu_util_ns, cpu_energy_nj;
    int thermal, low_power;
} snap_t;

static os_unfair_lock g_tlock = OS_UNFAIR_LOCK_INIT;
static _Atomic int g_cur_phase = DM_PHASE_BOOT;
static _Atomic int g_win_on;
static double g_win_load = -1, g_win_open = -1, g_win_close = -1;
static char g_shot_path[1024];
static _Atomic int g_shot_queued;
static FILE *g_tf;
static id<MTLDevice> g_tdev;
static snap_t g_last_snap;
static int g_have_snap;

static os_log_t g_poi;
static os_signpost_id_t g_sp_id;
static id g_sr_reporter;
static SEL g_sr_sel;

static char *resolve_ios_doc_path(const char *p) {
    if (!p || !*p) return NULL;
#if TARGET_OS_IPHONE
    if (*p != '/') {
        const char *home = getenv("HOME");
        if (home && *home) {
            size_t n = strlen(home) + strlen(p) + 16;
            char *out = malloc(n);
            if (out) snprintf(out, n, "%s/Documents/%s", home, p);
            return out;
        }
    }
#endif
    return strdup(p);
}

static void sysctl_str(const char *name, char *buf, size_t cap) {
    size_t n = cap ? cap - 1 : 0;
    if (!cap) return;
    buf[0] = 0;
    if (sysctlbyname(name, buf, &n, NULL, 0) == 0 && n < cap) buf[n] = 0;
    else buf[0] = 0;
}

static int sysctl_i32(const char *name) {
    int v = 0; size_t n = sizeof v;
    return sysctlbyname(name, &v, &n, NULL, 0) == 0 ? v : 0;
}

static void sr_init_once(void) {
    g_poi = os_log_create("org.nxnative.telemetry", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
    dlopen("/System/Library/Frameworks/StateReporting.framework/StateReporting", RTLD_LAZY | RTLD_LOCAL);
    Class cls = NSClassFromString(@"SRStateReporter");
    SEL init_sel = NSSelectorFromString(@"reporterForDomain:");
    g_sr_sel = NSSelectorFromString(@"reportTransitionToStateLabel:stableMetadata:volatileMetadata:");
    if (cls && [cls respondsToSelector:init_sel]) {
        id (*fn)(id, SEL, NSString *) = (id (*)(id, SEL, NSString *))objc_msgSend;
        id rep = fn(cls, init_sel, @"org.nxnative.phase");
        if (rep && [rep respondsToSelector:g_sr_sel]) g_sr_reporter = rep;
    }
}

static void sr_transition(const char *label, const char *detail, uint64_t frame) {
    if (!g_sr_reporter || !label) return;
    @autoreleasepool {
        NSDictionary *meta = @{
            @"game": @(DM_GAME_ID),
            @"detail": detail ? @(detail) : @"",
            @"frame": @(frame)
        };
        void (*fn)(id, SEL, NSString *, NSDictionary *, NSDictionary *) =
            (void (*)(id, SEL, NSString *, NSDictionary *, NSDictionary *))objc_msgSend;
        fn(g_sr_reporter, g_sr_sel, @(label), meta, nil);
    }
}

static void take_snap(snap_t *s) {
    memset(s, 0, sizeof *s);
    uint64_t now = now_ns();
    s->t_s = g_t0_ns && now >= g_t0_ns ? (now - g_t0_ns) / 1e9 : 0;
    s->frame = dm_nvn_frame_count();
    s->thermal = dm_thermal_now();
    if (s->thermal < 0) s->thermal = (int)NSProcessInfo.processInfo.thermalState;
    s->low_power = dm_low_power_now();

    task_vm_info_data_t vi = {0}; mach_msg_type_number_t vn = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &vn) == KERN_SUCCESS) {
        s->footprint = vi.phys_footprint;
        s->compressed = vi.compressed;
        s->gfx_ledger = vi.ledger_tag_graphics_footprint + vi.ledger_tag_graphics_footprint_compressed;
        if (vi.limit_bytes_remaining > 0) s->avail = vi.limit_bytes_remaining;
    }
#if TARGET_OS_IPHONE
    s->avail = os_proc_available_memory();
#endif
    struct rusage_info_v4 ru = {0};
    if (!proc_pid_rusage(getpid(), RUSAGE_INFO_V4, (rusage_info_t *)&ru)) {
        s->peak_fp = ru.ri_lifetime_max_phys_footprint;
        s->disk_r = ru.ri_diskio_bytesread;
        s->disk_w = ru.ri_diskio_byteswritten;
        s->log_w = ru.ri_logical_writes;
        s->pageins = ru.ri_pageins;
    }
    static mach_timebase_info_data_t tb;
    if (!tb.denom) mach_timebase_info(&tb);
    task_power_info_v2_data_t pw = {0}; mach_msg_type_number_t pn = TASK_POWER_INFO_V2_COUNT;
    if (tb.denom && task_info(mach_task_self(), TASK_POWER_INFO_V2, (task_info_t)&pw, &pn) == KERN_SUCCESS) {
        s->proc_cpu_ns = (pw.cpu_energy.total_user + pw.cpu_energy.total_system) * tb.numer / tb.denom;
        s->proc_pcore_ns = pw.task_ptime * tb.numer / tb.denom;
        s->gpu_util_ns = pw.gpu_energy.task_gpu_utilisation;
#if defined(__arm64__)
        s->cpu_energy_nj = pw.task_energy;
#endif
    }
    dm_fs_io_stats(&s->fs);
    dm_guest_file_stats(&s->gf);
    mtl_pso_telemetry(&s->mtl);
    if (!s->mtl.alloc_bytes && g_tdev) s->mtl.alloc_bytes = g_tdev.currentAllocatedSize;
    if (!s->mtl.rec_ws_bytes && g_tdev) s->mtl.rec_ws_bytes = g_tdev.recommendedMaxWorkingSetSize;
    s->metal_alloc = s->mtl.alloc_bytes;
    s->metal_rec_ws = s->mtl.rec_ws_bytes;
}

static void write_tsv_row_locked(const snap_t *s, dm_phase_id ph) {
    if (!g_tf) return;
    const double M = 1048576.0, G = 1073741824.0;
    uint64_t pso_wait_ns = s->mtl.sync_pso_ns + s->mtl.sync_lib_ns;
    uint64_t pipeline_pso[4] = {0};
    if (dm_pipeline_pso_snapshot) dm_pipeline_pso_snapshot(pipeline_pso);
    fprintf(g_tf,
            "%.3f\t%s\t%llu\t%d\t%d\t"
            "%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t%.1f\t"
            "%llu\t%llu\t%llu\t%llu\t"
            "%llu\t%llu\t%.3f\t%llu\t%llu\t%llu\t%llu\t"
            "%llu\t%llu\t%llu\t"
            "%.1f\t%.1f\t%.1f\t%.2f\t%.1f\t%.1f\t%.1f\t"
            "%.2f\t%.2f\t%.2f\t%.2f\t"
            "%llu\t%llu\t%.2f\t%llu\t%llu\t%llu\t%llu\n",
            s->t_s, k_phase_names[ph <= DM_PHASE_DONE ? ph : DM_PHASE_DONE], (unsigned long long)s->frame, s->thermal, s->low_power,
            s->footprint / M, s->avail / M, s->metal_alloc / M, s->metal_rec_ws / M, s->gfx_ledger / M, s->compressed / M, s->peak_fp / M,
            (unsigned long long)s->disk_r, (unsigned long long)s->disk_w, (unsigned long long)s->log_w, (unsigned long long)s->pageins,
            (unsigned long long)s->fs.romfs_pread_calls, (unsigned long long)s->fs.romfs_pread_bytes, s->fs.romfs_pread_ns / 1e6,
            (unsigned long long)s->fs.romfs_pread_max_us,
            (unsigned long long)s->fs.romfs_sz_small, (unsigned long long)s->fs.romfs_sz_mid, (unsigned long long)s->fs.romfs_sz_large,
            (unsigned long long)s->fs.save_write_calls, (unsigned long long)s->fs.save_write_bytes, (unsigned long long)s->fs.save_commits,
            s->gf.disk_bytes / M, s->gf.dirty_bytes / M, s->gf.punched_bytes / M, s->gf.free_imp_bytes / G,
            s->gf.ios_swap_used_bytes / M, s->gf.ios_swap_moved_bytes / M, s->mtl.metal_swap_used_bytes / M,
            s->proc_cpu_ns / 1e6, s->proc_pcore_ns / 1e6, s->gpu_util_ns / 1e6, s->cpu_energy_nj / 1e6,
            (unsigned long long)s->mtl.compiled, (unsigned long long)s->mtl.arch_hit, pso_wait_ns / 1e6,
            (unsigned long long)pipeline_pso[0], (unsigned long long)pipeline_pso[1],
            (unsigned long long)pipeline_pso[2], (unsigned long long)pipeline_pso[3]);
    fflush(g_tf);
}

static void *telemetry_thread(void *arg) {
    (void)arg;
    pthread_setname_np("dm.telemetry");
    pthread_set_qos_class_self_np(QOS_CLASS_UTILITY, 0);
    for (;;) {
        sleep(1);
        snap_t s; take_snap(&s);
        os_unfair_lock_lock(&g_tlock);
        dm_phase_id ph = (dm_phase_id)atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
        write_tsv_row_locked(&s, ph);
        os_unfair_lock_unlock(&g_tlock);
        if (ph >= DM_PHASE_DONE && !g_shot_path[0]) continue;
    }
    return NULL;
}

void dm_telemetry_start(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sr_init_once();
        const char *w = getenv("DM_TELEMETRY_WINDOW");
        if (w && *w) {
            double a = -1, b = -1, c = -1;
            int n = sscanf(w, "%lf,%lf,%lf", &a, &b, &c);
            if (n == 3 && a >= 0 && b > a && c > b) { g_win_load = a; g_win_open = b; g_win_close = c; atomic_store(&g_win_on, 1); }
            else if (n == 2 && a >= 0 && b > a) { g_win_open = a; g_win_close = b; atomic_store(&g_win_on, 1); }
            else LOG("[RED] DM_TELEMETRY_WINDOW='%s' invalid (expected load,open,close or open,close in seconds)", w);
        }
        const char *sh = getenv("DM_TELEMETRY_SHOT");
        if (sh && *sh) {
            char *rp = resolve_ios_doc_path(sh);
            if (rp) { strlcpy(g_shot_path, rp, sizeof g_shot_path); free(rp); }
        }
        const char *tp = getenv("DM_TELEMETRY");
        char pipeline_path[64];
        if (!tp && dm_pipeline_enabled()) {
            snprintf(pipeline_path, sizeof pipeline_path, "pipeline-telemetry-%d.tsv", getpid());
            tp = pipeline_path;
        }
        if (tp && *tp && strcmp(tp, "0") && strcmp(tp, "off")) {
            char *rp = resolve_ios_doc_path(tp);
            if (rp) {
                g_tf = fopen(rp, "w");
                if (!g_tf) LOG("[RED] telemetry: cannot open %s", rp);
                else {
                    setvbuf(g_tf, NULL, _IOFBF, 65536);
                    fprintf(g_tf, "# kind: dm-phase0-telemetry  clock: g_t0_ns\n"
                                  "t_s\tphase\tframe\tthermal\tlow_power\t"
                                  "phys_footprint_mb\tavail_mem_mb\tmetal_alloc_mb\tmetal_rec_ws_mb\tgfx_ledger_mb\tcompressed_mb\tlifetime_peak_fp_mb\t"
                                  "disk_read_bytes\tdisk_write_bytes\tlogical_write_bytes\tpageins\t"
                                  "romfs_pread_calls\tromfs_pread_bytes\tromfs_pread_ms\tromfs_pread_max_us\tromfs_sz_lt16k\tromfs_sz_16_256k\tromfs_sz_gt256k\t"
                                  "save_write_calls\tsave_write_bytes\tsave_commits\t"
                                  "gf_disk_mb\tgf_dirty_mb\tgf_punched_mb\tgf_free_gb\t"
                                  "ios_swap_used_mb\tios_swap_moved_mb\tmetal_swap_used_mb\t"
                                  "proc_cpu_ms\tproc_pcore_ms\tgpu_util_ms\tcpu_energy_mj\t"
                                  "pso_compiled\tpso_arch_hit\tpso_wait_ms\tnative_pso_create_ok\tnative_pso_create_fail\tarchive_lookup_attempt_hit\tarchive_lookup_attempt_miss\n");
                    fflush(g_tf);
                }
                free(rp);
            }
        }
        // Start initial P0_BOOT signpost & snapshot
        snap_t s; take_snap(&s);
        os_unfair_lock_lock(&g_tlock);
        g_last_snap = s; g_have_snap = 1;
        if (g_poi) {
            g_sp_id = os_signpost_id_generate(g_poi);
            os_signpost_interval_begin(g_poi, g_sp_id, "DmPhase", "%{public}s", k_phase_names[DM_PHASE_BOOT]);
        }
        sr_transition(k_phase_names[DM_PHASE_BOOT], "boot", 0);
        write_tsv_row_locked(&s, DM_PHASE_BOOT);
        os_unfair_lock_unlock(&g_tlock);

        if (g_tf) {
            pthread_t th;
            if (!pthread_create(&th, NULL, telemetry_thread, NULL)) pthread_detach(th);
        }
        dm_memstat_start_late();

        const char *ex = getenv("DM_EXIT_AFTER");
        if (ex && atof(ex) > 0) {
            double sec = atof(ex);
            LOG("[phase0] auto-exit scheduled in %.1f s (DM_EXIT_AFTER)", sec);
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(sec * (double)NSEC_PER_SEC)),
                           dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                               dm_host_shutdown("DM_EXIT_AFTER");
                           });
        }
    });
}

__attribute__((weak)) uint64_t dm_gfx_unbilled_wired_bytes(void) { return 0; }
static void dm_atexit_mem_log(void) {
    task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) memset(&vi, 0, sizeof vi);
#if TARGET_OS_IPHONE
    uint64_t avail = os_proc_available_memory(), unb = dm_gfx_unbilled_wired_bytes();
    uint64_t eff = avail > unb ? avail - unb : 0;
    LOG("[mem] exit snapshot: fp=%.1f MiB avail=%.1f MiB unbilled_wired=%.1f MiB eff_avail=%.1f MiB compressed=%.1f MiB",
        vi.phys_footprint / 1048576.0, avail / 1048576.0, unb / 1048576.0, eff / 1048576.0, vi.compressed / 1048576.0);
#else
    LOG("[mem] exit snapshot: fp=%.1f MiB compressed=%.1f MiB", vi.phys_footprint / 1048576.0, vi.compressed / 1048576.0);
#endif
}
void dm_telemetry_log_startup(void *mtl_device) {
    static int once;
    if (!once++) {
        atexit(dm_atexit_mem_log);
#if TARGET_OS_IPHONE
        static dispatch_source_t mp_src;
        mp_src = dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE, 0,
            DISPATCH_MEMORYPRESSURE_WARN | DISPATCH_MEMORYPRESSURE_CRITICAL,
            dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0));
        if (mp_src) {
            dispatch_source_set_event_handler(mp_src, ^{
                unsigned long f = dispatch_source_get_data(mp_src);
                task_vm_info_data_t vi; mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
                if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vi, &n) != KERN_SUCCESS) memset(&vi, 0, sizeof vi);
                uint64_t avail = os_proc_available_memory(), unb = dm_gfx_unbilled_wired_bytes();
                uint64_t eff = avail > unb ? avail - unb : 0;
                LOG("[mem] iOS memory pressure (%s%s): fp=%.1f MiB avail=%.1f MiB unbilled=%.1f MiB eff=%.1f MiB cmp=%.1f MiB",
                    (f & DISPATCH_MEMORYPRESSURE_CRITICAL) ? "CRITICAL" : "WARN",
                    (f & DISPATCH_MEMORYPRESSURE_WARN) && (f & DISPATCH_MEMORYPRESSURE_CRITICAL) ? "+WARN" : "",
                    vi.phys_footprint / 1048576.0, avail / 1048576.0, unb / 1048576.0, eff / 1048576.0, vi.compressed / 1048576.0);
                if (vi.phys_footprint > 4300ull << 20 && dm_ue_heap_used() > (1250ull << 20)) {   // Wave 8: return the UE zone's free pages before CRITICAL, off the replay thread, at most every 5 s
                    static _Atomic uint64_t last_relief;
                    uint64_t now = clock_gettime_nsec_np(CLOCK_MONOTONIC), prev = atomic_load_explicit(&last_relief, memory_order_relaxed);
                    if (now - prev > 5000000000ull && atomic_compare_exchange_weak_explicit(&last_relief, &prev, now, memory_order_relaxed, memory_order_relaxed))
                        dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{ dm_ue_zone_relief(); });
                }
            });
            dispatch_resume(mp_src);
        }
#endif
    }
    static _Atomic int logged;
    if (atomic_exchange(&logged, 1) || !mtl_device) return;
    id<MTLDevice> dev = (__bridge id<MTLDevice>)mtl_device;
    g_tdev = dev;

    char machine[64], model[64], osv[64], osb[64];
    sysctl_str("hw.machine", machine, sizeof machine);
    sysctl_str("hw.model", model, sizeof model);
    sysctl_str("kern.osproductversion", osv, sizeof osv);
    sysctl_str("kern.osversion", osb, sizeof osb);
    int ncpu = sysctl_i32("hw.logicalcpu");
    int pcpu = sysctl_i32("hw.perflevel0.logicalcpu");
    int ecpu = sysctl_i32("hw.perflevel1.logicalcpu");
    uint64_t ram = 0; { size_t n = sizeof ram; sysctlbyname("hw.memsize", &ram, &n, NULL, 0); }

    const char *arch = "";
    if ([dev respondsToSelector:@selector(architecture)] && dev.architecture) arch = dev.architecture.name.UTF8String ?: "";
    int apple9 = [dev supportsFamily:MTLGPUFamilyApple9] ? 1 : 0;
    int metal4 = [dev supportsFamily:MTLGPUFamilyMetal4] ? 1 : 0;
    int bc = dev.supportsBCTextureCompression ? 1 : 0;
    int rt = dev.supportsRaytracing ? 1 : 0;
    int rt_render = dev.supportsRaytracingFromRender ? 1 : 0;
    int m4fx_sp = [MTLFXSpatialScalerDescriptor respondsToSelector:@selector(supportsMetal4FX:)] && [MTLFXSpatialScalerDescriptor supportsMetal4FX:dev] ? 1 : 0;
    int m4fx_tp = [MTLFXTemporalScalerDescriptor respondsToSelector:@selector(supportsMetal4FX:)] && [MTLFXTemporalScalerDescriptor supportsMetal4FX:dev] ? 1 : 0;
    int m4fx_fi = [MTLFXFrameInterpolatorDescriptor respondsToSelector:@selector(supportsMetal4FX:)] && [MTLFXFrameInterpolatorDescriptor supportsMetal4FX:dev] ? 1 : 0;
    unsigned long max_tg = (unsigned long)dev.maxThreadgroupMemoryLength;

    int cap_plist = [[NSBundle.mainBundle objectForInfoDictionaryKey:@"MetalCaptureEnabled"] boolValue] ? 1 : 0;
    int cap_env = (getenv("MTL_CAPTURE_ENABLED") && atoi(getenv("MTL_CAPTURE_ENABLED")) != 0) || getenv("DM_GPU_CAPTURE") != NULL ? 1 : 0;
    int val_api = getenv("MTL_DEBUG_LAYER") && atoi(getenv("MTL_DEBUG_LAYER")) != 0 ? 1 : 0;
    int val_sh = getenv("MTL_SHADER_VALIDATION") && atoi(getenv("MTL_SHADER_VALIDATION")) != 0 ? 1 : 0;
    int hud = getenv("MTL_HUD_ENABLED") && atoi(getenv("MTL_HUD_ENABLED")) != 0 ? 1 : 0;

    int scr_w = 0, scr_h = 0, scr_hz = 0;
#if TARGET_OS_IPHONE
    UIScreen *sc = UIScreen.mainScreen;
    if (sc) {
        CGSize nb = sc.nativeBounds.size;
        scr_w = (int)nb.width; scr_h = (int)nb.height;
        scr_hz = (int)sc.maximumFramesPerSecond;
    }
#endif

    snap_t s; take_snap(&s);
    const double M = 1048576.0;
    LOG("[phase0] capability: machine=%s model=%s os=%s build=%s cpus=%d(P%d+E%d) ram_mib=%llu "
        "gpu=\"%s\" arch=%s apple9=%d metal4=%d bc=%d rt=%d rt_render=%d "
        "m4fx_spatial=%d m4fx_temporal=%d m4fx_interp=%d max_tg_kb=%lu pso4=%d "
        "rec_ws_mib=%.0f gpu_alloc_mib=%.1f footprint_mib=%.1f avail_mib=%.1f "
        "guest_file=%d gf_free_gb=%.1f thermal=%d low_power=%d hud=%d capture=%d validation=%d screen=%dx%d@%dHz",
        machine[0] ? machine : "unknown", model[0] ? model : "unknown",
        osv[0] ? osv : "unknown", osb[0] ? osb : "unknown",
        ncpu, pcpu, ecpu, (unsigned long long)(ram >> 20),
        dev.name ? dev.name.UTF8String : "unknown", arch[0] ? arch : "unknown",
        apple9, metal4, bc, rt, rt_render,
        m4fx_sp, m4fx_tp, m4fx_fi, max_tg >> 10, s.mtl.pso4_active,
        s.metal_rec_ws / M, s.metal_alloc / M, s.footprint / M, s.avail / M,
        s.gf.active, s.gf.free_imp_bytes / 1073741824.0,
        s.thermal, s.low_power, hud, cap_plist || cap_env, val_api || val_sh,
        scr_w, scr_h, scr_hz);

    if (g_tf && (cap_plist || cap_env || val_api || val_sh))
        LOG("[RED] [phase0] measurement hygiene warning: capture=%d (plist=%d env=%d) validation=%d (api=%d shader=%d) active while DM_TELEMETRY is recording",
            cap_plist || cap_env, cap_plist, cap_env, val_api || val_sh, val_api, val_sh);
}

void dm_telemetry_phase(dm_phase_id p, const char *detail) {
    if (p < DM_PHASE_BOOT || p > DM_PHASE_DONE) return;
    snap_t cur; take_snap(&cur);

    os_unfair_lock_lock(&g_tlock);
    int prev = atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    if ((int)p <= prev) {
        os_unfair_lock_unlock(&g_tlock);
        return;
    }
    atomic_store_explicit(&g_cur_phase, (int)p, memory_order_relaxed);

    snap_t base = g_have_snap ? g_last_snap : cur;
    g_last_snap = cur; g_have_snap = 1;

    if (g_poi) {
        if (g_sp_id != OS_SIGNPOST_ID_NULL && g_sp_id != 0)
            os_signpost_interval_end(g_poi, g_sp_id, "DmPhase");
        if (p < DM_PHASE_DONE) {
            g_sp_id = os_signpost_id_generate(g_poi);
            os_signpost_interval_begin(g_poi, g_sp_id, "DmPhase", "%{public}s", k_phase_names[p]);
        } else g_sp_id = 0;
    }
    sr_transition(k_phase_names[p], detail, cur.frame);
    write_tsv_row_locked(&cur, p);
    os_unfair_lock_unlock(&g_tlock);

    const double M = 1048576.0;
    double dt = cur.t_s - base.t_s;
    uint64_t df = cur.frame >= base.frame ? cur.frame - base.frame : 0;
    double d_dr = (cur.disk_r >= base.disk_r ? cur.disk_r - base.disk_r : 0) / M;
    double d_dw = (cur.disk_w >= base.disk_w ? cur.disk_w - base.disk_w : 0) / M;
    double d_lw = (cur.log_w >= base.log_w ? cur.log_w - base.log_w : 0) / M;
    uint64_t d_pi = cur.pageins >= base.pageins ? cur.pageins - base.pageins : 0;
    uint64_t d_rc = cur.fs.romfs_pread_calls >= base.fs.romfs_pread_calls ? cur.fs.romfs_pread_calls - base.fs.romfs_pread_calls : 0;
    double d_rb = (cur.fs.romfs_pread_bytes >= base.fs.romfs_pread_bytes ? cur.fs.romfs_pread_bytes - base.fs.romfs_pread_bytes : 0) / M;
    double d_rms = (cur.fs.romfs_pread_ns >= base.fs.romfs_pread_ns ? cur.fs.romfs_pread_ns - base.fs.romfs_pread_ns : 0) / 1e6;
    uint64_t d_pso = cur.mtl.compiled >= base.mtl.compiled ? cur.mtl.compiled - base.mtl.compiled : 0;
    uint64_t d_hit = cur.mtl.arch_hit >= base.mtl.arch_hit ? cur.mtl.arch_hit - base.mtl.arch_hit : 0;

    LOG("[phase0] phase %s -> %s at %.3fs (dt +%.3fs, frames +%llu, %s): "
        "footprint=%.1fMiB peak=%.1fMiB avail=%.1fMiB metal=%.1fMiB "
        "d_disk_r=%.1fMiB d_disk_w=%.1fMiB d_log_w=%.1fMiB d_pageins=%llu "
        "d_romfs=%.1fMiB/%llureads/%.1fms d_pso=+%llu(hit +%llu) gf_dirty=%.1fMiB swap=%.1f/%.1fMiB mswap=%.1fMiB thermal=%d",
        k_phase_names[prev], k_phase_names[p], cur.t_s, dt, (unsigned long long)df, detail ? detail : "-",
        cur.footprint / M, cur.peak_fp / M, cur.avail / M, cur.metal_alloc / M,
        d_dr, d_dw, d_lw, (unsigned long long)d_pi,
        d_rb, (unsigned long long)d_rc, d_rms,
        (unsigned long long)d_pso, (unsigned long long)d_hit,
        cur.gf.dirty_bytes / M,
        cur.gf.ios_swap_used_bytes / M, cur.gf.ios_swap_moved_bytes / M, cur.mtl.metal_swap_used_bytes / M,
        cur.thermal);

    dm_memstat_phase_sample(cur.t_s);
}

void dm_telemetry_tick_frame(uint64_t frame, double t_s) {
    int cur = atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    if (frame <= 1 && cur < DM_PHASE_TITLE) {
        dm_telemetry_phase(DM_PHASE_TITLE, "first_present");
        cur = atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    }
    if (!atomic_load_explicit(&g_win_on, memory_order_relaxed)) return;
    if (g_win_load >= 0 && t_s >= g_win_load && cur < DM_PHASE_LOAD_STREAM) {
        dm_telemetry_phase(DM_PHASE_LOAD_STREAM, "route_load_start");
        cur = atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    }
    if (g_win_open >= 0 && t_s >= g_win_open && cur < DM_PHASE_GAMEPLAY) {
        dm_telemetry_phase(DM_PHASE_GAMEPLAY, "window_open");
        cur = atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    }
    if (g_win_close >= 0 && t_s >= g_win_close && cur < DM_PHASE_DONE) {
        dm_telemetry_phase(DM_PHASE_DONE, "window_close");
        if (g_shot_path[0] && !atomic_exchange(&g_shot_queued, 1)) {
            LOG("[phase0] queueing post-window verification screenshot -> %s", g_shot_path);
            dm_gfx_shot_at(4, g_shot_path);
        }
    }
}

void dm_telemetry_flush_exit(const char *why) {
    dm_pipeline_transition_action(2); // close a pending manual interval as cancelled, never successful
    snap_t s; take_snap(&s);
    os_unfair_lock_lock(&g_tlock);
    dm_phase_id ph = (dm_phase_id)atomic_load_explicit(&g_cur_phase, memory_order_relaxed);
    if (g_poi && g_sp_id != OS_SIGNPOST_ID_NULL && g_sp_id != 0) {
        os_signpost_interval_end(g_poi, g_sp_id, "DmPhase");
        g_sp_id = 0;
    }
    write_tsv_row_locked(&s, ph);
    if (g_tf) fflush(g_tf);
    os_unfair_lock_unlock(&g_tlock);
    dm_memstat_flush();
    const double M = 1048576.0;
    LOG("[phase0] exit summary (%s) at %.3fs: phase=%s frame=%llu footprint=%.1fMiB peak=%.1fMiB avail=%.1fMiB "
        "metal=%.1fMiB disk_r=%.1fMiB disk_w=%.1fMiB log_w=%.1fMiB pageins=%llu "
        "romfs=%.1fMiB/%llureads/%.1fms save_commits=%llu thermal=%d",
        why ? why : "exit", s.t_s, k_phase_names[ph <= DM_PHASE_DONE ? ph : DM_PHASE_DONE],
        (unsigned long long)s.frame, s.footprint / M, s.peak_fp / M, s.avail / M, s.metal_alloc / M,
        s.disk_r / M, s.disk_w / M, s.log_w / M, (unsigned long long)s.pageins,
        s.fs.romfs_pread_bytes / M, (unsigned long long)s.fs.romfs_pread_calls, s.fs.romfs_pread_ns / 1e6,
        (unsigned long long)s.fs.save_commits, s.thermal);
}
