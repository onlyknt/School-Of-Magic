// M9 Part 2 verification:
// - dm_sparse_off host specialization (FN_OFF_SPARSE, g_sbuf_sparse_seen, DM_NVN_SPARSE_STORAGE_FC=0, first sparse dispatch re-fetch)
// - dm_loop_off host specialization (default loop_guard_on() == 0 -> dm_loop_off = YES, DM_NVN_LOOP_GUARD=1 -> dm_loop_off = NO, zero MTL_DEBUG_LAYER=1 errors)
// - MTL4ComputePipelineDescriptor & MTLComputePipelineDescriptor threadGroupSizeIsMultipleOfThreadExecutionWidth for 4x4x4, 8x8x1, 16x16x1 vs 7x1x1
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft
#include <sys/mman.h>

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)

static void finish(void) {
    uint64_t f = mtl_sub_commit();
    CHECK("submission completes", mtl_wait(f, 5000000000ull));
    mtl_drain();
    CHECK("no GPU submission error", !mtl_last_commit_error());
}

static NvShader *make_cs(id<MTLLibrary> lib, NSString *entry, const char *key, uint16_t tx, uint16_t ty, uint16_t tz, uint32_t sblen, uint32_t loop_sites) {
    NvShader *cs = [NvShader new];
    cs->stage = 5;
    snprintf(cs->key, sizeof cs->key, "%s", key);
    NSError *err = nil;
    cs->fn = fn_load(lib, entry, &err);
    if (!cs->fn) {
        fprintf(stderr, "fn_load(%s) failed: %s\n", entry.UTF8String, err ? err.localizedDescription.UTF8String : "?");
        return nil;
    }
    cs->ae = [cs->fn newArgumentEncoderWithBufferIndex:0];
    cs->rf.tg[0] = tx; cs->rf.tg[1] = ty; cs->rf.tg[2] = tz;
    cs->rf.sblen = sblen;
    cs->rf.loop_sites = loop_sites;
    if (sblen) {
        cs->rf.nb = 3;
        cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 0, .reg = 0, .aid = 0, .sbx = 1};
        cs->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 1, .aid = 1, .sbx = 2};
        cs->rf.b[2] = (nvn_rbind){.kind = NVN_RB_SBLEN, .rw = 0, .reg = 0, .aid = 2};
    } else {
        cs->rf.nb = 1;
        cs->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
    }
    return cs;
}

static void test_tg_mult32(id<MTLDevice> dev) {
    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Args { device uint *out [[id(0)]]; };\n"
        "kernel void tg_kern(constant Args &a [[buffer(0)]], uint3 lid [[thread_position_in_threadgroup]], uint3 tsz [[threads_per_threadgroup]]) {\n"
        "    if (lid.x == 0 && lid.y == 0 && lid.z == 0) a.out[0] = tsz.x * tsz.y * tsz.z;\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    CHECK("tg test library compiles", lib != nil);
    if (!lib) return;
    objc_setAssociatedObject(lib, &g_lib_tag, @"m9tg", OBJC_ASSOCIATION_COPY_NONATOMIC);

    struct { uint16_t x, y, z; int want_mult32; const char *key; } cases[] = {
        {4, 4, 4, 1, "m9tg_4x4x4"},
        {8, 8, 1, 1, "m9tg_8x8x1"},
        {16, 16, 1, 1, "m9tg_16x16x1"},
        {7, 1, 1, 0, "m9tg_7x1x1"},
    };
    size_t page = (size_t)getpagesize();
    uint8_t *mem = NULL;
    if (posix_memalign((void **)&mem, page, page)) abort();
    mtl_pool_add(mem, page);

    for (unsigned i = 0; i < sizeof cases / sizeof cases[0]; i++) {
        NvShader *cs = make_cs(lib, @"tg_kern", cases[i].key, cases[i].x, cases[i].y, cases[i].z, 0, 0);
        CHECK("tg shader created", cs != nil);
        if (!cs) continue;
        CHECK("cs_tg_mult32 matches expected", cs_tg_mult32(cs) == cases[i].want_mult32);

        MTL4ComputePipelineDescriptor *d0 = [MTL4ComputePipelineDescriptor new];
        d0.computeFunctionDescriptor = fn4_of_b(cs->fn, 0);
        d0.threadGroupSizeIsMultipleOfThreadExecutionWidth = NO;
        MTL4ComputePipelineDescriptor *d1 = [MTL4ComputePipelineDescriptor new];
        d1.computeFunctionDescriptor = fn4_of_b(cs->fn, 0);
        d1.threadGroupSizeIsMultipleOfThreadExecutionWidth = YES;
        CHECK("arch_key distinguishes threadGroupSizeIsMultipleOfThreadExecutionWidth", arch_key(d0) != 0 && arch_key(d1) != 0 && arch_key(d0) != arch_key(d1));

        NvShader *builtin_cs = [NvShader new];
        builtin_cs->builtin = "builtin"; builtin_cs->rf.tg[0] = 64; builtin_cs->rf.tg[1] = builtin_cs->rf.tg[2] = 1;
        CHECK("builtin shader leaves cs_tg_mult32 off", cs_tg_mult32(builtin_cs) == 0);

        id<MTLComputePipelineState> ps = dispatch_pso(cs);
        CHECK("tg dispatch_pso succeeds", ps != nil);

        memset(mem, 0, page);
        prog_t p = {.serial = 990100u + i};
        NvProg *np = [NvProg new]; np->sh[5] = cs;
        serial_put(p.serial, np);
        mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
        S.cprog = &p;
        S.ssbo[5][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)mem, .size = 256};
        p_dispatch dp = {.x = 1, .y = 1, .z = 1};
        dispatch(&dp);
        finish();
        uint32_t want = (uint32_t)cases[i].x * cases[i].y * cases[i].z;
        CHECK("tg dispatch writes expected threadgroup size on GPU", *(uint32_t *)mem == want);
    }

    mtl_pool_del(mem); mtl_drain(); free(mem);
}

