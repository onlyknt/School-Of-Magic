// Milestone M6 hot-path tests and microbenchmarks:
// 1. Compute (nvn_stage == 5) encode_args reuse, CBUF-only patch, OP_UPDATE_UB / pass / submit invalidation, drv_read[0] bypass.
// 2. defer_drain() lock-free O(1) fast-out, single-pass compaction, g_deferred_min_fence update, g_smu trylock hand-back, and concurrent stress.
// 3. pkg_evict_idle_budget() g_treg_serial walk over multi-descriptor serials + sparse high g_ntreg (>= 16384) scaling.
#include "../nvn/nvn_mtl.m"
#include <time.h>

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, label); } } while (0)

static double elapsed_ns(uint64_t t0, uint64_t t1) { return (double)(t1 - t0); }

static void bind_ubo5(int idx, uint64_t addr, uint64_t size) {
    p_bind_buf b = {.stage = 5, .index = idx, .addr = addr, .size = size};
    state_op(OP_BIND_UBO, &b);
}
static void bind_ssbo5(int idx, uint64_t addr, uint64_t size) {
    p_bind_buf b = {.stage = 5, .index = idx, .addr = addr, .size = size};
    state_op(OP_BIND_SSBO, &b);
}

static void test_compute_args_reuse(uint8_t *pool) {
    uint32_t *out = (uint32_t *)(pool + 0x0000);
    uint32_t *u0a = (uint32_t *)(pool + 0x1000);
    uint32_t *u0b = (uint32_t *)(pool + 0x2000);
    uint32_t *u0c = (uint32_t *)(pool + 0x3000);
    out[0] = 0; u0a[0] = 5; u0b[0] = 20; u0c[0] = 100;

    NSError *err = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:
        @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Args { device uint *o [[id(0)]]; constant uint *c [[id(1)]]; };\n"
        "kernel void k_m6(constant Args &a [[buffer(0)]]) { a.o[0] += a.c[0]; }\n"
        options:nil error:&err];
    CHECK(lib != nil, "compiled compute reuse shader");
    if (!lib) return;

    NvShader *sh = [NvShader new];
    sh->stage = 5; sh->fn = [lib newFunctionWithName:@"k_m6"]; sh->rf.nb = 2;
    snprintf(sh->key, sizeof sh->key, "9900000000000001_c");
    sh->ae = [sh->fn newArgumentEncoderWithBufferIndex:0];
    sh->arg_len = sh->ae.encodedLength;
    sh->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
    sh->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
    id<MTLComputePipelineState> pso = [g_dev newComputePipelineStateWithFunction:sh->fn error:&err];
    CHECK(pso != nil, "created compute reuse PSO");

    mtl_sub_begin(); state_reset(); args_dirty_all();
    bind_ssbo5(0, (uint64_t)(uintptr_t)out, 64);
    bind_ubo5(0, (uint64_t)(uintptr_t)u0a, 256);

    id<MTL4ComputeCommandEncoder> ce = enc_c_begin();
    uint64_t e0 = g_stat_args_enc, r0 = g_stat_args_reuse, p0 = g_stat_args_patch;

    // 1. Initial compute encode: must full-encode and stamp submission/pass metadata.
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "initial compute encode");
    CHECK(g_stat_args_enc == e0 + 1 && sh->ab_sub == g_sub_serial && sh->ab_pass == g_pass.serial, "initial compute encode stamped ab_sub and ab_pass");
    enc_c_pso(ce, pso); enc_c_dispatch(ce, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

    // 2. Same compute state again: must reuse without allocating or encoding.
    id<MTLBuffer> buf0 = sh->ab_buf; size_t off0 = sh->ab_off; uint64_t gpu0 = sh->ab_gpu;
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "second compute encode");
    CHECK(g_stat_args_reuse == r0 + 1 && g_stat_args_enc == e0 + 1 && g_stat_args_patch == p0, "identical compute dispatch hits reuse fast path");
    CHECK(sh->ab_buf == buf0 && sh->ab_off == off0 && sh->ab_gpu == gpu0, "compute reuse keeps ab_buf/ab_off/ab_gpu");
    enc_c_pso(ce, pso); enc_c_dispatch(ce, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

    // 3. CBUF-only uniform rebind: hits encode_args_patch_cb, then next identical dispatch reuses.
    bind_ubo5(0, (uint64_t)(uintptr_t)u0b, 256);
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "uniform rebind compute encode");
    CHECK(g_stat_args_patch == p0 + 1 && g_stat_args_enc == e0 + 1, "compute UBO-only change hits CBUF-only patch path");
    enc_c_pso(ce, pso); enc_c_dispatch(ce, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "post-patch repeat compute encode");
    CHECK(g_stat_args_reuse == r0 + 2, "dispatch after CBUF patch reuses");
    enc_c_pso(ce, pso); enc_c_dispatch(ce, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
    enc_c_end(ce);

    // 4. OP_UPDATE_UB (mtl_sub_update -> increments g_npend) invalidates cached compute AB.
    uint32_t new_c = 100;
    mtl_sub_update(&new_c, (uint64_t)(uintptr_t)u0c, sizeof new_c);
    bind_ubo5(0, (uint64_t)(uintptr_t)u0c, 256);
    // Reset ugen to match ab_ugen briefly to prove g_npend alone also triggers invalidation:
    sh->ab_ugen = g_args_ugen[5];
    ce = enc_c_begin();
    uint64_t e_pre_upd = g_stat_args_enc;
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "post OP_UPDATE_UB compute encode");
    CHECK(g_stat_args_enc == e_pre_upd + 1 && sh->ab_npend == g_npend, "g_npend change invalidates compute reuse");
    enc_c_pso(ce, pso); enc_c_dispatch(ce, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
    [ce barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];

    // 5. Pass serial change invalidates compute AB.
    g_pass.serial++;
    uint64_t e_pre_pass = g_stat_args_enc;
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "post g_pass.serial compute encode");
    CHECK(g_stat_args_enc == e_pre_pass + 1 && sh->ab_pass == g_pass.serial, "g_pass.serial change invalidates compute reuse");

    // 6. drv_read[0] bypasses compute reuse even when all generations match.
    sh->rf.drv_read[0] = 1;
    uint64_t e_drv = g_stat_args_enc, r_drv = g_stat_args_reuse;
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "drv_read compute encode 1");
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "drv_read compute encode 2");
    CHECK(g_stat_args_enc == e_drv + 2 && g_stat_args_reuse == r_drv, "rf.drv_read[0] bypasses compute reuse");
    sh->rf.drv_read[0] = 0;

    enc_c_end(ce);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "compute reuse submission 1 completes");
    mtl_drain();
    // out[0] = 5 + 5 + 20 + 20 + 100 = 150
    CHECK(out[0] == 150 && !mtl_last_commit_error(), "GPU output matches expected dispatch sequence (150)");

    // 7. New submission (g_sub_serial / g_arena_epoch change) invalidates previous submission's compute AB.
    mtl_sub_begin();
    ce = enc_c_begin();
    uint64_t e_sub2 = g_stat_args_enc;
    CHECK(encode_args((id<MTLCommandEncoder>)ce, sh, 5, 0), "new submission compute encode");
    CHECK(g_stat_args_enc == e_sub2 + 1 && sh->ab_sub == g_sub_serial && sh->ab_epoch == g_arena_epoch, "new submission invalidates compute reuse");
    enc_c_end(ce);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "compute reuse submission 2 completes");
    mtl_drain();
}

