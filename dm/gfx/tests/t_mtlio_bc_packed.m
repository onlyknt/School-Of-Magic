// End-to-end Metal I/O (MTLIOCommandQueue) + bc_packed cold-texture streaming test:
// - CPU + Metal 4 GPU round-trip bit-exactness across BC1, BC3 (DXT5), BC4, BC5 + mip tails
// - Cold eviction (pkg_evict_idle_budget) -> background bc_packed compression -> MTLIOFileHandle segment
// - Reload via MTLIOCommandQueue + MTLSharedEvent -> Metal 4 compute decode -> byte-for-byte GPU texture readback
// - Guest dirty-write invalidation & fallback, pool destruction invalidation, and MTLIO tryCancel()
#include "../nvn/nvn_mtl.m"
#include "../tex/bc_packed.h"

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static void finish(void) {
    CHECK("submission completes", mtl_wait(mtl_sub_commit(), 10000000000ull));
    CHECK("GPU has no submission error", !mtl_last_commit_error());
}

// Fill valid BC1/3/4/5 blocks with mix of flat runs, dictionaries, gradients, and deltas so bc_packed exercises all paths.
static void fill_pattern_blocks(uint8_t *dst, uint32_t w, uint32_t h, size_t bpb, uint32_t seed) {
    size_t bx = w / 4, by = h / 4, nb = bx * by;
    for (size_t i = 0; i < nb; i++) {
        uint8_t *b = dst + i * bpb;
        uint32_t v = (uint32_t)((i % 17) * 2654435761u + seed);
        if ((i % 4) != 0) {
            memset(b, (uint8_t)((seed + (i / 16)) & 0xff), bpb);
        } else {
            for (size_t j = 0; j < bpb; j++) {
                v = v * 1664525u + 1013904223u;
                b[j] = (uint8_t)((v >> 16) & 0xff);
            }
        }
    }
}

static void readback_tex_level(id<MTLTexture> tex, unsigned level, void *dst, size_t pitch, size_t slice_bytes, uint32_t w, uint32_t h) {
    id<MTLBuffer> rb = [g_dev newBufferWithLength:slice_bytes options:MTLResourceStorageModeShared | m4_res_hazard()];
    CHECK("readback buffer allocated", rb != nil);
    res_add(rb);
    res_commit();
    id<MTL4CommandAllocator> al = [g_dev newCommandAllocator];
    id<MTL4CommandBuffer> cb = [g_dev newCommandBuffer];
    [al reset];
    [cb beginCommandBufferWithAllocator:al];
    id<MTL4ComputeCommandEncoder> ce = [cb computeCommandEncoder];
    [ce barrierAfterQueueStages:MTLStageAll beforeStages:MTLStageAll visibilityOptions:resource_vis()];
    [ce copyFromTexture:tex sourceSlice:0 sourceLevel:level sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1) toBuffer:rb destinationOffset:0
     destinationBytesPerRow:pitch destinationBytesPerImage:slice_bytes];
    [ce endEncoding];
    CHECK("readback blit completes", m4_util_commit_wait(cb, al, "readback_cold_tex", @[rb]));
    memcpy(dst, rb.contents, slice_bytes);
}

