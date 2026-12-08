#import "dm_cold_tex.h"
#import "../nvn/host_msl.h"
#include "nvn.h"
#include "../nvn/nvn_dirty.h"
#include "bc_packed.h"
#include "nvn_deswizzle.h"
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define CLOG(...) do { fprintf(stderr, "[dm] [cold-io] " __VA_ARGS__); fputc('\n', stderr); } while (0)
#define ALIGN_UP(v, a) (((v) + ((a) - 1)) & ~((size_t)((a) - 1)))

enum {
    COLD_FMT_NONE = 0,
    COLD_FMT_BC1  = 1,
    COLD_FMT_BC3  = 2,
    COLD_FMT_BC4  = 3,
    COLD_FMT_BC5  = 4,
    COLD_FMT_RAW  = 5,
};

enum {
    SLICE_RAW = 0,
    SLICE_BCP = 1,
};

typedef struct {
    uint64_t io_off;       // byte offset within the texture's packed segment payload
    uint32_t io_len;       // compressed (SLICE_BCP) or raw linear (SLICE_RAW) byte size
    uint32_t raw_len;      // uncompressed linear byte size (pitch * rows * z)
    uint32_t pitch;
    uint32_t img_bytes;    // pitch * rows
    uint32_t w, h, z;
    uint8_t mode;          // SLICE_RAW / SLICE_BCP
    uint8_t pad[3];
} cold_slice_t;

@interface DmColdSeg : NSObject {
@public
    id<MTLIOFileHandle> handle;
    char *path;
    uint64_t bytes;
    uint64_t seg_id;
    uint32_t ref_entries;
    int retired;
}
@end
@implementation DmColdSeg
- (void)dealloc {
    handle = nil;
    if (path) {
        unlink(path);
        free(path);
        path = NULL;
    }
}
@end

typedef struct cold_entry {
    uint64_t mem, size, stamp, file_off, payload_bytes, stg_bytes;
    nvn_texdesc desc;
    uint32_t mtl_fmt;
    uint8_t fmt_kind;
    unsigned levels, layers, n_slices;
    const void *span;
    const void *pool;
    cold_slice_t *slices;
    __strong DmColdSeg *seg;
    uint64_t lru_seq;
    struct cold_entry *next;
} cold_entry_t;

typedef struct {
    uint64_t mem, size, stamp;
    nvn_texdesc desc;
    uint32_t mtl_fmt;
    uint8_t fmt_kind;
    const void *span;
    const void *pool;
    int cancelled;
} cold_job_t;

typedef struct {
    uint64_t mem, size, stamp, desc_bytes, stg_bytes;
    nvn_texdesc desc;
    uint32_t mtl_fmt;
    uint8_t fmt_kind;
    unsigned levels, layers, n_slices;
    const void *span;
    const void *pool;
    cold_slice_t *slices;
    uint64_t buf_off;
} cold_staged_rec_t;

static pthread_mutex_t g_cold_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_cold_cv = PTHREAD_COND_INITIALIZER;

static id<MTLDevice> g_dev;
static id<MTLIOCommandQueue> g_io_q;
static id<MTLSharedEvent> g_io_ev;
static _Atomic uint64_t g_io_ev_val;

static id<MTLComputePipelineState> g_pso_bc1;
static id<MTLComputePipelineState> g_pso_bc3;
static id<MTLComputePipelineState> g_pso_bc4;
static id<MTLComputePipelineState> g_pso_bc5;

static int g_cold_init_done;
static int g_cold_on;
static int g_cold_raw;
static int g_shutting_down;

static dispatch_queue_t g_cold_q;
static dispatch_group_t g_cold_grp;
static _Atomic uint32_t g_pending_jobs;

static char g_cache_dir[1024];
static uint64_t g_seg_seq;
static size_t g_seg_target = 2u << 20;
static uint64_t g_disk_budget = 512ull << 20;
static uint64_t g_disk_used;

// Active background job reading guest memory (synchronized with pool invalidation)
static int g_active_valid;
static uint64_t g_active_lo, g_active_hi;
static const void *g_active_pool;
static int g_active_cancel;

// Queued jobs waiting before background worker starts reading guest memory
#define MAX_PENDING_JOBS 64
static cold_job_t *g_pend_jobs[MAX_PENDING_JOBS];
static int g_n_pend_jobs;

// Pending sealed buffer accumulating compressed records before flush to segment file
static uint8_t *g_stage_buf;
static size_t g_stage_len, g_stage_cap;
static cold_staged_rec_t *g_stage_recs;
static size_t g_n_stage_recs, g_cap_stage_recs;

// Hash table keyed by mem -> linked list of cold_entry_t
enum { COLD_BUCKETS = 1024 };
static cold_entry_t *g_buckets[COLD_BUCKETS];
static uint32_t g_n_entries;
static uint64_t g_lru_seq;
static NSMutableArray<DmColdSeg *> *g_segs;

// bcp_context owned exclusively by g_cold_q worker
static bcp_context *g_bcp_ctx;

static dm_cold_stats_t g_stats;

static inline uint32_t mem_bucket(uint64_t mem) {
    uint64_t h = mem * 0x9E3779B97F4A7C15ull;
    return (uint32_t)((h ^ (h >> 32)) & (COLD_BUCKETS - 1));
}