static void test_loop_opt(id<MTLDevice> dev, int expect_guard) {
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "constant bool dm_loop_off [[function_constant(%u)]];\n"
        "struct dm_loop_state { device atomic_uint *abort; atomic_uint hit; };\n"
        "static inline __attribute__((always_inline)) bool dm_lg_go(thread uint &n, device dm_loop_state &s, uint site) {\n"
        "    if (is_function_constant_defined(dm_loop_off) && dm_loop_off) return true;\n"
        "    if (++n < 16u) return true;\n"
        "    if (n == 16u) { atomic_fetch_min_explicit(&s.hit, site, memory_order_relaxed); atomic_store_explicit(s.abort, 1u, memory_order_relaxed); }\n"
        "    return false;\n"
        "}\n"
        "struct Args { device uint *out [[id(0)]]; };\n"
        "kernel void loop_kern(constant Args &a [[buffer(0)]], device dm_loop_state &dm_loop [[buffer(%u)]], uint tid [[thread_index_in_threadgroup]]) {\n"
        "    if (tid != 0u) return;\n"
        "    uint dm_lg = 0u;\n"
        "    uint count = 0u;\n"
        "    for (uint i = 0u; (i < 64u) && dm_lg_go(dm_lg, dm_loop, 1u); i++) count++;\n"
        "    a.out[0] = count;\n"
        "    a.out[1] = (is_function_constant_defined(dm_loop_off) && dm_loop_off) ? 1u : 0u;\n"
        "}\n", (unsigned)DMSH_LOOP_OFF_FC, (unsigned)DMSH_LOOP_SLOT];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    CHECK("loop test library compiles", lib != nil);
    if (!lib) return;

    CHECK("loop_guard_on matches expected env mode", loop_guard_on() == expect_guard);
    NvShader *cs = make_cs(lib, @"loop_kern", "m9loop_kern", 32, 1, 1, 0, 1);
    CHECK("loop shader created", cs != nil);
    if (!cs) return;
    CHECK("cs_has_loop_off_fc detects dm_loop_off", cs_has_loop_off_fc(cs) == 1);
    CHECK("fd_host_fc accepts dm_loop_off base", fd_host_fc(fn4_of(cs->fn)) == 1);
    CHECK("fd_host_fc accepts FN_OFF_LOOP", fd_host_fc(fn4_of_b(cs->fn, FN_OFF_LOOP)) == 1);
    MTL4SpecializedFunctionDescriptor *pre = (MTL4SpecializedFunctionDescriptor *)pre_fn(lib, @"loop_kern");
    CHECK("pre_fn specializes dm_loop_off", pre != nil && fd_host_fc(pre) == 1);
    CHECK("fn_off FN_OFF_LOOP produces distinct descriptor", fn4_of_b(cs->fn, FN_OFF_LOOP) != fn4_of(cs->fn));

    size_t page = (size_t)getpagesize();
    uint8_t *mem = NULL;
    if (posix_memalign((void **)&mem, page, page)) abort();
    memset(mem, 0, page);
    mtl_pool_add(mem, page);

    prog_t p = {.serial = 990200};
    NvProg *np = [NvProg new]; np->sh[5] = cs;
    serial_put(p.serial, np);
    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    S.cprog = &p;
    S.ssbo[5][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)mem, .size = 256};
    p_dispatch dp = {.x = 1, .y = 1, .z = 1};
    dispatch(&dp);
    finish();

    uint32_t *out = (uint32_t *)(void *)mem;
    if (expect_guard) {
        CHECK("DM_NVN_LOOP_GUARD=1 enforces watchdog cap (15 iterations)", out[0] == 15u);
        CHECK("DM_NVN_LOOP_GUARD=1 specializes dm_loop_off = NO", out[1] == 0u);
    } else {
        CHECK("default off bypasses watchdog (all 64 iterations)", out[0] == 64u);
        CHECK("default off specializes dm_loop_off = YES", out[1] == 1u);
    }
    mtl_pool_del(mem); mtl_drain(); free(mem);
}