int main(void) { @autoreleasepool {
    mtl_init();
    g_tu_manual = 1; g_tu_now = 1000;

    int expect_off = getenv("DM_MTLIO_COLD") && atoi(getenv("DM_MTLIO_COLD")) == 0;
    if (expect_off) {
        CHECK("DM_MTLIO_COLD=0 disables cold streaming", !dm_cold_tex_enabled());
        printf("t_mtlio_bc_packed (disabled mode): %d checks, %d failed\n", checks, failed);
        return failed != 0;
    }

    CHECK("cold tex streaming initializes with MTLIO", dm_cold_tex_enabled() && dm_cold_tex_io_queue() != nil && dm_cold_tex_io_event() != nil);

    // 1. CPU bc_packed DXT5 BC3 direct round-trip check
    {
        uint32_t w = 64, h = 256, nstrips = 0;
        size_t raw_sz = (size_t)(w / 4) * (h / 4) * 16;
        uint8_t *raw = malloc(raw_sz);
        uint8_t *dec = calloc(1, raw_sz);
        size_t maxc = packed_bc3_maxsize(w, h);
        uint8_t *cmp = malloc(maxc);
        fill_pattern_blocks(raw, w, h, 16, 0x3333u);
        bcp_context *ctx = bcp_init(NULL);
        CHECK("bcp_init succeeds", ctx != NULL);
        size_t clen = bcp_compress_bc3_dxt5(ctx, raw, w, h, cmp, maxc, &nstrips);
        CHECK("bcp_compress_bc3_dxt5 shrinks and uses 64 strips", clen > 0 && clen < raw_sz && nstrips == 64);
        int all_ok = 1;
        for (uint32_t s = 0; s < nstrips; s++) all_ok &= bcp_decompress_bc3_dxt5(ctx, cmp, clen, w, h, nstrips, dec, s);
        CHECK("bcp_decompress_bc3_dxt5 CPU roundtrip is bit-exact", all_ok && memcmp(raw, dec, raw_sz) == 0);
        bcp_terminate(ctx);
        free(raw); free(dec); free(cmp);
    }

    // 2. End-to-end eviction -> bc_packed -> MTLIO reload -> GPU readback for BC1, BC3, BC4, BC5 with mip tails
    struct { int fmt; uint32_t w, h, levels; const char *name; } cases[] = {
        { 0x42, 512, 512, 10, "BC1_RGBA_512" }, // 0x42 = NVN_FORMAT_RGBA_DXT1 -> BC1 (10 mips: 512..256 bcp, 128..1 raw tail)
        { 0x44, 256, 256, 9,  "BC3_DXT5_256" }, // 0x44 = NVN_FORMAT_RGBA_DXT5 -> BC3 DXT5
        { 0x49, 256, 512, 2,  "BC4_256x512"  }, // 0x49 = NVN_FORMAT_RGTC1_UNORM -> BC4 (non-square, both mips >=256h? mip0=256x512 bcp, mip1=128x256 bcp)
        { 0x4b, 256, 256, 4,  "BC5_256"      }, // 0x4b = NVN_FORMAT_RGTC2_UNORM -> BC5
    };
    enum { NC = 4, ID0 = 600 };

    size_t pool_sz = 32u << 20;
    uint8_t *mem = NULL;
    if (posix_memalign((void **)&mem, getpagesize(), pool_sz)) abort();
    memset(mem, 0, pool_sz);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem, .size = pool_sz,
                   .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    mtl_pool_add(mem, pool_sz);
    nvn_dirty_add_range(mem, pool_sz);

    tex_t texs[NC];
    uint8_t *expected[NC][16];
    size_t exp_pitch[NC][16], exp_bytes[NC][16];
    memset(expected, 0, sizeof expected);

    size_t pool_cur = 0;
    for (int c = 0; c < NC; c++) {
        memset(&texs[c], 0, sizeof texs[c]);
        texs[c] = (tex_t){
            .magic = MAGIC('T', 'E', 'X', 0),
            .has_layout = 1,
            .serial = 77000 + (uint64_t)c,
            .pool = &pool,
            .mem = mem + pool_cur,
            .off = (int64_t)pool_cur,
        };
        texs[c].d = (nvn_texdesc){
            .target = NVN_TEXTURE_TARGET_2D,
            .format = cases[c].fmt,
            .width = cases[c].w,
            .height = cases[c].h,
            .depth = 1,
            .levels = cases[c].levels,
            .samples = 1,
        };
        nvn_tex_layout(&texs[c].d, &texs[c].L);
        size_t alloc_sz = (texs[c].L.size + (size_t)getpagesize() - 1) & ~((size_t)getpagesize() - 1);
        dm_guest_write_prepare(texs[c].mem, alloc_sz);

        int bw = 1, bh = 1;
        int bpb = nvn_fmt_bpb(cases[c].fmt, &bw, &bh);
        for (uint32_t l = 0; l < cases[c].levels; l++) {
            uint32_t lw = MAX(cases[c].w >> l, 1u), lh = MAX(cases[c].h >> l, 1u);
            size_t pitch = (size_t)((lw + bw - 1) / bw) * bpb;
            size_t rows = (size_t)(lh + bh - 1) / bh;
            exp_pitch[c][l] = pitch;
            exp_bytes[c][l] = pitch * rows;
            expected[c][l] = malloc(exp_bytes[c][l]);
            fill_pattern_blocks(expected[c][l], ((lw + 3u) & ~3u), ((lh + 3u) & ~3u), (size_t)bpb, 0x1000u * (uint32_t)(c + 1) + l * 31u);
            CHECK("swizzle test data into guest storage", nvn_swizzle(&texs[c].d, l, 0, expected[c][l], pitch, texs[c].mem) == 0);
        }
        pool_cur += alloc_sz;
        mtl_tex_init(&texs[c]);
        mtl_reg_tex(ID0 + c, &texs[c], NULL);
    }

    // Initial GPU upload via tex_mtl_resolve (upload from guest storage)
    for (int c = 0; c < NC; c++) {
        mtl_sub_begin();
        id<MTLTexture> mt = (__bridge id<MTLTexture>)tex_mtl_resolve(&texs[c], NULL, 0, NULL);
        CHECK("initial upload creates NvPkg texture", mt != nil && [tex_get(texs[c].serial) isKindOfClass:[NvPkg class]]);
        finish();
    }

    // Age and evict all 4 textures cleanly via pkg_evict_idle_budget
    g_tu_now += PKG_IDLE_DS + 20;
    uint32_t stale_tu = g_tu_now - PKG_IDLE_DS - 10;
    for (int c = 0; c < NC; c++) {
        g_treg[ID0 + c].used = stale_tu;
        NvPkg *pk = tex_get(texs[c].serial);
        if (pk) pk->used_tu = stale_tu;
    }
    unsigned ev_n = 0;
    uint64_t ev_b = pkg_evict_idle_budget(&ev_n, PKG_IDLE_DS, 0);
    CHECK("all 4 BC textures evicted", ev_n == NC && ev_b > 0);
    for (int c = 0; c < NC; c++) CHECK("serial cleared on eviction", tex_get(texs[c].serial) == nil);
    mtl_drain();

    // Flush background compression -> seal immutable segment backed by MTLIOFileHandle
    dm_cold_tex_flush();
    dm_cold_stats_t st;
    dm_cold_tex_stats(&st);
    CHECK("all 4 evicted BC textures compressed into cold MTLIO segment",
          st.compressed == NC && st.sealed_segments >= 1 && st.active_entries == NC &&
          st.compressed_out_bytes > 0 && st.compressed_out_bytes < st.compressed_in_bytes);
    fprintf(stderr, "[t_mtlio_bc_packed] packed %llu KB -> %llu KB (%.2fx ratio) across %u segment(s)\n",
            (unsigned long long)(st.compressed_in_bytes >> 10),
            (unsigned long long)(st.compressed_out_bytes >> 10),
            (double)st.compressed_in_bytes / (double)MAX(st.compressed_out_bytes, 1ull),
            st.active_segments);

    // Reload all 4 textures together in one submission batch via MTLIOCommandQueue + Metal 4 compute!
    mtl_sub_begin();
    id<MTLTexture> reloaded[NC];
    for (int c = 0; c < NC; c++) {
        reloaded[c] = (__bridge id<MTLTexture>)tex_mtl_resolve(&texs[c], NULL, 0, NULL);
        CHECK("cold-evicted texture reloads", reloaded[c] != nil && [tex_get(texs[c].serial) isKindOfClass:[NvPkg class]]);
    }
    finish();

    dm_cold_tex_stats(&st);
    CHECK("all 4 reloads hit MTLIO + bc_packed cache",
          st.reload_hits == NC && st.reload_bcp_slices >= 4 && st.reload_raw_slices >= 10);

    // Verify every mip level of every reloaded texture is byte-exact on the GPU!
    for (int c = 0; c < NC; c++) {
        for (uint32_t l = 0; l < cases[c].levels; l++) {
            uint32_t lw = MAX(cases[c].w >> l, 1u), lh = MAX(cases[c].h >> l, 1u);
            uint8_t *got = calloc(1, exp_bytes[c][l]);
            readback_tex_level(reloaded[c], l, got, exp_pitch[c][l], exp_bytes[c][l], lw, lh);
            int eq = memcmp(got, expected[c][l], exp_bytes[c][l]) == 0;
            if (!eq) fprintf(stderr, "MISMATCH: %s level %u (%ux%u)\n", cases[c].name, l, lw, lh);
            CHECK("reloaded mip matches original blocks bit-for-bit", eq);
            free(got);
        }
        reloaded[c] = nil;
    }

    // 3. Guest dirty-write invalidation check on BC1 (case 0): modify guest bytes while cold -> must miss cache and upload modified blocks!
    {
        g_tu_now += PKG_IDLE_DS + 20;
        uint32_t stale2 = g_tu_now - PKG_IDLE_DS - 10;
        for (int c = 0; c < NC; c++) {
            uint32_t ts = (c == 0) ? stale2 : g_tu_now;
            g_treg[ID0 + c].used = ts;
            NvPkg *pk = tex_get(texs[c].serial);
            if (pk) pk->used_tu = ts;
        }
        unsigned ev2 = 0;
        pkg_evict_idle_budget(&ev2, PKG_IDLE_DS, 0);
        CHECK("BC1 evicted for dirty invalidation test", ev2 == 1 && tex_get(texs[0].serial) == nil);
        dm_cold_tex_flush();

        // Modify mip 0 of texs[0] in guest memory
        fill_pattern_blocks(expected[0][0], cases[0].w, cases[0].h, 8, 0xFACEB00Cu);
        dm_guest_write_prepare(texs[0].mem, texs[0].L.size);
        CHECK("re-swizzle modified BC1 mip0", nvn_swizzle(&texs[0].d, 0, 0, expected[0][0], exp_pitch[0][0], texs[0].mem) == 0);

        uint64_t misses0 = st.reload_misses;
        mtl_sub_begin();
        id<MTLTexture> mod_tex = (__bridge id<MTLTexture>)tex_mtl_resolve(&texs[0], NULL, 0, NULL);
        CHECK("dirty texture reloads via fallback", mod_tex != nil);
        finish();
        dm_cold_tex_stats(&st);
        CHECK("dirty write caused cold-cache miss & invalidation", st.reload_misses > misses0);

        uint8_t *got = calloc(1, exp_bytes[0][0]);
        readback_tex_level(mod_tex, 0, got, exp_pitch[0][0], exp_bytes[0][0], cases[0].w, cases[0].h);
        CHECK("modified mip0 contains updated guest blocks (not stale cold cache)", memcmp(got, expected[0][0], exp_bytes[0][0]) == 0);
        free(got);
        mod_tex = nil;
    }

    // 4. MTLIOCommandBuffer tryCancel() smoke check on cold queue
    {
        id<MTLIOCommandBuffer> ccb = [dm_cold_tex_io_queue() commandBuffer];
        uint64_t cv = dm_cold_tex_io_event().signaledValue + 1000u;
        [ccb signalEvent:dm_cold_tex_io_event() value:cv];
        [ccb commit];
        [ccb tryCancel];
        [ccb waitUntilCompleted];
        CHECK("MTLIOCommandBuffer tryCancel finishes cleanly",
              ccb.status == MTLIOStatusCancelled || ccb.status == MTLIOStatusComplete);
    }

    // 5. Pool destruction invalidates active cold cache entries cleanly
    for (int c = 0; c < NC; c++) {
        mtl_reg_tex(ID0 + c, NULL, NULL);
        mtl_tex_release(&texs[c]);
        for (uint32_t l = 0; l < cases[c].levels; l++) free(expected[c][l]);
    }
    mtl_drain();
    mtl_alias_drop_pool(&pool);
    nvn_dirty_remove_range(mem);
    mtl_pool_del(mem);
    mtl_drain();
    free(mem);

    dm_cold_tex_stats(&st);
    CHECK("pool teardown invalidated remaining cold entries", st.active_entries == 0);

    printf("t_mtlio_bc_packed: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