int dm_cold_tex_supported_fmt(uint32_t mtl_pixel_format) {
    switch (mtl_pixel_format) {
    case 130: case 131: return COLD_FMT_BC1; // MTLPixelFormatBC1_RGBA[_sRGB]
    case 134: case 135: return COLD_FMT_BC3; // MTLPixelFormatBC3_RGBA[_sRGB]
    case 140: case 141: return COLD_FMT_BC4; // MTLPixelFormatBC4_RUnorm / RSnorm
    case 142: case 143: return COLD_FMT_BC5; // MTLPixelFormatBC5_RGUnorm / RGSnorm
    default: return g_cold_raw ? COLD_FMT_RAW : COLD_FMT_NONE;
    }
}

static int desc_eq(const nvn_texdesc *a, const nvn_texdesc *b) {
    return a->target == b->target && a->format == b->format && a->samples == b->samples &&
           a->width == b->width && a->height == b->height && a->depth == b->depth &&
           a->levels == b->levels && a->stride == b->stride && a->pkg_layout == b->pkg_layout &&
           a->gob_order == b->gob_order &&
           ((a->flags & ~0x400) == (b->flags & ~0x400)); // ignore IMAGE bit
}

static unsigned tex_layers(const nvn_texdesc *d) {
    return (d->target == 4 || d->target == 9) ? MAX(d->depth, 1u)
         : d->target == 8 ? 6u
         : d->target == 3 ? MAX(d->height, 1u) : 1u;
}

static void tex_lsize_d(const nvn_texdesc *d, unsigned l, uint32_t *w, uint32_t *h, uint32_t *z) {
    uint32_t H = (d->target == 0 || d->target == 3) ? 1u : d->height;
    uint32_t Z = (d->target == 2) ? d->depth : 1u;
    *w = l < 32 ? MAX(d->width >> l, 1u) : 1u;
    *h = l < 32 ? MAX(H >> l, 1u) : 1u;
    if (z) *z = l < 32 ? MAX(Z >> l, 1u) : 1u;
}

static void entry_free(cold_entry_t *e) {
    if (!e) return;
    if (e->seg) {
        if (e->seg->ref_entries > 0) e->seg->ref_entries--;
        e->seg = nil;
    }
    free(e->slices);
    free(e);
}

static void staged_rec_free(cold_staged_rec_t *r) {
    free(r->slices);
    r->slices = NULL;
}

static void purge_seg_entries_locked(DmColdSeg *seg) {
    for (uint32_t b = 0; b < COLD_BUCKETS; b++) {
        cold_entry_t **pp = &g_buckets[b];
        while (*pp) {
            cold_entry_t *e = *pp;
            if (e->seg == seg) {
                *pp = e->next;
                g_n_entries--;
                g_stats.invalidated++;
                entry_free(e);
            } else {
                pp = &e->next;
            }
        }
    }
}

static void enforce_disk_budget_locked(void) {
    while (g_disk_used > g_disk_budget && g_segs.count > 1) {
        DmColdSeg *victim = g_segs.firstObject;
        [g_segs removeObjectAtIndex:0];
        victim->retired = 1;
        if (g_disk_used >= victim->bytes) g_disk_used -= victim->bytes;
        else g_disk_used = 0;
        purge_seg_entries_locked(victim);
        g_stats.evicted_segments++;
        victim = nil;
    }
}

static int ensure_cache_dir(void) {
    if (!g_cache_dir[0]) return -1;
    struct stat st;
    if (stat(g_cache_dir, &st) == 0 && S_ISDIR(st.st_mode)) return 0;
    return mkdir(g_cache_dir, 0700) == 0 || errno == EEXIST ? 0 : -1;
}

