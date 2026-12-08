// Unreal console variables found by their registered names, and the texture streaming pool the profile's ue_texture_pool raises.
// The rewriter finds each TAutoConsoleVariable the host may write in main (dm/tools/ue_cvar.py: its static constructor's registration, in any Unreal 4 / 5 build) and names it in main's
// fixups (UE_CVAR:<name>); the object holds at +0x10 the pointer to the variable's value, the game thread's copy, then the render thread's. Called on every present (hle_nvn.c)
#include "hle.h"
#include <math.h>
#include <mach/mach.h>
#include <TargetConditionals.h>

static int rd(uint64_t a, void *out, size_t n) { vm_size_t got = 0; return a >= 0x1000 && vm_read_overwrite(mach_task_self(), (vm_address_t)a, n, (vm_address_t)out, &got) == KERN_SUCCESS && got == n; }

static uint8_t *ue_main_base(void) {
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) return g_mod[i].base;
    return NULL;
}

static void ue_cvar_write_i32(uint8_t *base, uint64_t off, int32_t target, const char *name, const char *src, int *nlog) {
    uint64_t val = 0;
    if (!off || !base || !rd((uint64_t)(uintptr_t)(base + off + 0x10), &val, sizeof val) || !val) return;
    for (int c = 0; c < 2; c++) {
        int32_t cur, *p = (int32_t *)(uintptr_t)(val + 4 * (uint64_t)c);
        if (!rd((uint64_t)(uintptr_t)p, &cur, sizeof cur) || cur == target) continue;
        uint32_t bits; memcpy(&bits, &target, sizeof bits);
        dm_guest_write_prepare(p, sizeof *p); __atomic_store_n((uint32_t *)p, bits, __ATOMIC_RELAXED);
        if (*nlog < 8) { (*nlog)++; LOG("main: Unreal %s (%s thread) %d → %d (%s)", name, c ? "render" : "game", cur, target, src); }
    }
}

static void ue_cvar_write_f32(uint8_t *base, uint64_t off, float target, int cap_only, const char *name, const char *src, int *nlog) {
    uint64_t val = 0;
    if (!off || !base || !rd((uint64_t)(uintptr_t)(base + off + 0x10), &val, sizeof val) || !val) return;
    for (int c = 0; c < 2; c++) {
        float cur, *p = (float *)(uintptr_t)(val + 4 * (uint64_t)c);
        if (!rd((uint64_t)(uintptr_t)p, &cur, sizeof cur)) continue;
        if (cap_only ? !(cur > target + 0.01f) : !(fabsf(cur - target) > 0.01f)) continue;
        uint32_t bits; memcpy(&bits, &target, sizeof bits);
        dm_guest_write_prepare(p, sizeof *p); __atomic_store_n((uint32_t *)p, bits, __ATOMIC_RELAXED);
        if (*nlog < 8) { (*nlog)++; LOG("main: Unreal %s (%s thread) %.1f → %.1f (%s)", name, c ? "render" : "game", cur, target, src); }
    }
}

// main's offset of the TAutoConsoleVariable registered under `name`, 0 if the rewriter found none (not an Unreal main, not one of ue_cvar.py's NAMES, or registered at two objects)
uint64_t dm_ue_cvar(const char *name) {
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main"))
        for (int k = 0; k < g_mod[i].n_ue_cvar; k++) if (!strcmp(g_mod[i].ue_cvar[k].name, name)) return g_mod[i].ue_cvar[k].off;
    return 0;
}