typedef struct {
    pthread_mutex_t mu;
    pthread_cond_t cv;
    int locked;
    int release;
} smu_hold_ctx;

static void *smu_holder_thread(void *arg) {
    smu_hold_ctx *ctx = arg;
    pthread_mutex_lock(&g_smu);
    pthread_mutex_lock(&ctx->mu);
    ctx->locked = 1;
    pthread_cond_broadcast(&ctx->cv);
    while (!ctx->release) pthread_cond_wait(&ctx->cv, &ctx->mu);
    pthread_mutex_unlock(&ctx->mu);
    pthread_mutex_unlock(&g_smu);
    return NULL;
}

typedef struct {
    int count;
    uint64_t base_fence;
} prod_ctx;

static void *defer_producer_thread(void *arg) {
    prod_ctx *p = arg;
    for (int i = 0; i < p->count; i++) {
        @autoreleasepool {
            id obj = (i & 3) == 0 ? (id)[g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared] : (id)[NSObject new];
            if ((i & 3) == 0) res_add(obj);
            defer_obj_at(obj, 0, p->base_fence + (uint64_t)(i % 8));
        }
    }
    return NULL;
}

static void test_defer_drain(void) {
    mtl_drain(); mtl_wait(g_fence, 5000000000ull);
    defer_drain_wait(); res_commit();
    CHECK(defer_count() == 0, "deferred queue starts empty");

    // 1. Empty fast-out.
    CHECK(defer_drain() == 0 && defer_count() == 0, "empty defer_drain fast-out");

    // 2. Non-empty pending fast-out + benchmark.
    uint64_t f_base = atomic_load(&g_done);
    NSObject *p0 = [NSObject new];
    id<MTLBuffer> p1 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
    res_add(p1); res_commit();
    defer_obj_at(p0, 0, f_base + 100);
    defer_obj_at(p1, 0, f_base + 200);
    CHECK(atomic_load(&g_deferred_min_fence) == f_base + 100, "g_deferred_min_fence tracks min pending fence");
    CHECK(defer_drain() == 0 && defer_count() == 2, "defer_drain fast-out skips lock when min_fence > g_done");

    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    volatile int sum = 0;
    for (int i = 0; i < 1000000; i++) sum += defer_drain();
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    CHECK(sum == 0, "1M fast-out defer_drain calls returned 0");
    printf("bench defer_drain fast-out (non-empty, pending): %.2f ns/call\n", elapsed_ns(t0, t1) / 1e6);

    // Clear those 2 pending entries via fence advance.
    atomic_store(&g_done, f_base + 200);
    CHECK(defer_drain() == 0 && defer_count() == 0 && atomic_load(&g_deferred_min_fence) == UINT64_MAX, "defer_drain clears ready entries and resets min_fence to UINT64_MAX");
    res_commit();

    // 3. Mixed ready + pending compaction + keep_resident behavior.
    __weak id wk_ready = nil, wk_pend = nil;
    uint64_t now_done = atomic_load(&g_done);
    id<MTLBuffer> kbuf_hold = nil;
    @autoreleasepool {
        id<MTLBuffer> rbuf = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLBuffer> kbuf = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        id<MTLBuffer> pbuf = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
        res_add(rbuf); res_add(kbuf); res_add(pbuf); res_commit();
        wk_ready = rbuf; wk_pend = pbuf; kbuf_hold = kbuf;
        defer_obj_at(rbuf, 0, now_done + 1);
        defer_obj_at(kbuf, 1, now_done + 1);    // unref only: stays in residency set
        defer_obj_at(pbuf, 0, now_done + 10);   // pending
    }
    atomic_store(&g_done, now_done + 1);
    CHECK(defer_drain() == 0 && defer_count() == 1, "mixed drain leaves only pending entry");
    CHECK(atomic_load(&g_deferred_min_fence) == now_done + 10, "mixed drain updates min_fence to remaining entry");
    res_commit();
    @autoreleasepool {
        id rp = wk_pend;
        pthread_mutex_lock(&g_res_mu); int k_res = [g_res_objects containsObject:kbuf_hold]; pthread_mutex_unlock(&g_res_mu);
        CHECK(wk_ready == nil, "ready entry released");
        CHECK(!defer_contains(kbuf_hold) && k_res, "keep_resident entry left g_deferred and stayed resident");
        CHECK(rp != nil && defer_contains(rp), "pending entry stayed alive in queue");
    }
    res_remove(kbuf_hold); kbuf_hold = nil; res_commit();
    atomic_store(&g_done, now_done + 10);
    CHECK(defer_drain() == 0 && defer_count() == 0, "final pending entry drained");
    res_commit();

    // 4. g_smu busy hand-back: enqueue ahead of g_done (no premature defer_kick), lock g_smu, then advance g_done and drain.
    now_done = atomic_load(&g_done);
    __weak id wk_ns = nil, wk_buf = nil;
    @autoreleasepool {
        NSObject *ns1 = [NSObject new]; NSObject *ns2 = [NSObject new];
        id<MTLBuffer> b1 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> b2 = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        id<MTLBuffer> b_fut = [g_dev newBufferWithLength:256 options:MTLResourceStorageModeShared];
        res_add(b1); res_add(b2); res_add(b_fut); res_commit();
        wk_ns = ns1; wk_buf = b1;
        defer_obj_at(ns1, 0, now_done + 2);
        defer_obj_at(b1, 0, now_done + 1);
        defer_obj_at(ns2, 0, now_done + 2);
        defer_obj_at(b2, 0, now_done + 2);
        defer_obj_at(b_fut, 0, now_done + 50);
    }
    smu_hold_ctx hctx = {PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 0};
    pthread_t th; pthread_create(&th, NULL, smu_holder_thread, &hctx);
    pthread_mutex_lock(&hctx.mu);
    while (!hctx.locked) pthread_cond_wait(&hctx.cv, &hctx.mu);
    pthread_mutex_unlock(&hctx.mu);

    atomic_store(&g_done, now_done + 2);
    int back = defer_drain();
    CHECK(back == 2, "g_smu busy handed back 2 ready MTLAllocation entries");
    CHECK(defer_count() == 3, "g_smu busy already released 2 non-allocation entries and kept 3 buffers");
    CHECK(atomic_load(&g_deferred_min_fence) == now_done + 1, "hand-back restored g_deferred_min_fence to earliest handed-back fence");
    @autoreleasepool {
        id rb = wk_buf;
        CHECK(wk_ns == nil, "non-allocation entry was released while g_smu was held");
        CHECK(rb != nil && defer_contains(rb), "handed-back buffer remains alive in g_deferred");
    }

    pthread_mutex_lock(&hctx.mu);
    hctx.release = 1;
    pthread_cond_broadcast(&hctx.cv);
    pthread_mutex_unlock(&hctx.mu);
    pthread_join(th, NULL);

    CHECK(defer_drain() == 0 && defer_count() == 1, "subsequent drain releases handed-back buffers once g_smu free");
    CHECK(atomic_load(&g_deferred_min_fence) == now_done + 50, "min_fence reflects future buffer");
    res_commit();
    @autoreleasepool { CHECK(wk_buf == nil, "handed-back buffer released after drain"); }
    atomic_store(&g_done, now_done + 50);
    defer_drain(); res_commit();
    CHECK(defer_count() == 0, "cleanup after hand-back test");

    // 5. Concurrent enqueue + drain stress.
    now_done = atomic_load(&g_done);
    prod_ctx pctx = {400, now_done + 1};
    pthread_t pth; pthread_create(&pth, NULL, defer_producer_thread, &pctx);
    for (int step = 0; step < 8; step++) {
        atomic_store(&g_done, now_done + 1 + (uint64_t)step);
        defer_drain();
        sched_yield();
    }
    pthread_join(pth, NULL);
    atomic_store(&g_done, now_done + 16);
    defer_drain_wait(); res_commit();
    CHECK(defer_count() == 0, "concurrent enqueue/drain loses no entries and empties cleanly");
}