static void seal_stage_locked(void) {
    if (!g_n_stage_recs || !g_stage_len || g_shutting_down) {
        for (size_t i = 0; i < g_n_stage_recs; i++) staged_rec_free(&g_stage_recs[i]);
        g_n_stage_recs = 0;
        g_stage_len = 0;
        return;
    }
    if (ensure_cache_dir() != 0) {
        for (size_t i = 0; i < g_n_stage_recs; i++) staged_rec_free(&g_stage_recs[i]);
        g_n_stage_recs = 0;
        g_stage_len = 0;
        return;
    }
    uint8_t *buf = g_stage_buf;
    size_t len = g_stage_len;
    cold_staged_rec_t *recs = g_stage_recs;
    size_t nrecs = g_n_stage_recs;
    uint64_t sid = ++g_seg_seq;
    // Detach staged data so we can perform disk write and MTLIOFileHandle creation outside g_cold_mu
    g_stage_buf = NULL;
    g_stage_len = g_stage_cap = 0;
    g_stage_recs = NULL;
    g_n_stage_recs = g_cap_stage_recs = 0;
    pthread_mutex_unlock(&g_cold_mu);

    char *spath = NULL;
    if (asprintf(&spath, "%s/cold_%llu.bcp", g_cache_dir, (unsigned long long)sid) < 0) spath = NULL;
    id<MTLIOFileHandle> fh = nil;
    if (spath) {
        int fd = open(spath, O_WRONLY | O_CREAT | O_TRUNC, 0600);
        if (fd >= 0) {
            size_t off = 0;
            int werr = 0;
            while (off < len) {
                ssize_t w = write(fd, buf + off, len - off);
                if (w < 0 && errno == EINTR) continue;
                if (w <= 0) { werr = 1; break; }
                off += (size_t)w;
            }
            close(fd);
            if (!werr && g_dev) {
                NSError *err = nil;
                NSURL *url = [NSURL fileURLWithPath:@(spath)];
                fh = [g_dev newIOFileHandleWithURL:url error:&err];
                if (!fh) CLOG("newIOFileHandleWithURL failed for %s: %s", spath, err ? err.localizedDescription.UTF8String : "unknown");
            }
            if (!fh) unlink(spath);
        }
    }
    free(buf);

    pthread_mutex_lock(&g_cold_mu);
    if (!fh || g_shutting_down) {
        if (fh) { fh = nil; if (spath) unlink(spath); }
        free(spath);
        for (size_t i = 0; i < nrecs; i++) staged_rec_free(&recs[i]);
        free(recs);
        return;
    }

    DmColdSeg *seg = [DmColdSeg new];
    seg->handle = fh;
    seg->path = spath;
    seg->bytes = len;
    seg->seg_id = sid;
    [g_segs addObject:seg];
    g_disk_used += len;
    g_stats.sealed_segments++;

    for (size_t i = 0; i < nrecs; i++) {
        cold_staged_rec_t *r = &recs[i];
        // Re-check guest memory hasn't been dirtied while sealing
        if (r->span && nvn_dirty_since_span(r->span, (const void *)(uintptr_t)r->mem, r->size, r->stamp)) {
            staged_rec_free(r);
            continue;
        }
        uint32_t b = mem_bucket(r->mem);
        // Replace existing entry at identical mem + size + desc
        cold_entry_t **pp = &g_buckets[b];
        while (*pp) {
            cold_entry_t *cur = *pp;
            if (cur->mem == r->mem && cur->size == r->size && desc_eq(&cur->desc, &r->desc)) {
                *pp = cur->next;
                g_n_entries--;
                entry_free(cur);
            } else {
                pp = &(*pp)->next;
            }
        }
        cold_entry_t *e = calloc(1, sizeof *e);
        if (!e) { staged_rec_free(r); continue; }
        e->mem = r->mem;
        e->size = r->size;
        e->stamp = r->stamp;
        e->file_off = r->buf_off;
        e->payload_bytes = r->desc_bytes;
        e->stg_bytes = r->stg_bytes;
        e->desc = r->desc;
        e->mtl_fmt = r->mtl_fmt;
        e->fmt_kind = r->fmt_kind;
        e->levels = r->levels;
        e->layers = r->layers;
        e->n_slices = r->n_slices;
        e->span = r->span;
        e->pool = r->pool;
        e->slices = r->slices;
        e->seg = seg;
        e->lru_seq = ++g_lru_seq;
        seg->ref_entries++;
        e->next = g_buckets[b];
        g_buckets[b] = e;
        g_n_entries++;
        r->slices = NULL;
    }
    free(recs);
    enforce_disk_budget_locked();
}

static size_t bcp_maxsize_for(uint8_t fmt_kind, uint32_t w, uint32_t h) {
    switch (fmt_kind) {
    case COLD_FMT_BC1: return packed_bc1_maxsize(w, h);
    case COLD_FMT_BC3: return packed_bc3_maxsize(w, h);
    case COLD_FMT_BC4: return packed_bc4_maxsize(w, h);
    case COLD_FMT_BC5: return packed_bc5_maxsize(w, h);
    default: return 0;
    }
}

static size_t bcp_compress_for(uint8_t fmt_kind, bcp_context *ctx, const void *src, uint32_t w, uint32_t h,
                               uint8_t *dst, size_t dst_cap, uint32_t *nstrips) {
    switch (fmt_kind) {
    case COLD_FMT_BC1: return bcp_compress_bc1(ctx, src, w, h, dst, dst_cap, nstrips);
    case COLD_FMT_BC3: return bcp_compress_bc3_dxt5(ctx, src, w, h, dst, dst_cap, nstrips);
    case COLD_FMT_BC4: return bcp_compress_bc4(ctx, src, w, h, dst, dst_cap, nstrips);
    case COLD_FMT_BC5: return bcp_compress_bc5(ctx, src, w, h, dst, dst_cap, nstrips);
    default: return 0;
    }
}