// ue_texture_pool: r.Streaming.PoolSize, the megabytes Unreal's texture streamer keeps resident; past it the streamer drops the top mips of the textures in view. The game's
// device profile sets it (DRAGON QUEST VII Reimagined: 200 on the Switch, 1000 on Windows) and the streaming manager reads it again whenever it changes. The host raises a smaller
// value the game sets to the target, whenever the game sets it back; a larger one, or -1 (no pool size: the engine sizes its pool otherwise), stays. The profile key applies on the
// Mac; on iOS only DM_UE_TEXTURE_POOL turns it on (Documents/env.txt), until an iPhone run shows the memory fits. DM_UE_TEXTURE_POOL=0 leaves the game's value.
// DM_UE_TEXTURE_POOL_MAX caps r.Streaming.PoolSize from above (clamping larger or -1 values down to the cap) to keep Unreal's streaming pool within tight device memory limits.
void dm_ue_cvar_tick(void) {
    static int state = -1, target, cap, nlog; static uint64_t obj_off; static const char *src, *csrc;
    static int gfx_init, dyn_set, dyn_val, dlss_set, dlss_val, rs_set, nlog_gfx;
    static float rs_pct;
    static uint64_t off_dyn, off_min_pct, off_max_pct, off_pct, off_dlss;

    if (!gfx_init) {
        gfx_init = 1;
        const char *dr = getenv("DM_DYNAMIC_RESOLUTION");
        if (dr && (!strcmp(dr, "0") || !strcmp(dr, "1"))) {
            off_dyn = dm_ue_cvar("r.DynamicRes.OperationMode");
            if (off_dyn) {
                dyn_set = 1; dyn_val = atoi(dr);
                LOG("main: Unreal r.DynamicRes.OperationMode at main+%#llx → %d (DM_DYNAMIC_RESOLUTION)", (unsigned long long)off_dyn, dyn_val);
            }
        }
        const char *rs = getenv("DM_RENDER_SCALE");
        if (rs) {
            char *end; float sc = strtof(rs, &end);
            if (end != rs && !*end && sc >= 0.5f && sc < 0.99f) {
                off_pct = dm_ue_cvar("r.ScreenPercentage");
                off_min_pct = dm_ue_cvar("r.DynamicRes.MinScreenPercentage");
                off_max_pct = dm_ue_cvar("r.DynamicRes.MaxScreenPercentage");
                if (off_pct || off_min_pct || off_max_pct) {
                    rs_set = 1; rs_pct = sc * 100.0f;
                    LOG("main: Unreal render scale → %.0f%% (DM_RENDER_SCALE)", rs_pct);
                }
            }
        }
        const char *dl = getenv("DM_UE_DLSS");
        if (dl && (!strcmp(dl, "0") || !strcmp(dl, "1"))) {
            off_dlss = dm_ue_cvar("r.NGX.DLSS.Enable");
            if (off_dlss) {
                dlss_set = 1; dlss_val = atoi(dl);
                LOG("main: Unreal r.NGX.DLSS.Enable at main+%#llx → %d (DM_UE_DLSS)", (unsigned long long)off_dlss, dlss_val);
            }
        }
    }

    uint8_t *base = ue_main_base();
    if (base) {
        if (dyn_set) ue_cvar_write_i32(base, off_dyn, dyn_val, "r.DynamicRes.OperationMode", "DM_DYNAMIC_RESOLUTION", &nlog_gfx);
        if (dlss_set) ue_cvar_write_i32(base, off_dlss, dlss_val, "r.NGX.DLSS.Enable", "DM_UE_DLSS", &nlog_gfx);
        if (rs_set) {
            int drs_on = dyn_set && dyn_val == 1;
            if (!drs_on) {
                ue_cvar_write_f32(base, off_pct, rs_pct, 0, "r.ScreenPercentage", "DM_RENDER_SCALE", &nlog_gfx);
                ue_cvar_write_f32(base, off_min_pct, rs_pct, 0, "r.DynamicRes.MinScreenPercentage", "DM_RENDER_SCALE", &nlog_gfx);
                ue_cvar_write_f32(base, off_max_pct, rs_pct, 0, "r.DynamicRes.MaxScreenPercentage", "DM_RENDER_SCALE", &nlog_gfx);
            } else {
                ue_cvar_write_f32(base, off_max_pct, rs_pct, 1, "r.DynamicRes.MaxScreenPercentage", "DM_RENDER_SCALE", &nlog_gfx);
            }
        }
    }

    if (!state) return;
    if (state < 0) {
        state = 0;
        const char *e = getenv("DM_UE_TEXTURE_POOL");
        const char *ecap = getenv("DM_UE_TEXTURE_POOL_MAX");
        target = e ? atoi(e) : TARGET_OS_IPHONE ? 0 : DM_GAME_UE_TEXTURE_POOL; src = e ? "DM_UE_TEXTURE_POOL" : "game profile ue_texture_pool";
        cap = ecap ? atoi(ecap) : 0; csrc = "DM_UE_TEXTURE_POOL_MAX";
        if (cap > 0 && target > cap) target = cap;
        if (target <= 0 && cap <= 0) { if (DM_GAME_UE_TEXTURE_POOL) LOG("main: Unreal r.Streaming.PoolSize left as the game sets it (%s)", e ? src : "iOS without DM_UE_TEXTURE_POOL"); return; }
        obj_off = dm_ue_cvar("r.Streaming.PoolSize");
        if (!obj_off) { LOG("[RED] main: Unreal r.Streaming.PoolSize not found in main by the rewriter (ue_cvar.py; %s %d MB not applied)", target > 0 ? src : csrc, target > 0 ? target : cap); return; }
        if (target > 0 && cap > 0) LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, clamped to [%d, %d] MB (%s / %s)", (unsigned long long)obj_off, target, cap, src, csrc);
        else if (cap > 0) LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, capped at %d MB (%s)", (unsigned long long)obj_off, cap, csrc);
        else LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, raised to %d MB (%s)", (unsigned long long)obj_off, target, src);
        state = 1;
    }
    uint64_t val;
    if (!base || !rd((uint64_t)(uintptr_t)(base + obj_off + 0x10), &val, sizeof val) || !val) return;   // not created yet
    for (int c = 0; c < 2; c++) {
        int32_t cur, *p = (int32_t *)(uintptr_t)(val + 4 * (uint64_t)c);
        if (!rd((uint64_t)(uintptr_t)p, &cur, sizeof cur)) continue;
        if (cap > 0 && (cur > cap || cur < 0)) {
            dm_guest_write_prepare(p, sizeof *p); __atomic_store_n(p, cap, __ATOMIC_RELAXED);
            if (nlog < 8) { nlog++; LOG("main: Unreal r.Streaming.PoolSize (%s thread) %d → %d MB (%s)", c ? "render" : "game", cur, cap, csrc); }
        } else if (target > 0 && cur > 0 && cur < target) {
            uint32_t bits; memcpy(&bits, &target, sizeof bits);
        dm_guest_write_prepare(p, sizeof *p); __atomic_store_n((uint32_t *)p, bits, __ATOMIC_RELAXED);
            if (nlog < 8) { nlog++; LOG("main: Unreal r.Streaming.PoolSize (%s thread) %d → %d MB (%s)", c ? "render" : "game", cur, target, src); }
        }
    }
}