static void test_sparse_opt(id<MTLDevice> dev, int force_fc0) {
    NSString *src = [NSString stringWithFormat:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "constant bool dm_sparse_off [[function_constant(%u)]];\n"
        "struct L { uint4 m[48]; };\n"
        "static __attribute__((noinline)) ulong dmsh_sparse_storage_address_slow(bool _in, uint _idx, uint4 _pt) {\n"
        "    if (_in || _idx >= _pt.w) return 0ull;\n"
        "    uint at = _idx + _pt.z;\n"
        "    ulong page = reinterpret_cast<device ulong *>(as_type<ulong>(_pt.xy))[at >> 10];\n"
        "    return page ? (page + ((at & 1023u) << 2)) : 0ull;\n"
        "}\n"
        "static inline __attribute__((always_inline)) ulong dmsh_sparse_storage_address(bool _in, uint _idx, uint4 _pt) {\n"
        "    if (is_function_constant_defined(dm_sparse_off) && dm_sparse_off) return 0ull;\n"
        "    return dmsh_sparse_storage_address_slow(_in, _idx, _pt);\n"
        "}\n"
        "struct Args { device uint *src [[id(0)]]; device uint *dst [[id(1)]]; constant L &t [[id(2)]]; };\n"
        "kernel void sparse_kern(constant Args &a [[buffer(0)]], uint tid [[thread_index_in_threadgroup]]) {\n"
        "    if (tid != 0u) return;\n"
        "    uint idx = 0x80000u / 4u;\n"
        "    bool in = (idx + a.t.m[0].x) < a.t.m[0].y;\n"
        "    ulong sp = dmsh_sparse_storage_address(in, idx, a.t.m[16]);\n"
        "    uint val = in ? a.src[idx] : (sp ? *reinterpret_cast<device uint *>(sp) : 0u);\n"
        "    a.dst[0] = val;\n"
        "    a.dst[1] = (is_function_constant_defined(dm_sparse_off) && dm_sparse_off) ? 1u : 0u;\n"
        "}\n", (unsigned)DMSH_SPARSE_OFF_FC];
    NSError *err = nil;
    id<MTLLibrary> lib = [dev newLibraryWithSource:src options:nil error:&err];
    CHECK("sparse test library compiles", lib != nil);
    if (!lib) return;

    NvShader *cs = make_cs(lib, @"sparse_kern", "m9sparse_kern", 32, 1, 1, 1, 0);
    CHECK("sparse shader created", cs != nil);
    if (!cs) return;
    CHECK("fd_host_fc accepts dm_sparse_off base", fd_host_fc(fn4_of(cs->fn)) == 1);
    CHECK("fd_host_fc accepts FN_OFF_SPARSE", fd_host_fc(fn4_of_b(cs->fn, FN_OFF_SPARSE)) == 1);
    MTL4SpecializedFunctionDescriptor *pre = (MTL4SpecializedFunctionDescriptor *)pre_fn(lib, @"sparse_kern");
    CHECK("pre_fn specializes dm_sparse_off", pre != nil && fd_host_fc(pre) == 1);
    CHECK("fn_off FN_OFF_SPARSE produces distinct descriptor", fn4_of_b(cs->fn, FN_OFF_SPARSE) != fn4_of(cs->fn));

    CHECK("g_sbuf_sparse_seen initially 0", atomic_load(&g_sbuf_sparse_seen) == 0);
    CHECK("sparse_storage_off matches initial env", sparse_storage_off() == (force_fc0 ? 0 : 1));

    size_t page = (size_t)getpagesize();
    uint8_t *dst_mem = NULL, *src_mem = NULL;
    if (posix_memalign((void **)&dst_mem, page, page) || posix_memalign((void **)&src_mem, page, page)) abort();
    memset(dst_mem, 0, page); memset(src_mem, 0, page);
    mtl_pool_add(dst_mem, page); mtl_pool_add(src_mem, page);

    prog_t p = {.serial = 990300};
    NvProg *np = [NvProg new]; np->sh[5] = cs;
    serial_put(p.serial, np);

    // 1. Dispatch with an ordinary (non-sparse) pool: g_sbuf_sparse_seen stays 0, dm_sparse_off is YES unless DM_NVN_SPARSE_STORAGE_FC=0
    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    S.cprog = &p;
    S.ssbo[5][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)src_mem, .size = 256};
    S.ssbo[5][1] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)dst_mem, .size = 256};
    p_dispatch dp = {.x = 1, .y = 1, .z = 1};
    dispatch(&dp);
    finish();
    uint32_t *dst = (uint32_t *)(void *)dst_mem;
    CHECK("ordinary dispatch keeps g_sbuf_sparse_seen == 0", atomic_load(&g_sbuf_sparse_seen) == 0);
    CHECK("ordinary dispatch uses expected dm_sparse_off", dst[1] == (force_fc0 ? 0u : 1u));

    // 2. First sparse-storage dispatch: a virtual pool with a gap and a later mapped run (at 0x80000) triggers sbuf_sparse() inside encode_args(),
    //    flips g_sbuf_sparse_seen to 1, and dispatch_() re-fetches dispatch_pso(cs) so this very first dispatch runs with dm_sparse_off = NO!
    enum { VPOOL = 1u << 20, RUN = 0x30000, LATER = 0x80000 };
    uint8_t *phys = mmap(NULL, VPOOL, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
    CHECK("physical backing mmap", phys != MAP_FAILED);
    ((uint32_t *)(void *)phys)[LATER / 4] = 0xCAFEBABEu;
    pool_t pp, vp;
    pool_builder_t pb = {.mem = phys, .size = VPOOL, .flags = 0x18c};
    pool_builder_t vb = {.size = VPOOL, .flags = 0x2a1};
    CHECK("physical pool init", h_nvnMemoryPoolInitialize((NVNmemoryPool *)&pp, (const NVNmemoryPoolBuilder *)&pb));
    CHECK("virtual pool init", h_nvnMemoryPoolInitialize((NVNmemoryPool *)&vp, (const NVNmemoryPoolBuilder *)&vb));
    NVNbufferAddress vbase = h_nvnMemoryPoolGetBufferAddress((const NVNmemoryPool *)&vp);
    map_req r1 = {.phys = (NVNmemoryPool *)&pp, .poff = 0, .voff = 0, .size = RUN};
    map_req r2 = {.phys = (NVNmemoryPool *)&pp, .poff = LATER, .voff = LATER, .size = RUN};
    CHECK("map initial run", h_nvnMemoryPoolMapVirtual((NVNmemoryPool *)&vp, 1, (const NVNmappingRequest *)&r1));
    CHECK("map later run", h_nvnMemoryPoolMapVirtual((NVNmemoryPool *)&vp, 1, (const NVNmappingRequest *)&r2));

    memset(dst_mem, 0, page);
    mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R);
    S.cprog = &p;
    S.ssbo[5][0] = (p_bind_buf){.addr = vbase, .size = VPOOL};
    S.ssbo[5][1] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)dst_mem, .size = 256};
    dispatch(&dp);
    finish();

    CHECK("sparse dispatch sets g_sbuf_sparse_seen == 1", atomic_load(&g_sbuf_sparse_seen) == 1);
    CHECK("sparse_storage_off becomes 0 after sbuf_sparse", sparse_storage_off() == 0);
    CHECK("very first sparse dispatch switched to dm_sparse_off = NO", dst[1] == 0u);
    CHECK("very first sparse dispatch read mapped page via dmsh_sparse_storage_address", dst[0] == 0xCAFEBABEu);

    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&vp);
    h_nvnMemoryPoolFinalize((NVNmemoryPool *)&pp);
    munmap(phys, VPOOL);
    mtl_pool_del(dst_mem); mtl_pool_del(src_mem); mtl_drain();
    free(dst_mem); free(src_mem);
}

int main(int argc, char **argv) { @autoreleasepool {
    int expect_guard = 0, force_fc0 = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--loop-guard")) expect_guard = 1;
        else if (!strcmp(argv[i], "--sparse-fc0")) force_fc0 = 1;
    }
    mtl_init();
    test_tg_mult32(g_dev);
    test_loop_opt(g_dev, expect_guard);
    test_sparse_opt(g_dev, force_fc0);
    printf("t_m9_compute_opt: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