static void process_job(cold_job_t *job) {
    if (job->cancelled || g_shutting_down) { free(job); return; }
    if (job->span && nvn_dirty_since_span(job->span, (const void *)(uintptr_t)job->mem, job->size, job->stamp)) {
        free(job);
        return;
    }

    int bw = 1, bh = 1;
    int bpb = nvn_fmt_bpb(job->desc.format, &bw, &bh);
    unsigned levels = MAX(MIN(job->desc.levels, 16u), 1u);
    unsigned layers = tex_layers(&job->desc);
    unsigned n_slices = levels * layers;
    if (!bpb || !n_slices || n_slices > 4096) { free(job); return; }

    if (!g_bcp_ctx) g_bcp_ctx = bcp_init(NULL);
    cold_slice_t *slices = calloc(n_slices, sizeof *slices);
    if (!slices) { free(job); return; }

    size_t tmp_raw_cap = 0, tmp_cmp_cap = 0, payload_cap = 0, stg_need = 0;
    for (unsigned l = 0; l < levels; l++) {
        uint32_t w, h, z;
        tex_lsize_d(&job->desc, l, &w, &h, &z);
        size_t pitch = (size_t)((w + bw - 1) / bw) * bpb;
        size_t rows = (size_t)(h + bh - 1) / bh;
        size_t img_bytes = pitch * rows;
        size_t slice_raw = img_bytes * z;
        if (slice_raw > tmp_raw_cap) tmp_raw_cap = slice_raw;
        int can_bcp = (z == 1) && (job->fmt_kind >= COLD_FMT_BC1 && job->fmt_kind <= COLD_FMT_BC5) &&
                      g_bcp_ctx && w >= 16 && h >= 256 && !(w & 3) && !(h & 3);
        size_t mx = can_bcp ? bcp_maxsize_for(job->fmt_kind, w, h) : 0;
        if (mx > tmp_cmp_cap) tmp_cmp_cap = mx;
        size_t worst = MAX(slice_raw, mx);
        for (unsigned y = 0; y < layers; y++) {
            payload_cap += ALIGN_UP(worst, 16);
            if (can_bcp) stg_need += ALIGN_UP(slice_raw, 16);
        }
    }

    uint8_t *tmp_raw = tmp_raw_cap ? malloc(tmp_raw_cap) : NULL;
    uint8_t *tmp_cmp = tmp_cmp_cap ? malloc(tmp_cmp_cap) : NULL;
    uint8_t *payload = payload_cap ? malloc(payload_cap) : NULL;
    if ((tmp_raw_cap && !tmp_raw) || (tmp_cmp_cap && !tmp_cmp) || (payload_cap && !payload)) {
        free(tmp_raw); free(tmp_cmp); free(payload); free(slices); free(job);
        return;
    }

    size_t payload_off = 0;
    uint64_t total_in = 0;
    int fail = 0;

    for (unsigned l = 0; !fail && l < levels; l++) {
        uint32_t w, h, z;
        tex_lsize_d(&job->desc, l, &w, &h, &z);
        size_t pitch = (size_t)((w + bw - 1) / bw) * bpb;
        size_t rows = (size_t)(h + bh - 1) / bh;
        size_t img_bytes = pitch * rows;
        size_t slice_raw = img_bytes * z;
        for (unsigned y = 0; y < layers; y++) {
            if (g_active_cancel || g_shutting_down) { fail = 1; break; }
            if (nvn_deswizzle(&job->desc, l, y, (const void *)(uintptr_t)job->mem, tmp_raw, pitch) != 0) {
                fail = 1; break;
            }
            total_in += slice_raw;
            cold_slice_t *sl = &slices[l * layers + y];
            sl->w = w; sl->h = h; sl->z = z;
            sl->pitch = (uint32_t)pitch;
            sl->img_bytes = (uint32_t)img_bytes;
            sl->raw_len = (uint32_t)slice_raw;
            sl->io_off = payload_off;

            int use_bcp = (z == 1) && (job->fmt_kind >= COLD_FMT_BC1 && job->fmt_kind <= COLD_FMT_BC5) &&
                          g_bcp_ctx && w >= 16 && h >= 256 && !(w & 3) && !(h & 3);
            size_t cmp_len = 0;
            if (use_bcp) {
                uint32_t nstrips = 0;
                cmp_len = bcp_compress_for(job->fmt_kind, g_bcp_ctx, tmp_raw, w, h, tmp_cmp, tmp_cmp_cap, &nstrips);
                // Keep compressed stream only when smaller than raw (16-byte aligned).
                if (cmp_len > 0 && ALIGN_UP(cmp_len, 16) < slice_raw && nstrips == 64) {
                    sl->mode = SLICE_BCP;
                    sl->io_len = (uint32_t)cmp_len;
                    memcpy(payload + payload_off, tmp_cmp, cmp_len);
                    payload_off += ALIGN_UP(cmp_len, 16);
                    continue;
                }
            }
            sl->mode = SLICE_RAW;
            sl->io_len = (uint32_t)slice_raw;
            memcpy(payload + payload_off, tmp_raw, slice_raw);
            payload_off += ALIGN_UP(slice_raw, 16);
        }
    }

    free(tmp_raw);
    free(tmp_cmp);

    if (fail || !payload_off || (job->span && nvn_dirty_since_span(job->span, (const void *)(uintptr_t)job->mem, job->size, job->stamp))) {
        free(payload);
        free(slices);
        free(job);
        return;
    }

    // Recompute exact GPU decode staging requirement for SLICE_BCP slices only
    stg_need = 0;
    for (unsigned i = 0; i < n_slices; i++) {
        if (slices[i].mode == SLICE_BCP) stg_need += ALIGN_UP(slices[i].raw_len, 16);
    }

    pthread_mutex_lock(&g_cold_mu);
    if (g_active_cancel || g_shutting_down) {
        pthread_mutex_unlock(&g_cold_mu);
        free(payload);
        free(slices);
        free(job);
        return;
    }
    if (g_stage_len + payload_off > g_stage_cap) {
        size_t ncap = MAX(g_stage_cap ? g_stage_cap * 2 : (size_t)(2u << 20), g_stage_len + payload_off);
        uint8_t *nb = realloc(g_stage_buf, ncap);
        if (!nb) {
            pthread_mutex_unlock(&g_cold_mu);
            free(payload); free(slices); free(job);
            return;
        }
        g_stage_buf = nb;
        g_stage_cap = ncap;
    }
    if (g_n_stage_recs == g_cap_stage_recs) {
        size_t ncap = g_cap_stage_recs ? g_cap_stage_recs * 2 : 32;
        cold_staged_rec_t *nr = realloc(g_stage_recs, ncap * sizeof *nr);
        if (!nr) {
            pthread_mutex_unlock(&g_cold_mu);
            free(payload); free(slices); free(job);
            return;
        }
        g_stage_recs = nr;
        g_cap_stage_recs = ncap;
    }
    memcpy(g_stage_buf + g_stage_len, payload, payload_off);
    cold_staged_rec_t *rec = &g_stage_recs[g_n_stage_recs++];
    *rec = (cold_staged_rec_t){
        .mem = job->mem,
        .size = job->size,
        .stamp = job->stamp,
        .desc_bytes = payload_off,
        .stg_bytes = stg_need,
        .desc = job->desc,
        .mtl_fmt = job->mtl_fmt,
        .fmt_kind = job->fmt_kind,
        .levels = levels,
        .layers = layers,
        .n_slices = n_slices,
        .span = job->span,
        .pool = job->pool,
        .slices = slices,
        .buf_off = g_stage_len,
    };
    g_stage_len += payload_off;
    g_stats.compressed++;
    g_stats.compressed_in_bytes += total_in;
    g_stats.compressed_out_bytes += payload_off;

    int seal_now = (g_stage_len >= g_seg_target) || (atomic_load_explicit(&g_pending_jobs, memory_order_acquire) == 1);
    if (seal_now) seal_stage_locked();
    pthread_mutex_unlock(&g_cold_mu);

    free(payload);
    free(job);
}

