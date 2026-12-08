// M10 verification:
// - Apple9 lossless compression prerequisites: omit eager ShaderWrite on non-IMAGE textures (DM_NVN_EAGER_IMG_WRITE=1 override)
// - Defer PixelFormatView on Depth32Float_Stencil8 until X32_Stencil8 view or stencil copy_t2t_draw (DM_NVN_EAGER_DS_PFV=1 override)
// - Default MTLHazardTrackingModeUntracked / MTLResourceHazardTrackingModeUntracked on Metal 4 (!g_classic, DM_NVN_UNTRACKED=0 override, classic fallback Tracked)
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#define dm_sdk_ounce hle_default_sdk_ounce
int hle_default_sdk_ounce(void);
#include "../nvn/hle_nvn.c"
#undef dm_sdk_ounce
#undef g_ft
#include <sys/mman.h>

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static _Atomic int test_switch2 = 1;
int dm_sdk_ounce(void) { return atomic_load_explicit(&test_switch2, memory_order_relaxed); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)

static tex_t make_tex(pool_t *pool, uint64_t serial, size_t off, uint32_t fmt, uint32_t flags, uint32_t w, uint32_t h) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial, .pool = pool, .off = off, .mem = (uint8_t *)pool->mem + off};
    t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = fmt, .flags = flags, .width = w, .height = h, .depth = 1, .levels = 1, .samples = 1};
    nvn_tex_layout(&t.d, &t.L);
    return t;
}

