// Phase 0 & runtime telemetry spine (Mac / iOS): capability header, 5-phase state machine, os_signpost + StateReporting, and 1 Hz telemetry.tsv.
#pragma once
#include <stddef.h>
#include <stdint.h>

typedef enum {
    DM_PHASE_BOOT = 0,
    DM_PHASE_PREPARE = 1,
    DM_PHASE_TITLE = 2,
    DM_PHASE_LOAD_STREAM = 3,
    DM_PHASE_GAMEPLAY = 4,
    DM_PHASE_DONE = 5
} dm_phase_id;

typedef struct {
    uint64_t romfs_open_ns, romfs_entries;
    uint64_t romfs_opens, romfs_zs_opens;
    uint64_t romfs_pread_calls, romfs_pread_bytes, romfs_pread_ns, romfs_pread_max_us;
    uint64_t romfs_sz_small, romfs_sz_mid, romfs_sz_large;   // <16 KiB, 16..256 KiB, >256 KiB
    uint64_t save_write_calls, save_write_bytes, save_commits, save_commit_ns;
} dm_fs_io_stats_t;

typedef struct {
    int active;
    uint64_t chunk_bytes, disk_bytes, dirty_bytes, punched_bytes, free_bytes, free_imp_bytes;
    uint64_t ios_swap_used_bytes, ios_swap_moved_bytes;
} dm_gf_stats_t;

typedef struct {
    uint64_t compiled, arch_hit, reused, spec;
    uint64_t sync_pso_n, sync_lib_n, sync_pso_ns, sync_lib_ns;
    uint64_t alloc_bytes, rec_ws_bytes, metal_swap_used_bytes;
    int pso4_active;
} dm_mtl_telem_t;

void dm_telemetry_start(void);
void dm_telemetry_log_startup(void *mtl_device);
void dm_telemetry_phase(dm_phase_id p, const char *detail);
void dm_telemetry_tick_frame(uint64_t frame, double t_s);
void dm_telemetry_flush_exit(const char *why);

// Subsystem snapshot providers (lock-free atomic reads; weak defaults allow standalone tests to link without every module)
void dm_fs_io_stats(dm_fs_io_stats_t *out);
void dm_guest_file_stats(dm_gf_stats_t *out);
void mtl_pso_telemetry(dm_mtl_telem_t *out);
void dm_memstat_start_late(void);
void dm_memstat_phase_sample(double t_s);
void dm_memstat_flush(void);