static void drain_jobs_worker(void) {
    for (;;) {
        cold_job_t *job = NULL;
        pthread_mutex_lock(&g_cold_mu);
        if (g_n_pend_jobs > 0) {
            job = g_pend_jobs[0];
            if (--g_n_pend_jobs > 0) memmove(&g_pend_jobs[0], &g_pend_jobs[1], (size_t)g_n_pend_jobs * sizeof g_pend_jobs[0]);
            g_active_valid = 1;
            g_active_lo = job->mem;
            g_active_hi = job->mem + job->size;
            g_active_pool = job->pool;
            g_active_cancel = job->cancelled;
        }
        pthread_mutex_unlock(&g_cold_mu);
        if (!job) break;
        process_job(job);
        pthread_mutex_lock(&g_cold_mu);
        g_active_valid = 0;
        g_active_cancel = 0;
        atomic_fetch_sub_explicit(&g_pending_jobs, 1, memory_order_release);
        pthread_cond_broadcast(&g_cold_cv);
        pthread_mutex_unlock(&g_cold_mu);
    }
}

static id<MTLComputePipelineState> build_pso(id<MTLDevice> dev, id<MTL4Compiler> comp, id<MTLLibrary> lib, NSString *name) {
    NSError *err = nil;
    if (comp) {
        MTL4LibraryFunctionDescriptor *fn = [MTL4LibraryFunctionDescriptor new];
        fn.library = lib;
        fn.name = name;
        MTL4ComputePipelineDescriptor *cd = [MTL4ComputePipelineDescriptor new];
        cd.computeFunctionDescriptor = fn;
        cd.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        id<MTLComputePipelineState> pso = [comp newComputePipelineStateWithDescriptor:cd compilerTaskOptions:nil error:&err];
        if (!pso && err) CLOG("PSO compile failed for %s: %s", name.UTF8String, err.localizedDescription.UTF8String);
        return pso;
    }
    id<MTLFunction> f = [lib newFunctionWithName:name];
    if (!f) return nil;
    return [dev newComputePipelineStateWithFunction:f error:&err];
}

int dm_cold_tex_init(id<MTLDevice> dev, id<MTL4Compiler> comp) {
    pthread_mutex_lock(&g_cold_mu);
    if (g_cold_init_done) {
        int ok = g_cold_on;
        pthread_mutex_unlock(&g_cold_mu);
        return ok ? 0 : -1;
    }
    g_cold_init_done = 1;
    const char *env = getenv("DM_MTLIO_COLD");
    int want = !env || !*env || atoi(env) != 0;
    const char *raw_env = getenv("DM_MTLIO_COLD_RAW");
    g_cold_raw = raw_env && *raw_env && atoi(raw_env) != 0;
    const char *mb_env = getenv("DM_MTLIO_COLD_MB");
    if (mb_env && *mb_env && atoi(mb_env) > 0) g_disk_budget = (uint64_t)atoi(mb_env) << 20;
    const char *seg_env = getenv("DM_MTLIO_COLD_SEG_MB");
    if (seg_env && *seg_env && atoi(seg_env) > 0) g_seg_target = (size_t)atoi(seg_env) << 20;

    if (!want || !dev || ![dev respondsToSelector:@selector(newIOCommandQueueWithDescriptor:error:)]) {
        g_cold_on = 0;
        pthread_mutex_unlock(&g_cold_mu);
        return -1;
    }

    NSError *err = nil;
    id<MTLLibrary> lib = host_msl_lib(dev, comp, "bc_decompress", &err);
    if (!lib) {
        CLOG("bc_decompress library failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        g_cold_on = 0;
        pthread_mutex_unlock(&g_cold_mu);
        return -1;
    }
    g_pso_bc1 = build_pso(dev, comp, lib, @"bcp_decompress_bc1");
    g_pso_bc3 = build_pso(dev, comp, lib, @"bcp_decompress_bc3_dxt5");
    g_pso_bc4 = build_pso(dev, comp, lib, @"bcp_decompress_bc4");
    g_pso_bc5 = build_pso(dev, comp, lib, @"bcp_decompress_bc5");
    if (!g_pso_bc1 || !g_pso_bc3 || !g_pso_bc4 || !g_pso_bc5) {
        CLOG("failed to build bc_decompress PSOs");
        g_cold_on = 0;
        pthread_mutex_unlock(&g_cold_mu);
        return -1;
    }

    MTLIOCommandQueueDescriptor *iqd = [MTLIOCommandQueueDescriptor new];
    iqd.type = MTLIOCommandQueueTypeConcurrent;
    iqd.priority = MTLIOPriorityNormal;
    g_io_q = [dev newIOCommandQueueWithDescriptor:iqd error:&err];
    if (!g_io_q) {
        CLOG("newIOCommandQueueWithDescriptor failed: %s", err ? err.localizedDescription.UTF8String : "unknown");
        g_cold_on = 0;
        pthread_mutex_unlock(&g_cold_mu);
        return -1;
    }
    g_io_q.label = @"nvn:cold_tex_io";
    g_io_ev = [dev newSharedEvent];
    g_dev = dev;
    g_segs = [NSMutableArray array];

    const char *dir_env = getenv("DM_MTLIO_COLD_DIR");
    if (dir_env && *dir_env) {
        snprintf(g_cache_dir, sizeof g_cache_dir, "%s", dir_env);
    } else {
        NSString *tmp = NSTemporaryDirectory();
        snprintf(g_cache_dir, sizeof g_cache_dir, "%s/dm_cold_%d", tmp.UTF8String, (int)getpid());
    }

    dispatch_queue_attr_t attr = dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_UTILITY, 0);
    g_cold_q = dispatch_queue_create("dm.cold_tex", attr);
    g_cold_grp = dispatch_group_create();
    g_cold_on = 1;
    pthread_mutex_unlock(&g_cold_mu);
    atexit(dm_cold_tex_shutdown);
    return 0;
}