static void run_default_checks(pool_t *pool) {
    // 1. Render targets without IMAGE flag omit ShaderWrite, keep allowGPUOptimizedContents = YES, and use Untracked
    const uint32_t fmts[] = {NVN_FORMAT_R11G11B10F, NVN_FORMAT_RGBA16F, NVN_FORMAT_RGBA8};
    for (unsigned i = 0; i < sizeof fmts / sizeof *fmts; i++) {
        tex_t rt = make_tex(pool, 910100u + i, (size_t)i << 20, fmts[i], NVN_TEXTURE_FLAGS_COMPRESSIBLE, 256, 256);
        MTLTextureDescriptor *d = tex_desc(&rt, 0);
        CHECK("compressible RT descriptor exists", d != nil);
        CHECK("compressible RT omits ShaderWrite", !(d.usage & MTLTextureUsageShaderWrite));
        CHECK("compressible RT keeps RenderTarget | ShaderRead", (d.usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead)) == (MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead));
        CHECK("compressible RT allows GPU optimized contents", d.allowGPUOptimizedContents == YES);
        CHECK("compressible RT descriptor is Untracked", d.hazardTrackingMode == MTLHazardTrackingModeUntracked);
        mtl_tex_init(&rt);
        id<MTLTexture> mt = tex_mtl(&rt);
        CHECK("instantiated RT omits ShaderWrite", mt && !(mt.usage & MTLTextureUsageShaderWrite));
        CHECK("instantiated RT allows GPU optimized contents", mt && mt.allowGPUOptimizedContents == YES);
        CHECK("instantiated RT is Untracked", mt && mt.hazardTrackingMode == MTLHazardTrackingModeUntracked);
        if (mt.heap) CHECK("instantiated RT heap is Untracked", mt.heap.hazardTrackingMode == MTLHazardTrackingModeUntracked);
        mtl_tex_release(&rt);
    }

    // 2. Non-linear explicit IMAGE flag still omits eager ShaderWrite at creation to preserve compression (M12)
    tex_t img = make_tex(pool, 910200u, 4u << 20, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE, 128, 128);
    MTLTextureDescriptor *imgd = tex_desc(&img, 0);
    CHECK("explicit IMAGE non-linear descriptor omits eager ShaderWrite", !(imgd.usage & MTLTextureUsageShaderWrite));
    CHECK("explicit IMAGE descriptor is Untracked", imgd.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    mtl_tex_init(&img);
    id<MTLTexture> img_mt = tex_mtl(&img);
    CHECK("instantiated explicit IMAGE non-linear RT omits eager ShaderWrite", img_mt && !(img_mt.usage & MTLTextureUsageShaderWrite));
    CHECK("instantiated explicit IMAGE is Untracked", img_mt && img_mt.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    mtl_tex_release(&img);

    // 2b. Pooled RG11B10Float render target with COMPRESSIBLE | IMAGE omits eager ShaderWrite (retains lossless compression)
    tex_t rg11 = make_tex(pool, 910201u, 4u << 20, NVN_FORMAT_R11G11B10F, NVN_TEXTURE_FLAGS_COMPRESSIBLE | NVN_TEXTURE_FLAGS_IMAGE, 960, 540);
    MTLTextureDescriptor *rg11d = tex_desc(&rg11, 0);
    CHECK("RG11B10Float IMAGE RT descriptor omits eager ShaderWrite", rg11d && rg11d.pixelFormat == MTLPixelFormatRG11B10Float && !(rg11d.usage & MTLTextureUsageShaderWrite));
    CHECK("RG11B10Float IMAGE RT allows GPU optimized contents", rg11d && rg11d.allowGPUOptimizedContents == YES);
    mtl_tex_init(&rg11);
    id<MTLTexture> rg11_mt = tex_mtl(&rg11);
    CHECK("instantiated RG11B10Float IMAGE RT omits ShaderWrite and PixelFormatView", rg11_mt && !(rg11_mt.usage & (MTLTextureUsageShaderWrite | MTLTextureUsagePixelFormatView)));
    mtl_tex_release(&rg11);

    // 3. Depth32Float_Stencil8 omits PixelFormatView at creation, stays Untracked, and upgrades lazily
    tex_t ds = make_tex(pool, 910300u, 5u << 20, NVN_FORMAT_DEPTH32F_STENCIL8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
    MTLTextureDescriptor *dsd = tex_desc(&ds, 0);
    CHECK("Depth32Float_Stencil8 descriptor omits PixelFormatView", !(dsd.usage & MTLTextureUsagePixelFormatView));
    CHECK("Depth32Float_Stencil8 descriptor omits ShaderWrite", !(dsd.usage & MTLTextureUsageShaderWrite));
    CHECK("Depth32Float_Stencil8 descriptor allows GPU optimized contents", dsd.allowGPUOptimizedContents == YES);
    CHECK("Depth32Float_Stencil8 descriptor is Untracked", dsd.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    mtl_tex_init(&ds);
    id<MTLTexture> ds_orig = tex_mtl(&ds);
    CHECK("instantiated Depth32Float_Stencil8 omits PixelFormatView", ds_orig && !(ds_orig.usage & MTLTextureUsagePixelFormatView));
    CHECK("instantiated Depth32Float_Stencil8 is Untracked", ds_orig && ds_orig.hazardTrackingMode == MTLHazardTrackingModeUntracked);

    // Stencil-mode view uses a synced PixelFormatView shadow so Depth32Float_Stencil8 keeps compression
    view_t sv_desc = {.set_dsmode = 1, .dsmode = NVN_TEXTURE_DEPTH_STENCIL_MODE_STENCIL};
    mtl_reg_tex(910, &ds, &sv_desc);
    mtl_sub_begin();
    os_unfair_lock_lock(&g_rmu);
    id<MTLTexture> sv = tex_by_id(910);
    os_unfair_lock_unlock(&g_rmu);
    mtl_sub_commit(); mtl_drain();
    CHECK("stencil-mode resolve succeeds without GPU error", !mtl_last_commit_error());
    id<MTLTexture> ds_cur = tex_get(ds.serial);
    CHECK("primary Depth32Float_Stencil8 stays free of PixelFormatView", ds_cur && ds_cur == ds_orig && !(ds_cur.usage & MTLTextureUsagePixelFormatView));
    CHECK("primary Depth32Float_Stencil8 remains Untracked", ds_cur && ds_cur.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    CHECK("stencil-mode view is X32_Stencil8 over synced shadow of primary target", sv && sv.pixelFormat == MTLPixelFormatX32_Stencil8 && ds_shad_src(sv.parentTexture) == ds_cur);
    CHECK("stencil shadow has PixelFormatView and is Untracked", sv.parentTexture && (sv.parentTexture.usage & MTLTextureUsagePixelFormatView) && sv.parentTexture.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    mtl_tex_release(&ds);

    // 4. Lazy PFV upgrade via copy_t2t() -> copy_t2t_draw() on Depth32Float_Stencil8 scaling copy
    tex_t csrc = make_tex(pool, 910400u, 6u << 20, NVN_FORMAT_DEPTH32F_STENCIL8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 32, 32);
    tex_t cdst = make_tex(pool, 910401u, 7u << 20, NVN_FORMAT_DEPTH32F_STENCIL8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
    mtl_tex_init(&csrc); mtl_tex_init(&cdst);
    id<MTLTexture> csrc_mt = tex_mtl(&csrc);
    id<MTLTexture> cdst_mt = tex_mtl(&cdst);
    CHECK("copy source initially omits PixelFormatView", csrc_mt && !(csrc_mt.usage & MTLTextureUsagePixelFormatView));
    CHECK("copy dest initially omits PixelFormatView", cdst_mt && !(cdst_mt.usage & MTLTextureUsagePixelFormatView));

    state_reset(); memset(&R, 0, sizeof R);
    mtl_sub_begin();
    R.has_rt = 1; R.rt.depth = &csrc;
    struct { op_hdr h; p_clear_ds clear; op_hdr end; } ops = {0};
    ops.h = (op_hdr){OP_CLEAR_DS, sizeof(op_hdr) + sizeof(p_clear_ds)};
    ops.clear = (p_clear_ds){.depth = 0.5f, .depth_mask = 1, .stencil = 0x5a, .stencil_mask = 0xff};
    ops.end = (op_hdr){OP_END, sizeof(op_hdr)};
    mtl_exec((const uint8_t *)&ops);

    struct { op_hdr h; p_copy_t2t copy; op_hdr end; } cops = {0};
    cops.h = (op_hdr){OP_COPY_T2T, sizeof(op_hdr) + sizeof(p_copy_t2t)};
    cops.copy = (p_copy_t2t){.src = &csrc, .dst = &cdst, .sr = {0, 0, 0, 32, 32, 1}, .dr = {0, 0, 0, 64, 64, 1}, .flags = NVN_COPY_FLAGS_ENGINE_2D_BIT};
    cops.end = (op_hdr){OP_END, sizeof(op_hdr)};
    mtl_exec((const uint8_t *)&cops);
    mtl_sub_commit(); mtl_drain();
    CHECK("copy_t2t scaling depth-stencil completes without GPU/validation error", !mtl_last_commit_error());
    id<MTLTexture> csrc_after = tex_get(csrc.serial);
    CHECK("copy_t2t keeps Depth32Float_Stencil8 source free of PFV via shadow", csrc_after && !(csrc_after.usage & MTLTextureUsagePixelFormatView));
    CHECK("copy_t2t dst still omits PFV (only rendered into)", cdst_mt && !(cdst_mt.usage & MTLTextureUsagePixelFormatView));
    mtl_tex_release(&csrc); mtl_tex_release(&cdst);

    // 5. Metal 4 buffer and arena Untracked verification + render->blit round-trip
    mtl_sub_begin();
    id<MTLBuffer> arena_buf = nil;
    (void)arena_alloc(4096, &arena_buf);
    CHECK("arena buffer uses Untracked hazard tracking", arena_buf && arena_buf.hazardTrackingMode == MTLHazardTrackingModeUntracked);
    CHECK("m4_res_hazard returns Untracked bit", m4_res_hazard() == MTLResourceHazardTrackingModeUntracked);
    CHECK("m4_tex_hazard returns Untracked mode", m4_tex_hazard() == MTLHazardTrackingModeUntracked);

    tex_t crt = make_tex(pool, 910500u, 8u << 20, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 16, 16);
    mtl_tex_init(&crt);
    id<MTLTexture> crt_mt = tex_mtl(&crt);
    state_reset(); memset(&R, 0, sizeof R); R.has_rt = 1; R.rt.n = 1; R.rt.color[0] = &crt;
    struct { op_hdr h; p_clear_color c; op_hdr end; } cl = {0};
    cl.h = (op_hdr){OP_CLEAR_COLOR, sizeof(op_hdr) + sizeof(p_clear_color)};
    cl.c = (p_clear_color){.index = 0, .mask = 0xf, .rgba = {1.0f, 0.0f, 0.0f, 1.0f}};
    cl.end = (op_hdr){OP_END, sizeof(op_hdr)};
    mtl_exec((const uint8_t *)&cl);
    CHECK("render pass opens cleanly", rp_begin() != nil);
    id<MTLBuffer> rb = [g_dev newBufferWithLength:16 * 16 * 4 options:MTLResourceStorageModeShared | m4_res_hazard()];
    res_add(rb);
    enc_b_copy_texture_buffer(blit(), crt_mt, 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(16, 16, 1), rb, 0, 16 * 4, 16 * 16 * 4);
    mtl_sub_commit(); mtl_drain();
    CHECK("render clear + blit on Untracked RT completes cleanly", !mtl_last_commit_error());
    uint32_t *px = (uint32_t *)rb.contents;
    CHECK("cleared pixel round-trips accurately", px && px[0] == 0xff0000ffu && px[255] == 0xff0000ffu);
    res_remove(rb);
    mtl_tex_release(&crt);
}

int main(int argc, char **argv) { @autoreleasepool {
    int mode_eager_write = 0, mode_eager_pfv = 0, mode_tracked = 0, mode_classic = 0;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--eager-write")) mode_eager_write = 1;
        else if (!strcmp(argv[i], "--eager-ds-pfv")) mode_eager_pfv = 1;
        else if (!strcmp(argv[i], "--tracked")) mode_tracked = 1;
        else if (!strcmp(argv[i], "--classic")) mode_classic = 1;
    }
    if (mode_classic) mtl_device_classic(); else mtl_init();

    size_t pool_sz = 16u << 20;
    void *mem = mmap(NULL, pool_sz, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    CHECK("anonymous pool mmap succeeds", mem != MAP_FAILED);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .flags = NVN_MEMORY_POOL_FLAGS_CPU_NO_ACCESS | NVN_MEMORY_POOL_FLAGS_GPU_CACHED | NVN_MEMORY_POOL_FLAGS_COMPRESSIBLE, .mem = mem, .size = pool_sz};
    mtl_pool_add(pool.mem, pool.size);

    if (mode_eager_write) {
        tex_t t = make_tex(&pool, 911001u, 0, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
        MTLTextureDescriptor *d = tex_desc(&t, 0);
        CHECK("DM_NVN_EAGER_IMG_WRITE=1 restores eager ShaderWrite", (d.usage & MTLTextureUsageShaderWrite) != 0);
    } else if (mode_eager_pfv) {
        tex_t t = make_tex(&pool, 911002u, 0, NVN_FORMAT_DEPTH32F_STENCIL8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
        MTLTextureDescriptor *d = tex_desc(&t, 0);
        CHECK("DM_NVN_EAGER_DS_PFV=1 restores eager Depth32Float_Stencil8 PFV", (d.usage & MTLTextureUsagePixelFormatView) != 0);
    } else if (mode_tracked) {
        CHECK("DM_NVN_UNTRACKED=0 disables Untracked buffer bit", m4_res_hazard() == 0);
        CHECK("DM_NVN_UNTRACKED=0 selects Default texture hazard mode", m4_tex_hazard() == MTLHazardTrackingModeDefault);
        tex_t t = make_tex(&pool, 911003u, 0, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
        MTLTextureDescriptor *d = tex_desc(&t, 0);
        CHECK("DM_NVN_UNTRACKED=0 texture descriptor uses Default", d.hazardTrackingMode == MTLHazardTrackingModeDefault);
    } else if (mode_classic) {
        CHECK("classic fallback sets g_classic", g_classic == 1);
        CHECK("classic fallback keeps m4_res_hazard == 0", m4_res_hazard() == 0);
        CHECK("classic fallback keeps m4_tex_hazard == Default", m4_tex_hazard() == MTLHazardTrackingModeDefault);
        tex_t t = make_tex(&pool, 911004u, 0, NVN_FORMAT_RGBA8, NVN_TEXTURE_FLAGS_COMPRESSIBLE, 64, 64);
        MTLTextureDescriptor *d = tex_desc(&t, 0);
        CHECK("classic fallback texture descriptor uses Default", d.hazardTrackingMode == MTLHazardTrackingModeDefault);
    } else {
        CHECK("default Metal 4 initializes g_q4 with !g_classic", g_q4 != nil && !g_classic);
        run_default_checks(&pool);
    }

    mtl_pool_del(pool.mem);
    munmap(mem, pool_sz);
    printf("t_m10_compression_hazard: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