static void test_pkg_evict_sparse_treg(void) {
    mtl_drain(); mtl_wait(g_fence, 5000000000ull);
    defer_drain_wait(); res_commit();

    g_tu_manual = 1; g_tu_now = 1000;
    enum { NPKG = 200, NACTIVE = 20, ID_BASE = 2000, ID_STRIDE = 73 }; // max tid ~ 2000 + 200*73 = 16600 >= 16384
    size_t pool_len = NPKG * 16384;
    uint8_t *mem = NULL;
    if (posix_memalign((void **)&mem, getpagesize(), pool_len)) abort();
    memset(mem, 0x33, pool_len);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem, .size = pool_len, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    mtl_pool_add(mem, pool_len);

    MTLTextureDescriptor *td = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:64 height:64 mipmapped:NO];
    td.storageMode = MTLStorageModeShared;

    uint64_t *sers = malloc(NPKG * sizeof *sers);
    tex_t *ts = calloc(NPKG, sizeof *ts);
    for (int i = 0; i < NPKG; i++) {
        sers[i] = 9900000ull + (uint64_t)i;
        ts[i] = (tex_t){.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = sers[i], .pool = &pool, .mem = mem + (size_t)i * 16384, .off = (int64_t)(i * 16384)};
        ts[i].d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 64, .height = 64, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&ts[i].d, &ts[i].L);
        ts[i].L.size = 16384;

        id<MTLTexture> mt = [g_dev newTextureWithDescriptor:td];
        res_add(mt);
        NvPkg *pk = [NvPkg new];
        pk->tex = mt; pk->mem = (uintptr_t)ts[i].mem; pk->size = ts[i].L.size;
        pk->used_tu = 500;
        serial_put(sers[i], pk);

        // Register two texture IDs per serial at sparse indices (>= 16384 at tail) to test g_treg_serial multi-descriptor chains!
        int id_a = ID_BASE + i * ID_STRIDE;
        int id_b = id_a + 1;
        mtl_reg_tex(id_a, &ts[i], NULL);
        mtl_reg_tex(id_b, &ts[i], NULL);
        g_treg_hot[id_a].used = 500;                                  // stale first descriptor
        g_treg_hot[id_b].used = (i < NACTIVE) ? 1000 : 500;           // active packages only fresh on second descriptor in chain
    }
    res_commit();
    CHECK(g_ntreg >= 16384, "sparse g_ntreg reached >= 16384 slots");

    unsigned evicted = 0;
    uint64_t t0 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    uint64_t bytes = pkg_evict_idle_budget(&evicted, 400, 64ull << 20);
    uint64_t t1 = clock_gettime_nsec_np(CLOCK_MONOTONIC);
    printf("bench pkg_evict_idle_budget (npkg=%d, sparse ntreg=%d): %.1f us (evicted=%u, bytes=%llu)\n",
           NPKG, g_ntreg, elapsed_ns(t0, t1) / 1e3, evicted, (unsigned long long)bytes);

    CHECK(evicted == NPKG - NACTIVE, "evicted all 180 idle NvPkgs and spared all 20 active multi-descriptor ones");
    int active_ok = 1, idle_gone = 1, desc_marked = 1;
    for (int i = 0; i < NPKG; i++) {
        int id_a = ID_BASE + i * ID_STRIDE, id_b = id_a + 1;
        if (i < NACTIVE) {
            if (!tex_get(sers[i])) active_ok = 0;
            if (g_treg[id_a].evicted || g_treg[id_b].evicted) desc_marked = 0;
        } else {
            if (tex_get(sers[i]) != nil) idle_gone = 0;
            if (!g_treg[id_a].evicted || !g_treg[id_b].evicted) desc_marked = 0;
        }
    }
    CHECK(active_ok, "multi-descriptor second slot freshness spared all 20 active NvPkgs");
    CHECK(idle_gone, "all 180 idle NvPkgs evicted");
    CHECK(desc_marked, "both descriptor slots of evicted serials marked evicted via g_treg_serial");

    // Clean up registrations & active packages.
    for (int i = 0; i < NPKG; i++) {
        int id_a = ID_BASE + i * ID_STRIDE, id_b = id_a + 1;
        mtl_reg_tex(id_a, NULL, NULL); mtl_reg_tex(id_b, NULL, NULL);
        if (i < NACTIVE) serial_del(sers[i]);
    }
    defer_drain_wait(); res_commit();
    mtl_pool_del(mem);
    defer_drain_wait(); res_commit();
    free(sers); free(ts); free(mem);
}

int main(void) { @autoreleasepool {
    mtl_init();
    size_t psz = 64 * 1024; uint8_t *pool = NULL;
    if (posix_memalign((void **)&pool, getpagesize(), psz)) abort();
    memset(pool, 0, psz);
    mtl_pool_add(pool, psz);

    test_compute_args_reuse(pool);
    test_defer_drain();
    test_pkg_evict_sparse_treg();

    defer_drain_wait(); res_commit();
    mtl_pool_del(pool);
    defer_drain_wait(); res_commit();
    free(pool);

    printf("t_m6_hotpaths: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