int dm_cold_tex_enabled(void) { return g_cold_on; }
id<MTLIOCommandQueue> dm_cold_tex_io_queue(void) { return g_io_q; }
id<MTLSharedEvent> dm_cold_tex_io_event(void) { return g_io_ev; }

void dm_cold_tex_enqueue(uint64_t mem, size_t size, const nvn_texdesc *desc, uint32_t mtl_pixel_format,
                         uint64_t stamp, const void *span, const void *pool) {
    if (!g_cold_on || !desc || !mem || !size || g_shutting_down) return;
    int fk = dm_cold_tex_supported_fmt(mtl_pixel_format);
    if (!fk) return;
    if (desc->flags & (NVN_TEXTURE_FLAGS_LINEAR | NVN_TEXTURE_FLAGS_LINEAR_RENDER_TARGET)) return;
    if (desc->target == NVN_TEXTURE_TARGET_BUFFER || desc->samples > 1) return;

    cold_job_t *job = calloc(1, sizeof *job);
    if (!job) return;
    *job = (cold_job_t){
        .mem = mem,
        .size = size,
        .stamp = stamp,
        .desc = *desc,
        .mtl_fmt = mtl_pixel_format,
        .fmt_kind = (uint8_t)fk,
        .span = span,
        .pool = pool,
    };

    pthread_mutex_lock(&g_cold_mu);
    if (g_shutting_down || g_n_pend_jobs >= MAX_PENDING_JOBS) {
        pthread_mutex_unlock(&g_cold_mu);
        free(job);
        return;
    }
    // Skip if already queued or cached with valid identical stamp & descriptor
    for (int i = 0; i < g_n_pend_jobs; i++) {
        if (g_pend_jobs[i]->mem == mem && g_pend_jobs[i]->size == size && !g_pend_jobs[i]->cancelled) {
            pthread_mutex_unlock(&g_cold_mu);
            free(job);
            return;
        }
    }
    uint32_t b = mem_bucket(mem);
    for (cold_entry_t *e = g_buckets[b]; e; e = e->next) {
        if (e->mem == mem && e->size == size && e->stamp == stamp && e->mtl_fmt == mtl_pixel_format && desc_eq(&e->desc, desc)) {
            pthread_mutex_unlock(&g_cold_mu);
            free(job);
            return;
        }
    }
    g_pend_jobs[g_n_pend_jobs++] = job;
    atomic_fetch_add_explicit(&g_pending_jobs, 1, memory_order_release);
    g_stats.enqueued++;
    int need_kick = (g_n_pend_jobs == 1);
    if (need_kick) dispatch_group_async(g_cold_grp, g_cold_q, ^{ drain_jobs_worker(); });
    pthread_mutex_unlock(&g_cold_mu);
}

void dm_cold_tex_flush(void) {
    if (!g_cold_on) return;
    if (g_cold_grp) dispatch_group_wait(g_cold_grp, DISPATCH_TIME_FOREVER);
    pthread_mutex_lock(&g_cold_mu);
    if (g_n_stage_recs > 0) seal_stage_locked();
    pthread_mutex_unlock(&g_cold_mu);
}

static void invalidate_matching_locked(const void *pool, uint64_t lo, uint64_t hi, int match_pool) {
    for (int i = 0; i < g_n_pend_jobs; i++) {
        cold_job_t *j = g_pend_jobs[i];
        int hit = match_pool ? (j->pool == pool) : (j->mem < hi && j->mem + j->size > lo);
        if (hit) j->cancelled = 1;
    }
    for (size_t i = 0; i < g_n_stage_recs; i++) {
        cold_staged_rec_t *r = &g_stage_recs[i];
        int hit = match_pool ? (r->pool == pool) : (r->mem < hi && r->mem + r->size > lo);
        if (hit) r->mem = 0;
    }
    for (uint32_t b = 0; b < COLD_BUCKETS; b++) {
        cold_entry_t **pp = &g_buckets[b];
        while (*pp) {
            cold_entry_t *e = *pp;
            int hit = match_pool ? (e->pool == pool) : (e->mem < hi && e->mem + e->size > lo);
            if (hit) {
                *pp = e->next;
                g_n_entries--;
                g_stats.invalidated++;
                entry_free(e);
            } else {
                pp = &e->next;
            }
        }
    }
    while (g_active_valid && (match_pool ? (g_active_pool == pool) : (g_active_lo < hi && g_active_hi > lo))) {
        g_active_cancel = 1;
        pthread_cond_wait(&g_cold_cv, &g_cold_mu);
    }
}

