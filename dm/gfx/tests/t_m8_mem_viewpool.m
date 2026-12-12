// M8 verification: purgeable texture/buffer lifecycle, lazy <32 MiB pools & non-overlapping chunks, WriteCombined pblock & labels, and MTLTextureViewPool GPU readback
#include "../nvn/nvn_mtl.m"
#include <sys/mman.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static void finish(void) { CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull)); CHECK("GPU has no submission error", !mtl_last_commit_error()); }
static int resident(id o) { pthread_mutex_lock(&g_res_mu); int r = [g_res_objects containsObject:o]; pthread_mutex_unlock(&g_res_mu); return r; }

int main(void) { @autoreleasepool {
    mtl_init();
    g_tu_manual = 1; g_tu_now = 1000;

    // 1. Lazy < 32 MiB pool materialization, non-overlapping big_lookup, WriteCombined pblock, and labels
    {
        size_t small_sz = 1u << 20;
        uint8_t *small_mem = NULL;
        if (posix_memalign((void **)&small_mem, getpagesize(), small_sz)) abort();
        memset(small_mem, 0x33, small_sz);
        mtl_pool_add(small_mem, small_sz);
        pthread_mutex_lock(&g_mu);
        int pi = pool_peek((uint64_t)(uintptr_t)small_mem);
        CHECK("lazy <32 MiB pool has nil buf before first lookup", pi >= 0 && g_pools[pi].buf == nil);
        pthread_mutex_unlock(&g_mu);
        void *mb = NULL; uint64_t mo = 0;
        CHECK("mtl_addr materializes lazy pool", mtl_addr((uint64_t)(uintptr_t)small_mem + 256, 256, &mb, &mo) && mb != NULL && mo == 256);
        id<MTLBuffer> pbuf = (__bridge id<MTLBuffer>)mb;
        CHECK("lazy pool has nvn:pool label", [pbuf.label isEqualToString:@"nvn:pool"]);
        mtl_pool_del(small_mem); mtl_drain(); free(small_mem);

        size_t big_sz = 128ull << 20;
        void *big_mem = mmap(NULL, big_sz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        if (big_mem == MAP_FAILED) abort();
        memset(big_mem, 0x11, 4096);
        mtl_pool_add(big_mem, big_sz);
        void *bb = NULL; uint64_t bo = 0;
        CHECK("big pool intra-stride lookup succeeds", mtl_addr((uint64_t)(uintptr_t)big_mem + 1024, 4096, &bb, &bo) && bb != NULL && bo == 1024);
        id<MTLBuffer> bbuf = (__bridge id<MTLBuffer>)bb;
        CHECK("non-overlapping big_lookup makes <=1x BIG_S chunk (not +BIG_S overlap)", bbuf.length > 0 && bbuf.length <= BIG_S);
        CHECK("big chunk has nvn:big_chunk label", [bbuf.label isEqualToString:@"nvn:big_chunk"]);
        mtl_pool_del(big_mem); mtl_drain(); munmap(big_mem, big_sz);

        size_t uoff = 0;
        id<MTLBuffer> pb = up_shared_alloc(128, &uoff);
        CHECK("g_up_pblock uses WriteCombined and nvn:up_pblock label",
              pb != nil && (pb.resourceOptions & MTLResourceCPUCacheModeWriteCombined) && [pb.label isEqualToString:@"nvn:up_pblock"]);
    }

    // 2. NvPkg two-step fence-gated volatile -> NonVolatile hit & Empty recovery
    {
        size_t sz = 2u << 20;
        uint8_t *mem = NULL;
        if (posix_memalign((void **)&mem, getpagesize(), sz)) abort();
        memset(mem, 0x5a, sz);
        pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem, .size = sz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        mtl_pool_add(mem, sz); nvn_dirty_add_range(mem, sz);
        tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = 99101, .pool = &pool, .mem = mem, .off = 0};
        t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 256, .height = 256, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&t.d, &t.L);
        mtl_tex_init(&t);
        mtl_reg_tex(501, &t, NULL);

        mtl_sub_begin();
        id<MTLTexture> mt1 = (__bridge id<MTLTexture>)tex_mtl_resolve(&t, NULL, 0, NULL);
        CHECK("initial texture upload creates NvPkg", mt1 != nil);
        finish();

        NvPkg *pk = tex_get(t.serial);
        CHECK("NvPkg exists and is resident", pk != nil && pk->tex != nil && resident(pk->tex));
        g_treg_hot[501].used = g_tu_now;
        mtl_sub_begin();
        g_tu_now += PKG_VOLATILE_DS + 10;
        uint64_t marked = pkg_mark_volatile_budget(NULL, PKG_VOLATILE_DS, UINT64_MAX);
        CHECK("pkg_mark_volatile_budget queues pending volatile mark", marked > 0 && pk->volatile_state == 1);
        finish();

        mtl_sub_begin();
        CHECK("mtl_sub_begin promotes pending volatile once fence completes", pk->volatile_state == 2 && atomic_load(&g_vol_pkg_n) >= 1 && atomic_load(&g_vol_pkg_bytes) >= pk->volatile_bytes);
        uint64_t hits_before = atomic_load(&g_vol_hits);
        id<MTLTexture> mt2 = (__bridge id<MTLTexture>)tex_mtl_resolve(&t, NULL, 0, NULL);
        CHECK("tex_mtl_resolve recovers volatile texture zero-copy", mt2 == mt1 && pk->volatile_state == 0 && atomic_load(&g_vol_hits) > hits_before);
        finish();

        // Mark volatile again and force MTLPurgeableStateEmpty to test re-upload fallback
        g_treg_hot[501].used = g_tu_now;
        mtl_sub_begin();
        g_tu_now += PKG_VOLATILE_DS + 10;
        pkg_mark_volatile_budget(NULL, PKG_VOLATILE_DS, UINT64_MAX);
        finish();
        mtl_sub_begin();
        CHECK("second volatile promotion succeeded", pk->volatile_state == 2);
        MTLPurgeableState prev = [pk->tex setPurgeableState:MTLPurgeableStateEmpty];
        (void)prev;
        uint64_t empty_before = atomic_load(&g_vol_empty);
        id<MTLTexture> mt3 = (__bridge id<MTLTexture>)tex_mtl_resolve(&t, NULL, 0, NULL);
        CHECK("Empty volatile texture re-uploads cleanly", mt3 != nil && atomic_load(&g_vol_empty) > empty_before && pk->volatile_state == 0);
        finish();

        mtl_reg_tex(501, NULL, NULL);
        mtl_pool_del(mem); mtl_drain(); nvn_dirty_remove_range(mem); free(mem);
    }

    // 3. geo_big & up_slot & rh_heap volatile round-trips
    {
        mtl_sub_begin();
        uint64_t ga = geo_big_take(4096);
        CHECK("geo_big_take allocates scratch", ga != 0);
        finish();
        geo_big_mark_volatile();
        mtl_sub_begin();
        uint64_t ga2 = geo_big_take(4096);
        CHECK("geo_big_take reuses volatile scratch cleanly", ga2 != 0);
        finish();

        size_t sz = 256 * 1024; void *um = NULL;
        if (posix_memalign(&um, getpagesize(), sz)) abort();
        mtl_sub_begin();
        size_t uoff = 0; id<MTLBuffer> ub = up_alloc(sz, &uoff);
        CHECK("up_alloc succeeds", ub != nil);
        finish();
        up_slot_mark_volatile(1);
        mtl_sub_begin();
        id<MTLBuffer> ub2 = up_alloc(sz, &uoff);
        CHECK("up_alloc restores volatile slot cleanly", ub2 != nil);
        finish();
        free(um);

        MTLTextureDescriptor *hd = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:128 height:128 mipmapped:NO];
        hd.storageMode = MTLStorageModePrivate; hd.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
        MTLSizeAndAlign sa = [g_dev heapTextureSizeAndAlignWithDescriptor:hd];
        int reused = 0;
        id<MTLHeap> h = rh_heap(sa.size, hd.storageMode, hd.cpuCacheMode, hd.hazardTrackingMode, &reused);
        CHECK("rh_heap creates labeled heap", h != nil && [h.label isEqualToString:@"nvn:rt_heap"]);
        if (h) { rh_wait(h); rh_trim(); }
    }

    // 4. MTLTextureViewPool GPU compute readback & fence-safe slot recycling
    if (view_pool_on()) {
        size_t psz = 2u << 20;
        uint8_t *pmem = NULL;
        if (posix_memalign((void **)&pmem, getpagesize(), psz)) abort();
        uint32_t *words = (uint32_t *)pmem;
        for (uint32_t i = 0; i < 4096; i++) words[i] = 0x3f800000u + (i & 15u);   // distinct bit patterns
        // Put recognizable float values at element 0..3 and aligned 2D-row offset 4096 bytes (element 1024)
        float *fwords = (float *)pmem;
        fwords[0] = 1.25f; fwords[1] = 2.5f; fwords[2] = 3.75f; fwords[3] = 5.0f;
        fwords[1024] = 11.5f; fwords[1025] = 22.5f; fwords[1026] = 33.5f; fwords[1027] = 44.5f;

        pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = pmem, .size = psz, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
        mtl_pool_add(pmem, psz);

        // Buffer texture at aligned offset 4096 (for tbuf_rows_binding_rid) and misaligned offset 4 (for tbuf_shadow_rid)
        tex_t tb_aligned = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99201, .pool = &pool, .mem = pmem + 4096, .off = 4096};
        tb_aligned.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32F, .width = 64, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        mtl_tex_init(&tb_aligned);
        mtl_reg_tex(601, &tb_aligned, NULL);

        tex_t tb_shadow = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 99202, .pool = &pool, .mem = pmem + 4, .off = 4};
        tb_shadow.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32F, .width = 16, .height = 1, .depth = 1, .levels = 1, .samples = 1};
        mtl_tex_init(&tb_shadow);
        mtl_reg_tex(602, &tb_shadow, NULL);

        mtl_sub_begin();
        os_unfair_lock_lock(&g_rmu);
        void *tv1 = NULL; uint8_t vtt1 = 0; uint64_t r1 = tex_fast_rid_meta(601, &tv1, &vtt1, NULL);
        void *tv2 = NULL; uint8_t vtt2 = 0; uint64_t r2 = tex_fast_rid_meta(602, &tv2, &vtt2, NULL);
        CHECK("buffer textures resolve", tv1 != NULL && r1 != 0 && tv2 != NULL && r2 != 0);

        nvn_rbind rb_2d = {.kind = NVN_RB_TEX, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .f1d = 1};
        uint64_t rows_rid = 0; __unsafe_unretained id<MTLBuffer> rows_buf = nil;
        CHECK("tbuf_rows_binding_rid succeeds via MTLTextureViewPool",
              tbuf_rows_binding_rid(601, (__bridge id<MTLTexture>)tv1, &rb_2d, 0, NULL, &rows_rid, &rows_buf) && rows_rid != 0 && rows_buf != nil);

        uint64_t shad_rid = 0; __unsafe_unretained id<MTLBuffer> shad_buf = nil;
        uint32_t lead2 = tbuf_lead(602, (__bridge id<MTLTexture>)tv2);
        if (lead2 > 0) {
            CHECK("tbuf_shadow_rid succeeds via MTLTextureViewPool",
                  tbuf_shadow_rid(602, (__bridge id<MTLTexture>)tv2, &shad_rid, &shad_buf) && shad_rid != 0 && shad_buf != nil);
        }

        // Compile a tiny Metal compute shader that reads from texture2d<float> (rows_rid) and optionally texture_buffer<float> (shad_rid)
        NSError *err = nil;
        NSString *src =
            @"#include <metal_stdlib>\n"
             "using namespace metal;\n"
             "struct Args { texture2d<float, access::read> t2d [[id(0)]]; texture_buffer<float, access::read> tbuf [[id(1)]]; };\n"
             "kernel void k_read(constant Args &a [[buffer(0)]], device float *out [[buffer(1)]], constant uint &has_tb [[buffer(2)]]) {\n"
             "    out[0] = a.t2d.read(uint2(0, 0)).x;\n"
             "    out[1] = a.t2d.read(uint2(1, 0)).x;\n"
             "    out[2] = has_tb ? a.tbuf.read(0u).x : 0.0f;\n"
             "    out[3] = has_tb ? a.tbuf.read(1u).x : 0.0f;\n"
             "}\n";
        id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&err];
        if (!lib) fprintf(stderr, "shader compile error: %s\n", err.localizedDescription.UTF8String);
        id<MTLFunction> fn = [lib newFunctionWithName:@"k_read"];
        id<MTLComputePipelineState> pso = [g_dev newComputePipelineStateWithFunction:fn error:&err];
        CHECK("compute pipeline compiled", pso != nil);

        struct { uint64_t t2d; uint64_t tbuf; } ab_data = { rows_rid, shad_rid ? shad_rid : r2 };
        id<MTLBuffer> arg_buf = [g_dev newBufferWithBytes:&ab_data length:sizeof ab_data options:MTLResourceStorageModeShared];
        id<MTLBuffer> out_buf = [g_dev newBufferWithLength:16 options:MTLResourceStorageModeShared];
        uint32_t has_tb = shad_rid ? 1u : 0u;
        id<MTLBuffer> flag_buf = [g_dev newBufferWithBytes:&has_tb length:4 options:MTLResourceStorageModeShared];
        res_add(arg_buf); res_add(out_buf); res_add(flag_buf); res_commit();

        id<MTL4ComputeCommandEncoder> ce = enc_c_begin();
        enc_c_pso(ce, pso);
        if (!g_classic) {
            [g_ct setAddress:arg_buf.gpuAddress atIndex:0];
            [g_ct setAddress:out_buf.gpuAddress atIndex:1];
            [g_ct setAddress:flag_buf.gpuAddress atIndex:2];
            [ce setArgumentTable:g_ct];
        } else {
            [(id<MTLComputeCommandEncoder>)ce setBuffer:arg_buf offset:0 atIndex:0];
            [(id<MTLComputeCommandEncoder>)ce setBuffer:out_buf offset:0 atIndex:1];
            [(id<MTLComputeCommandEncoder>)ce setBuffer:flag_buf offset:0 atIndex:2];
        }
        enc_c_dispatch(ce, MTLSizeMake(1, 1, 1), MTLSizeMake(1, 1, 1));
        enc_c_end(ce);
        os_unfair_lock_unlock(&g_rmu);
        finish();

        const float *got = (const float *)out_buf.contents;
        CHECK("GPU readback from MTLTextureViewPool 2D-row view matches", got[0] == 11.5f && got[1] == 22.5f);
        if (has_tb) CHECK("GPU readback from MTLTextureViewPool shadow view matches", got[2] == 2.5f && got[3] == 3.75f);

        // Verify view pools are NOT in g_res_objects
        for (int i = 0; i < g_tvp_ncache; i++) CHECK("g_tvp_cache not in g_res", !resident(g_tvp_cache[i].pool));
        for (int i = 0; i < g_tvp_ntrans; i++) CHECK("g_tvp_trans not in g_res", !resident(g_tvp_trans[i].pool));

        // Verify fence-safe slot recycling (idle between submissions, and open-submission gated)
        uint64_t rec_before = g_tvp_reclaimed;
        os_unfair_lock_lock(&g_rmu);
        tb2_gone_clear();
        os_unfair_lock_unlock(&g_rmu);
        mtl_sub_begin();
        CHECK("tvp_reclaim_ready recycles retired slots after fence", g_tvp_reclaimed > rec_before);

        // Reuse recycled slot from free list inside an open submission, retire it mid-submission, and verify fence gate
        uint32_t next_before = g_tvp_cache[0].next;
        uint64_t rec_mid = g_tvp_reclaimed;
        os_unfair_lock_lock(&g_rmu);
        uint64_t rows_rid2 = 0; __unsafe_unretained id<MTLBuffer> rows_buf2 = nil;
        CHECK("recycled slot reused via tbuf_rows_binding_rid",
              tbuf_rows_binding_rid(601, (__bridge id<MTLTexture>)tv1, &rb_2d, 0, NULL, &rows_rid2, &rows_buf2) && rows_rid2 != 0 && g_tvp_cache[0].next == next_before);
        tb2_gone_clear();
        os_unfair_lock_unlock(&g_rmu);
        tvp_reclaim_ready();
        CHECK("open-submission retired slot not recycled before fence completes", g_tvp_reclaimed == rec_mid);
        finish();
        mtl_sub_begin();
        CHECK("open-submission retired slot recycled after fence completes", g_tvp_reclaimed > rec_mid);
        finish();

        mtl_reg_tex(601, NULL, NULL);
        mtl_reg_tex(602, NULL, NULL);
        mtl_pool_del(pmem); mtl_drain(); free(pmem);
    }

    printf("t_m8_mem_viewpool: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
