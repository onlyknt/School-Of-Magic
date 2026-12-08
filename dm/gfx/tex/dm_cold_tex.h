// Metal I/O (MTLIOCommandQueue) + bc_packed cold-texture streaming cache.
// When idle packaged textures are evicted to reclaim GPU working set, their mip/layer images are
// deswizzled and bc_packed-compressed (BC1/BC3/BC4/BC5) asynchronously into immutable segment files
// backed by MTLIOFileHandle. On re-access, unmodified textures stream back via MTLIOCommandQueue
// + MTLSharedEvent and decode on the GPU in Metal 4 compute (bc_decompress.metal).
#pragma once
#import <Metal/Metal.h>
#include <stddef.h>
#include <stdint.h>
#include "../nvn/nvn_tex.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    id<MTL4ComputeCommandEncoder> (*cur_enc)(void *ctx);
    id<MTLBuffer> (*param_alloc)(void *ctx, size_t *off);
    id<MTLBuffer> (*stg_alloc)(void *ctx, size_t bytes, size_t *off);
    void (*res_add)(void *ctx, id<MTLAllocation> alloc);
    void (*keep_add)(void *ctx, id object);
    void (*blit_add)(void *ctx, id<MTLBuffer> src, size_t off, size_t row, size_t img,
                     MTLSize sz, id<MTLTexture> dst, NSUInteger slice, NSUInteger level);
} dm_cold_upload_ops;

typedef struct {
    uint64_t enqueued;
    uint64_t compressed;
    uint64_t compressed_in_bytes;
    uint64_t compressed_out_bytes;
    uint64_t sealed_segments;
    uint64_t reload_hits;
    uint64_t reload_bytes_io;
    uint64_t reload_bcp_slices;
    uint64_t reload_raw_slices;
    uint64_t reload_misses;
    uint64_t invalidated;
    uint64_t evicted_segments;
    uint32_t active_entries;
    uint32_t active_segments;
} dm_cold_stats_t;

int dm_cold_tex_init(id<MTLDevice> dev, id<MTL4Compiler> comp);
int dm_cold_tex_enabled(void);
// Returns > 0 if format can be cached (1=BC1, 2=BC3, 3=BC4, 4=BC5, 5=raw when DM_MTLIO_COLD_RAW=1), 0 otherwise.
int dm_cold_tex_supported_fmt(uint32_t mtl_pixel_format);

void dm_cold_tex_enqueue(uint64_t mem, size_t size, const nvn_texdesc *desc, uint32_t mtl_pixel_format,
                         uint64_t stamp, const void *span, const void *pool);
// Drain pending background compression and seal any buffered cold records into an MTLIOFileHandle segment.
void dm_cold_tex_flush(void);

void dm_cold_tex_invalidate_pool(const void *pool);
void dm_cold_tex_invalidate_range(uint64_t lo, uint64_t hi);
void dm_cold_tex_shutdown(void);

// Attempts to reload all slices of `dst_tex` from the cold MTLIO cache.
// `ops->stg_alloc(ops_ctx, stg_bytes, &stg_off)` is always invoked first (even when `stg_bytes == 0`,
// returning nil) so the caller opens/splits its upload batch before any resources are retained.
// If `io_cb_inout` is non-NULL, loads append to `*io_cb_inout` (created on demand); caller signals & commits it.
// If `io_cb_inout` is NULL, loads commit immediately on a dedicated command buffer signaling `*wait_ev_out` / `*wait_val_out`.
// Returns 1 on hit, 0 on miss.
int dm_cold_tex_try_reload(id<MTL4ArgumentTable> table, id<MTLTexture> dst_tex,
                           uint64_t mem, size_t size, const nvn_texdesc *desc, uint32_t mtl_pixel_format,
                           const void *span, const void *pool,
                           const dm_cold_upload_ops *ops, void *ops_ctx,
                           id<MTLIOCommandBuffer> __strong *io_cb_inout,
                           id<MTLSharedEvent> *wait_ev_out, uint64_t *wait_val_out);

void dm_cold_tex_stats(dm_cold_stats_t *out);
id<MTLIOCommandQueue> dm_cold_tex_io_queue(void);
id<MTLSharedEvent> dm_cold_tex_io_event(void);

#ifdef __cplusplus
}
#endif