void dm_cold_tex_invalidate_pool(const void *pool) {
    if (!g_cold_on || !pool) return;
    pthread_mutex_lock(&g_cold_mu);
    invalidate_matching_locked(pool, 0, 0, 1);
    pthread_mutex_unlock(&g_cold_mu);
}

void dm_cold_tex_invalidate_range(uint64_t lo, uint64_t hi) {
    if (!g_cold_on || lo >= hi) return;
    pthread_mutex_lock(&g_cold_mu);
    invalidate_matching_locked(NULL, lo, hi, 0);
    pthread_mutex_unlock(&g_cold_mu);
}

void dm_cold_tex_shutdown(void) {
    pthread_mutex_lock(&g_cold_mu);
    if (!g_cold_on || g_shutting_down) {
        pthread_mutex_unlock(&g_cold_mu);
        return;
    }
    g_shutting_down = 1;
    for (int i = 0; i < g_n_pend_jobs; i++) g_pend_jobs[i]->cancelled = 1;
    g_active_cancel = 1;
    pthread_mutex_unlock(&g_cold_mu);

    if (g_cold_grp) dispatch_group_wait(g_cold_grp, DISPATCH_TIME_FOREVER);

    pthread_mutex_lock(&g_cold_mu);
    for (uint32_t b = 0; b < COLD_BUCKETS; b++) {
        cold_entry_t *e = g_buckets[b];
        while (e) {
            cold_entry_t *nx = e->next;
            entry_free(e);
            e = nx;
        }
        g_buckets[b] = NULL;
    }
    g_n_entries = 0;
    for (size_t i = 0; i < g_n_stage_recs; i++) staged_rec_free(&g_stage_recs[i]);
    free(g_stage_recs); g_stage_recs = NULL; g_n_stage_recs = g_cap_stage_recs = 0;
    free(g_stage_buf); g_stage_buf = NULL; g_stage_len = g_stage_cap = 0;
    [g_segs removeAllObjects];
    g_disk_used = 0;
    if (g_bcp_ctx) { bcp_terminate(g_bcp_ctx); g_bcp_ctx = NULL; }
    if (g_cache_dir[0]) rmdir(g_cache_dir);
    g_cold_on = 0;
    pthread_mutex_unlock(&g_cold_mu);
}

static id<MTLComputePipelineState> pso_for_kind(uint8_t fmt_kind) {
    switch (fmt_kind) {
    case COLD_FMT_BC1: return g_pso_bc1;
    case COLD_FMT_BC3: return g_pso_bc3;
    case COLD_FMT_BC4: return g_pso_bc4;
    case COLD_FMT_BC5: return g_pso_bc5;
    default: return nil;
    }
}

int dm_cold_tex_try_reload(id<MTL4ArgumentTable> table, id<MTLTexture> dst_tex,
                           uint64_t mem, size_t size, const nvn_texdesc *desc, uint32_t mtl_pixel_format,
                           const void *span, const void *pool,
                           const dm_cold_upload_ops *ops, void *ops_ctx,
                           id<MTLIOCommandBuffer> __strong *io_cb_inout,
                           id<MTLSharedEvent> *wait_ev_out, uint64_t *wait_val_out) {
    (void)pool;
    if (!g_cold_on || !g_io_q || !g_io_ev || !table || !dst_tex || !desc || !ops || !span) return 0;
    if (g_shutting_down) return 0;

    pthread_mutex_lock(&g_cold_mu);
    uint32_t b = mem_bucket(mem);
    cold_entry_t *e = g_buckets[b];
    while (e) {
        if (e->mem == mem && e->size == size && e->mtl_fmt == mtl_pixel_format && desc_eq(&e->desc, desc)) break;
        e = e->next;
    }
    if (!e || !e->seg || !e->seg->handle || e->seg->retired) {
        if (e) g_stats.reload_misses++;
        pthread_mutex_unlock(&g_cold_mu);
        return 0;
    }
    if (nvn_dirty_since_span(e->span, (const void *)(uintptr_t)mem, size, e->stamp)) {
        // Guest wrote to evicted range: drop stale entry and fall back to normal upload
        cold_entry_t **pp = &g_buckets[b];
        while (*pp && *pp != e) pp = &(*pp)->next;
        if (*pp == e) { *pp = e->next; g_n_entries--; entry_free(e); }
        g_stats.invalidated++;
        g_stats.reload_misses++;
        pthread_mutex_unlock(&g_cold_mu);
        return 0;
    }
    // Pin strong references & snapshot metadata before releasing g_cold_mu
    DmColdSeg *seg = e->seg;
    id<MTLIOFileHandle> fh = seg->handle;
    uint64_t file_off = e->file_off;
    uint64_t payload_bytes = e->payload_bytes;
    uint64_t stg_bytes = e->stg_bytes;
    uint64_t stamp = e->stamp;
    uint8_t fmt_kind = e->fmt_kind;
    unsigned levels = e->levels, layers = e->layers, n_slices = e->n_slices;
    cold_slice_t *slices_copy = malloc(n_slices * sizeof *slices_copy);
    if (!slices_copy) { pthread_mutex_unlock(&g_cold_mu); return 0; }
    memcpy(slices_copy, e->slices, n_slices * sizeof *slices_copy);
    e->lru_seq = ++g_lru_seq;
    pthread_mutex_unlock(&g_cold_mu);

    // Open/split upload batch & allocate decode staging BEFORE retaining resources or appending MTLIO loads!
    id<MTLBuffer> stg = nil;
    size_t stg_off = 0;
    stg = ops->stg_alloc(ops_ctx, (size_t)stg_bytes, &stg_off);
    if (stg_bytes > 0 && !stg) { free(slices_copy); return 0; }

    MTLResourceOptions io_opts = MTLResourceStorageModePrivate | MTLResourceHazardTrackingModeUntracked;
    id<MTLBuffer> io_buf = [g_dev newBufferWithLength:(NSUInteger)ALIGN_UP(payload_bytes, 16) options:io_opts];
    if (!io_buf) { free(slices_copy); return 0; }
    io_buf.label = @"nvn:cold_io_in";

    id<MTLIOCommandBuffer> iocb = (io_cb_inout && *io_cb_inout) ? *io_cb_inout : [g_io_q commandBuffer];
    if (!iocb) { free(slices_copy); return 0; }

    ops->res_add(ops_ctx, io_buf);
    ops->keep_add(ops_ctx, io_buf);
    ops->keep_add(ops_ctx, seg);

    [iocb loadBuffer:io_buf offset:0 size:(NSUInteger)payload_bytes sourceHandle:fh sourceHandleOffset:(NSUInteger)file_off];
    if (io_cb_inout) {
        if (!*io_cb_inout) *io_cb_inout = iocb;
        if (wait_ev_out) *wait_ev_out = nil;
        if (wait_val_out) *wait_val_out = 0;
    } else {
        uint64_t sig_val = atomic_fetch_add_explicit(&g_io_ev_val, 1, memory_order_acq_rel) + 1;
        [iocb signalEvent:g_io_ev value:sig_val];
        [iocb addCompletedHandler:^(id<MTLIOCommandBuffer> cb) {
            if (cb.status != MTLIOStatusComplete) {
                CLOG("MTLIOCommandBuffer finished with status %ld (%s)", (long)cb.status,
                     cb.error ? cb.error.localizedDescription.UTF8String : "no error");
            }
        }];
        [iocb commit];
        if (wait_ev_out) *wait_ev_out = g_io_ev;
        if (wait_val_out) *wait_val_out = sig_val;
    }

    id<MTL4ComputeCommandEncoder> ce = ops->cur_enc(ops_ctx);
    id<MTLComputePipelineState> pso = pso_for_kind(fmt_kind);
    if (!ce || (stg_bytes > 0 && !pso)) { free(slices_copy); return 0; }

    size_t stg_cur = stg_off;
    uint64_t bcp_cnt = 0, raw_cnt = 0;
    for (unsigned l = 0; l < levels; l++) {
        for (unsigned y = 0; y < layers; y++) {
            const cold_slice_t *sl = &slices_copy[l * layers + y];
            if (sl->mode == SLICE_BCP) {
                size_t poff = 0;
                id<MTLBuffer> params = ops->param_alloc(ops_ctx, &poff);
                if (!params) { free(slices_copy); return 0; }
                struct { uint32_t width, height; uint64_t input_length; } args = { sl->w, sl->h, sl->io_len };
                memcpy((uint8_t *)params.contents + poff, &args, sizeof args);
                [ce setArgumentTable:table];
                [ce setComputePipelineState:pso];
                [table setAddress:io_buf.gpuAddress + sl->io_off atIndex:0];
                [table setAddress:stg.gpuAddress + stg_cur atIndex:1];
                [table setAddress:params.gpuAddress + poff atIndex:2];
                [ce dispatchThreads:MTLSizeMake(64, 1, 1) threadsPerThreadgroup:MTLSizeMake(64, 1, 1)];
                ops->blit_add(ops_ctx, stg, stg_cur, sl->pitch, sl->img_bytes, MTLSizeMake(sl->w, sl->h, sl->z), dst_tex, y, l);
                stg_cur += ALIGN_UP(sl->raw_len, 16);
                bcp_cnt++;
            } else {
                ops->blit_add(ops_ctx, io_buf, (size_t)sl->io_off, sl->pitch, sl->img_bytes, MTLSizeMake(sl->w, sl->h, sl->z), dst_tex, y, l);
                raw_cnt++;
            }
        }
    }

    (void)stamp;
    free(slices_copy);

    pthread_mutex_lock(&g_cold_mu);
    g_stats.reload_hits++;
    g_stats.reload_bytes_io += payload_bytes;
    g_stats.reload_bcp_slices += bcp_cnt;
    g_stats.reload_raw_slices += raw_cnt;
    pthread_mutex_unlock(&g_cold_mu);

    return 1;
}

void dm_cold_tex_stats(dm_cold_stats_t *out) {
    if (!out) return;
    pthread_mutex_lock(&g_cold_mu);
    *out = g_stats;
    out->active_entries = g_n_entries;
    out->active_segments = g_segs ? (uint32_t)g_segs.count : 0;
    pthread_mutex_unlock(&g_cold_mu);
}
