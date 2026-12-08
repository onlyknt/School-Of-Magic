// M11 verification:
// - Lazy-clear folding across SAMPU/TEXU bindless reflection (without pool/htab/dyn) and across unrelated OP_DISPATCH
// - 2DArray slice batching in clear_tex_batch() within the 32B/pixel attachment budget
// - Intra-submission dead-store lookahead (sd_scan, DM_NVN_STORE_ELIDE=0 override) preserving submission-end, intervening-draw, and partial-clear stores
// - Range-filtered OP_BARRIER in dispatch_enc_cs() (DM_NVN_DISPATCH_BARRIER_RANGE=0 override) and g_blit_alias clearing in blit_barrier()
#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#include "../nvn/hle_nvn.c"
#undef g_ft

uint64_t g_t0_ns;
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)

typedef struct {
    uint8_t buf[65536];
    size_t pos;
} op_buf;

static void emit_op(op_buf *b, uint32_t op, const void *payload, size_t len) {
    uint32_t aligned = (uint32_t)((sizeof(op_hdr) + len + 7u) & ~7u);
    op_hdr h = {op, aligned};
    memcpy(b->buf + b->pos, &h, sizeof h);
    if (len && payload) memcpy(b->buf + b->pos + sizeof h, payload, len);
    if (aligned > sizeof h + len) memset(b->buf + b->pos + sizeof h + len, 0, aligned - (sizeof h + len));
    b->pos += aligned;
}
static void emit_end(op_buf *b) { emit_op(b, OP_END, NULL, 0); }

static void finish(void) {
    uint64_t f = mtl_sub_commit();
    CHECK("submission completes", mtl_wait(f, 5000000000ull));
    mtl_drain();
    CHECK("no GPU submission error", !mtl_last_commit_error());
}

static tex_t make_priv_tex(uint64_t serial, int target, uint32_t fmt, uint32_t w, uint32_t h, uint32_t depth) {
    tex_t t = {.magic = MAGIC('T', 'E', 'X', 0), .serial = serial};
    t.d = (nvn_texdesc){.target = target, .format = fmt, .width = w, .height = h, .depth = depth, .levels = 1, .samples = 1};
    MTLTextureDescriptor *d = tex_desc(&t, 0);
    d.usage |= MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    id<MTLTexture> mt = [g_dev newTextureWithDescriptor:d];
    CHECK("private texture allocates", mt != nil);
    if (mt) { res_add(mt); serial_put(t.serial, mt); }
    mtl_tex_init(&t);
    return t;
}

static NvShader *make_stage(id<MTLLibrary> lib, NSString *entry, const char *key, int stage, int has_argbuf) {
    NvShader *sh = [NvShader new];
    sh->stage = stage;
    snprintf(sh->key, sizeof sh->key, "%s", key);
    NSError *err = nil;
    sh->fn = fn_load(lib, entry, &err);
    CHECK("shader function loads", sh->fn != nil);
    if (sh->fn && has_argbuf) sh->ae = [sh->fn newArgumentEncoderWithBufferIndex:0];
    return sh;
}

static void reg_gfx_prog(prog_t *p, uint64_t serial, NvShader *vs, NvShader *fs) {
    *p = (prog_t){.magic = MAGIC('P', 'R', 'O', 'G'), .serial = serial, .nstage = 2};
    NvProg *pr = [NvProg new];
    pr->stages = (1u << 0) | (1u << 1);
    pr->sh[0] = vs;
    pr->sh[1] = fs;
    serial_put(serial, pr);
}

static void reg_cs_prog(prog_t *p, uint64_t serial, NvShader *cs) {
    *p = (prog_t){.magic = MAGIC('P', 'R', 'O', 'G'), .serial = serial, .nstage = 1};
    NvProg *pr = [NvProg new];
    pr->stages = 1u << 5;
    pr->sh[5] = cs;
    serial_put(serial, pr);
}

static void read_rgba8(id<MTLTexture> mt, int slice, uint8_t *out) {
    id<MTLCommandQueue> q = [g_dev newCommandQueue];
    NSUInteger w = mt.width, h = mt.height;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:w * h * 4 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:mt sourceSlice:(NSUInteger)slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:0
        destinationBytesPerRow:w * 4 destinationBytesPerImage:w * h * 4];
    [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
    CHECK("readback completes", cb.status == MTLCommandBufferStatusCompleted);
    memcpy(out, buf.contents, w * h * 4);
}

static void read_rgba16f(id<MTLTexture> mt, int slice, uint16_t *out) {
    id<MTLCommandQueue> q = [g_dev newCommandQueue];
    NSUInteger w = mt.width, h = mt.height;
    id<MTLBuffer> buf = [g_dev newBufferWithLength:w * h * 8 options:MTLResourceStorageModeShared];
    id<MTLCommandBuffer> cb = [q commandBuffer];
    id<MTLBlitCommandEncoder> bl = [cb blitCommandEncoder];
    [bl copyFromTexture:mt sourceSlice:(NSUInteger)slice sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0)
             sourceSize:MTLSizeMake(w, h, 1) toBuffer:buf destinationOffset:0
        destinationBytesPerRow:w * 8 destinationBytesPerImage:w * h * 8];
    [bl endEncoding]; [cb commit]; [cb waitUntilCompleted];
    CHECK("readback16f completes", cb.status == MTLCommandBufferStatusCompleted);
    memcpy(out, buf.contents, w * h * 8);
}

static void emit_default_gfx_state(op_buf *b, const prog_t *p, uint32_t w, uint32_t h) {
    p_bind_program bp = {.prog = p, .stages = 0x3};
    emit_op(b, OP_BIND_PROGRAM, &bp, sizeof bp);
    p_viewports vp = {.first = 0, .n = 1, .v = {{0.f, 0.f, (float)w, (float)h}}};
    emit_op(b, OP_VIEWPORTS, &vp, sizeof vp);
    p_depth_range dr = {.n = 0.f, .f = 1.f};
    emit_op(b, OP_DEPTH_RANGE, &dr, sizeof dr);
    p_scissor sc = {.x = 0, .y = 0, .w = (int32_t)w, .h = (int32_t)h};
    emit_op(b, OP_SCISSOR, &sc, sizeof sc);
    // Depth disabled, fill solid, cull none
    p_bind_state st_ds = {.kind = 1}; // depth_stencil (all zeros: depth test off, write off)
    emit_op(b, OP_BIND_STATE, &st_ds, sizeof st_ds);
}

int main(int argc, char **argv) { @autoreleasepool {
    int no_elide = 0, no_range = 0;
    const char *cap_path = NULL;
    for (int i = 1; i < argc; i++) {
        if (!strcmp(argv[i], "--no-elide")) no_elide = 1;
        if (!strcmp(argv[i], "--no-range")) no_range = 1;
        if (!strcmp(argv[i], "--capture") && i + 1 < argc) cap_path = argv[++i];
    }

    mtl_init();
    if (cap_path) {
        MTLCaptureManager *cm = [MTLCaptureManager sharedCaptureManager];
        MTLCaptureDescriptor *cd = [MTLCaptureDescriptor new];
        cd.captureObject = g_dev;
        cd.destination = MTLCaptureDestinationGPUTraceDocument;
        cd.outputURL = [NSURL fileURLWithPath:@(cap_path)];
        NSError *ce = nil;
        CHECK("MTLCaptureManager starts trace", [cm startCaptureWithDescriptor:cd error:&ce]);
    }

    // Shared memory pool for compute/UBO buffers
    size_t page = (size_t)getpagesize();
    size_t pool_sz = 64 * page;
    uint8_t *pmem = NULL;
    if (posix_memalign((void **)&pmem, page, pool_sz)) abort();
    memset(pmem, 0, pool_sz);
    mtl_pool_add(pmem, pool_sz);

    NSString *src = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct VOut { float4 pos [[position]]; };\n"
        "vertex VOut vs_tri(uint vid [[vertex_id]]) {\n"
        "    VOut o;\n"
        "    o.pos = float4(vid == 1 ? 3.f : -1.f, vid == 2 ? 3.f : -1.f, 0.5f, 1.f);\n"
        "    return o;\n"
        "}\n"
        "fragment float4 fs_blue() { return float4(0.f, 0.f, 1.f, 1.f); }\n"
        "struct FSArgs { sampler s [[id(0)]]; };\n"
        "fragment float4 fs_green(constant FSArgs &a [[buffer(0)]]) { return float4(0.f, 1.f, 0.f, 1.f); }\n"
        "struct CsCopyArgs { device uint *src [[id(0)]]; device uint *dst [[id(1)]]; };\n"
        "kernel void cs_copy_u32(constant CsCopyArgs &a [[buffer(0)]], uint gid [[thread_position_in_grid]]) {\n"
        "    if (gid == 0) a.dst[0] = a.src[0] + 10u;\n"
        "}\n"
        "struct CsImgArgs { array<texture2d<float, access::write>, 2> img [[id(0)]]; };\n"
        "kernel void cs_write_img(constant CsImgArgs &a [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {\n"
        "    if (gid.x < 4 && gid.y < 4) a.img[1].write(float4(0.f, 1.f, 1.f, 1.f), gid);\n"
        "}\n";
    NSError *err = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:src options:nil error:&err];
    CHECK("M11 test shader library compiles", lib != nil);
    if (!lib) { fprintf(stderr, "shader err: %s\n", err.localizedDescription.UTF8String); return 1; }
    objc_setAssociatedObject(lib, &g_lib_tag, @"m11test", OBJC_ASSOCIATION_COPY_NONATOMIC);

    NvShader *vs = make_stage(lib, @"vs_tri", "m11_vs", 0, 0);
    NvShader *fs_blue = make_stage(lib, @"fs_blue", "m11_fs_b", 1, 0);
    NvShader *fs_sampu = make_stage(lib, @"fs_green", "m11_fs_s", 1, 1);
    // Simulate nvn_refl.m setting rf.bindless = 1 on SAMPU/TEXU without pool/htab/dyn
    fs_sampu->rf.bindless = 1;
    fs_sampu->rf.nb = 1;
    fs_sampu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SAMPU, .reg = 0, .off = 0, .aid = 0};

    NvShader *cs_copy = make_stage(lib, @"cs_copy_u32", "m11_cs_copy", 5, 1);
    cs_copy->rf.tg[0] = 1; cs_copy->rf.tg[1] = 1; cs_copy->rf.tg[2] = 1;
    cs_copy->rf.nb = 2;
    cs_copy->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 0, .reg = 0, .aid = 0};
    cs_copy->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 1, .aid = 1};

    NvShader *cs_imgu = make_stage(lib, @"cs_write_img", "m11_cs_imgu", 5, 1);
    cs_imgu->rf.tg[0] = 4; cs_imgu->rf.tg[1] = 4; cs_imgu->rf.tg[2] = 1;
    cs_imgu->rf.nb = 1;
    // Use n=2 array slot at index 1 in UBO[0] (offset 8 bytes) to cover NVN_RB_IMGU array loop too
    cs_imgu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_IMGU, .rw = 1, .reg = 0, .off = 0, .n = 2, .dtt = MTLTextureType2D, .aid = 0};

    prog_t pr_blue, pr_sampu, pr_cs_copy, pr_cs_imgu;
    reg_gfx_prog(&pr_blue, 98101, vs, fs_blue);
    reg_gfx_prog(&pr_sampu, 98102, vs, fs_sampu);
    reg_cs_prog(&pr_cs_copy, 98103, cs_copy);
    reg_cs_prog(&pr_cs_imgu, 98104, cs_imgu);

    // 1. Lazy-clear folding across SAMPU-bindless shader (after cache-inv barrier) and across unrelated dispatch
    {
        tex_t texA = make_priv_tex(98201, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 8, 8, 1);
        tex_t texB = make_priv_tex(98202, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 8, 8, 1);
        tex_t texD = make_priv_tex(98203, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 8, 8, 1);
        mtl_reg_tex(701, &texD, NULL);
        // Put UBO handle for IMGU in pmem[0..16): slot 0 unused, slot 1 = (701) -> NVN texture handle 701 | (0<<20)
        uint64_t *ubo0 = (uint64_t *)pmem;
        ubo0[0] = 0;
        ubo0[1] = 701ull;

        state_reset(); memset(&R, 0, sizeof R);
        uint64_t tk0 = 0, ld0 = 0;
        mtl_lc_stats(&tk0, &ld0);
        mtl_sub_begin();
        op_buf *b = calloc(1, sizeof *b);
        // Clear texA to red lazily
        p_set_rt rtA = {.n = 1, .color = {&texA}};
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        p_clear_color ccA = {.index = 0, .mask = 0xf, .rgba = {1.f, 0.f, 0.f, 1.f}};
        emit_op(b, OP_CLEAR_COLOR, &ccA, sizeof ccA);
        // Advance g_fb_bar via cache-invalidating barrier
        int32_t bar_tex = NVN_BARRIER_INVALIDATE_TEXTURE_BIT;
        emit_op(b, OP_BARRIER, &bar_tex, sizeof bar_tex);
        // Switch to texB and draw with SAMPU-tagged shader (should NOT land texA's lazy clear!)
        p_set_rt rtB = {.n = 1, .color = {&texB}};
        emit_op(b, OP_SET_RT, &rtB, sizeof rtB);
        p_bind_buf ubind = {.stage = 1, .index = 0, .addr = (uint64_t)(uintptr_t)pmem, .size = 64};
        emit_op(b, OP_BIND_UBO, &ubind, sizeof ubind);
        emit_default_gfx_state(b, &pr_sampu, 8, 8);
        p_draw dw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .first = 0, .count = 3, .instances = 1};
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        // Unrelated SSBO compute dispatch (should keep texA's lazy clear if we re-clear texA? Wait: put texA clear before dispatch!)
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        // Draw blue only in top-left 4x4 scissor of texA, so bottom-right must retain folded red clear
        emit_default_gfx_state(b, &pr_blue, 8, 8);
        p_scissor sc4 = {.x = 0, .y = 0, .w = 4, .h = 4};
        emit_op(b, OP_SCISSOR, &sc4, sizeof sc4);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);

        uint64_t tk1 = 0, ld1 = 0;
        mtl_lc_stats(&tk1, &ld1);
        CHECK("SAMPU shader after barrier did not land texA lazy clear", ld1 == ld0);
        CHECK("texA draw folded waiting clear", tk1 == tk0 + 1);
        uint8_t px[8 * 8 * 4] = {0};
        read_rgba8(tex_get(texA.serial), 0, px);
        // (0,0) blue from draw, (7,7) red from folded clear
        CHECK("texA drawn quadrant is blue", px[0] == 0 && px[1] == 0 && px[2] == 255 && px[3] == 255);
        int br = (7 * 8 + 7) * 4;
        CHECK("texA untouched quadrant keeps folded red clear", px[br] == 255 && px[br + 1] == 0 && px[br + 2] == 0 && px[br + 3] == 255);

        // 1B: Clear pending across unrelated compute dispatch folds; clear touched by IMGU compute lands before dispatch
        state_reset(); memset(&R, 0, sizeof R);
        mtl_lc_stats(&tk0, &ld0);
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        emit_op(b, OP_CLEAR_COLOR, &ccA, sizeof ccA);
        p_bind_program cp = {.prog = &pr_cs_copy, .stages = 1u << 5};
        emit_op(b, OP_BIND_PROGRAM, &cp, sizeof cp);
        p_bind_buf cs0 = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)(pmem + 2 * page), .size = 64};
        p_bind_buf cs1 = {.stage = 5, .index = 1, .addr = (uint64_t)(uintptr_t)(pmem + 3 * page), .size = 64};
        emit_op(b, OP_BIND_SSBO, &cs0, sizeof cs0);
        emit_op(b, OP_BIND_SSBO, &cs1, sizeof cs1);
        p_dispatch dp = {.x = 1, .y = 1, .z = 1};
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        emit_default_gfx_state(b, &pr_blue, 8, 8);
        emit_op(b, OP_SCISSOR, &sc4, sizeof sc4);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        mtl_lc_stats(&tk1, &ld1);
        CHECK("unrelated OP_DISPATCH did not force 0-draw clear pass", ld1 == ld0);
        CHECK("clear waiting across unrelated OP_DISPATCH folded into next pass", tk1 == tk0 + 1);

        // Clear pending on texD followed by IMGU (array element 1) touching texD MUST land before dispatch
        state_reset(); memset(&R, 0, sizeof R);
        mtl_lc_stats(&tk0, &ld0);
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        p_set_rt rtD = {.n = 1, .color = {&texD}};
        emit_op(b, OP_SET_RT, &rtD, sizeof rtD);
        emit_op(b, OP_CLEAR_COLOR, &ccA, sizeof ccA);
        p_bind_program cp_img = {.prog = &pr_cs_imgu, .stages = 1u << 5};
        emit_op(b, OP_BIND_PROGRAM, &cp_img, sizeof cp_img);
        p_bind_buf cs_ubo = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)pmem, .size = 64};
        emit_op(b, OP_BIND_UBO, &cs_ubo, sizeof cs_ubo);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        mtl_lc_stats(&tk1, &ld1);
        CHECK("IMGU(b->n=2) compute touching texD lands its waiting clear", ld1 == ld0 + 1);

        // Clean up texA, texB, texD
        mtl_tex_release(&texA); mtl_tex_release(&texB); mtl_tex_release(&texD);
    }

    // 2. 2DArray slice batching in clear_tex_batch()
    {
        // 2A: 5 RGBA16F slices (8B/px -> batches 4 slices = 32B in pass 1, 1 slice in pass 2 => 2 passes instead of 5)
        tex_t arr16f = make_priv_tex(98210, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA16F, 16, 16, 5);
        state_reset(); memset(&R, 0, sizeof R);
        uint64_t e0 = g_cm_enc;
        mtl_sub_begin();
        op_buf *b = calloc(1, sizeof *b);
        for (int s = 0; s < 5; s++) {
            p_clear_tex ct = {.tex = &arr16f, .has_view = 1, .mask = 0xf, .r = {0, 0, 0, 16, 16, 1}};
            ct.view = (view_t){.set_layers = 1, .min_layer = (uint16_t)s, .nlayers = 1};
            ct.c.f[0] = (float)(s + 1) * 0.25f; ct.c.f[1] = 0.5f; ct.c.f[2] = 0.f; ct.c.f[3] = 1.f;
            emit_op(b, OP_CLEAR_TEX, &ct, sizeof ct);
        }
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        CHECK("5 RGBA16F 2DArray clears batch into 2 render passes (4 + 1)", g_cm_enc - e0 == 2);
        for (int s = 0; s < 5; s++) {
            uint16_t px[16 * 16 * 4] = {0};
            read_rgba16f(tex_get(arr16f.serial), s, px);
            __fp16 exp_r = (__fp16)((float)(s + 1) * 0.25f), got_r;
            memcpy(&got_r, &px[0], 2);
            CHECK("2DArray RGBA16F batched clear writes exact slice value", got_r == exp_r);
        }

        // 2B: 4 RGBA8 slices (4B/px -> 16B <= 32B -> 1 render pass)
        tex_t arr8 = make_priv_tex(98211, NVN_TEXTURE_TARGET_2D_ARRAY, NVN_FORMAT_RGBA8, 16, 16, 4);
        state_reset(); memset(&R, 0, sizeof R);
        e0 = g_cm_enc;
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        for (int s = 0; s < 4; s++) {
            p_clear_tex ct = {.tex = &arr8, .has_view = 1, .mask = 0xf, .r = {0, 0, 0, 16, 16, 1}};
            ct.view = (view_t){.set_layers = 1, .min_layer = (uint16_t)s, .nlayers = 1};
            ct.c.f[0] = (float)(40 * (s + 1)) / 255.f; ct.c.f[1] = 0.f; ct.c.f[2] = 1.f; ct.c.f[3] = 1.f;
            emit_op(b, OP_CLEAR_TEX, &ct, sizeof ct);
        }
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        CHECK("4 RGBA8 2DArray clears batch into 1 render pass", g_cm_enc - e0 == 1);
        for (int s = 0; s < 4; s++) {
            uint8_t px[16 * 16 * 4] = {0};
            read_rgba8(tex_get(arr8.serial), s, px);
            CHECK("2DArray RGBA8 batched clear writes exact slice value", px[0] == 40 * (s + 1) && px[2] == 255);
        }
        mtl_tex_release(&arr16f); mtl_tex_release(&arr8);
    }

    // 3. Intra-submission dead-store lookahead (sd_scan)
    {
        tex_t colA = make_priv_tex(98220, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 8, 8, 1);
        tex_t colB = make_priv_tex(98221, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_RGBA8, 8, 8, 1);
        tex_t depA = make_priv_tex(98222, NVN_TEXTURE_TARGET_2D, NVN_FORMAT_DEPTH32F_STENCIL8, 8, 8, 1);

        // 3A: Mid-pass OP_CLEAR_DS splits Pass 1 -> Pass 1's depth & stencil stores are overwritten right after
        state_reset(); memset(&R, 0, sizeof R);
        uint64_t dead0 = g_sd_n_dead;
        mtl_sub_begin();
        op_buf *b = calloc(1, sizeof *b);
        p_set_rt rt_cd = {.n = 1, .color = {&colA}, .depth = &depA};
        emit_op(b, OP_SET_RT, &rt_cd, sizeof rt_cd);
        p_clear_color cc_red = {.index = 0, .mask = 0xf, .rgba = {1.f, 0.f, 0.f, 1.f}};
        emit_op(b, OP_CLEAR_COLOR, &cc_red, sizeof cc_red);
        p_clear_ds ds0 = {.depth = 1.f, .depth_mask = 1, .stencil = 0, .stencil_mask = 0xff};
        emit_op(b, OP_CLEAR_DS, &ds0, sizeof ds0);
        emit_default_gfx_state(b, &pr_sampu, 8, 8);
        p_draw dw = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .first = 0, .count = 3, .instances = 1};
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        p_clear_ds ds1 = {.depth = 0.25f, .depth_mask = 1, .stencil = 3, .stencil_mask = 0xff};
        emit_op(b, OP_CLEAR_DS, &ds1, sizeof ds1);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        uint64_t dead_mid = g_sd_n_dead - dead0;
        if (no_elide) CHECK("DM_NVN_STORE_ELIDE=0 keeps depth/stencil stores", dead_mid == 0);
        else CHECK("sd_scan elides dead depth+stencil stores before mid-pass OP_CLEAR_DS", dead_mid == 2);

        // 3B: OP_SET_RT(colA) -> DRAW(green) -> OP_SET_RT(colA, colB) -> CLEAR_COLOR(0, blue) -> DRAW
        state_reset(); memset(&R, 0, sizeof R);
        dead0 = g_sd_n_dead;
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        p_set_rt rtA = {.n = 1, .color = {&colA}};
        p_set_rt rtAB = {.n = 2, .color = {&colA, &colB}};
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        emit_default_gfx_state(b, &pr_sampu, 8, 8);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        emit_op(b, OP_SET_RT, &rtAB, sizeof rtAB);
        p_clear_color cc_blue = {.index = 0, .mask = 0xf, .rgba = {0.f, 0.f, 1.f, 1.f}};
        p_clear_color cc_red1 = {.index = 1, .mask = 0xf, .rgba = {1.f, 0.f, 0.f, 1.f}};
        emit_op(b, OP_CLEAR_COLOR, &cc_blue, sizeof cc_blue);
        emit_op(b, OP_CLEAR_COLOR, &cc_red1, sizeof cc_red1);
        p_scissor sc4 = {.x = 0, .y = 0, .w = 4, .h = 4};
        emit_default_gfx_state(b, &pr_sampu, 8, 8);
        emit_op(b, OP_SCISSOR, &sc4, sizeof sc4);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        if (no_elide) CHECK("DM_NVN_STORE_ELIDE=0 keeps colA store before re-clear", g_sd_n_dead == dead0);
        else CHECK("sd_scan elides colA store when next pass clears colA before any draw", g_sd_n_dead == dead0 + 1);
        uint8_t px[8 * 8 * 4] = {0};
        read_rgba8(tex_get(colA.serial), 0, px);
        int br = (7 * 8 + 7) * 4;
        CHECK("colA keeps blue clear in untouched pixels after elision", px[br] == 0 && px[br + 1] == 0 && px[br + 2] == 255);

        // 3C: Negative cases - NEVER elide across intervening draw or partial OP_CLEAR_TEX
        state_reset(); memset(&R, 0, sizeof R);
        dead0 = g_sd_n_dead;
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        emit_op(b, OP_SET_RT, &rtA, sizeof rtA);
        emit_op(b, OP_CLEAR_COLOR, &cc_red, sizeof cc_red);
        emit_default_gfx_state(b, &pr_sampu, 8, 8);
        emit_op(b, OP_DRAW, &dw, offsetof(p_draw, ind));
        // Partial OP_CLEAR_TEX (4x4 of 8x8) must NOT elide Pass 1's store
        p_clear_tex pt = {.tex = &colA, .mask = 0xf, .r = {0, 0, 0, 4, 4, 1}};
        pt.c.f[2] = 1.f; pt.c.f[3] = 1.f;
        emit_op(b, OP_CLEAR_TEX, &pt, sizeof pt);
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        CHECK("partial OP_CLEAR_TEX never elides Pass 1 store", g_sd_n_dead == dead0);
        read_rgba8(tex_get(colA.serial), 0, px);
        CHECK("partial OP_CLEAR_TEX preserves Pass 1 green pixels outside clear rect", px[br] == 0 && px[br + 1] == 255 && px[br + 2] == 0);

        mtl_tex_release(&colA); mtl_tex_release(&colB); mtl_tex_release(&depA);
    }

    // 4. dispatch_enc_cs range filtering + g_blit_alias clearing
    {
        uint32_t *u0 = (uint32_t *)(pmem + 8 * page);
        uint32_t *u1 = (uint32_t *)(pmem + 9 * page);
        uint32_t *u2 = (uint32_t *)(pmem + 10 * page);
        uint32_t *u3 = (uint32_t *)(pmem + 11 * page);
        uint32_t *u4 = (uint32_t *)(pmem + 12 * page);
        uint32_t *u5 = (uint32_t *)(pmem + 13 * page);
        u0[0] = 7; u1[0] = 0; u2[0] = 100; u3[0] = 200; u4[0] = 50; u5[0] = 0;

        // 4A: 3 completely disjoint dispatches behind 2 OP_BARRIERs -> 0 barriers by default, 2 with DM_NVN_DISPATCH_BARRIER_RANGE=0
        state_reset(); memset(&R, 0, sizeof R);
        uint64_t bar0 = mtl_blit_barriers();
        mtl_sub_begin();
        op_buf *b = calloc(1, sizeof *b);
        p_bind_program cp = {.prog = &pr_cs_copy, .stages = 1u << 5};
        emit_op(b, OP_BIND_PROGRAM, &cp, sizeof cp);
        p_bind_buf s0 = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)u0, .size = 64};
        p_bind_buf s1 = {.stage = 5, .index = 1, .addr = (uint64_t)(uintptr_t)u1, .size = 64};
        emit_op(b, OP_BIND_SSBO, &s0, sizeof s0);
        emit_op(b, OP_BIND_SSBO, &s1, sizeof s1);
        p_dispatch dp = {.x = 1, .y = 1, .z = 1};
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        int32_t bar_cs = NVN_BARRIER_ORDER_FRAGMENTS_BIT | NVN_BARRIER_INVALIDATE_TEXTURE_BIT;
        emit_op(b, OP_BARRIER, &bar_cs, sizeof bar_cs);
        p_bind_buf s2 = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)u2, .size = 64};
        p_bind_buf s3 = {.stage = 5, .index = 1, .addr = (uint64_t)(uintptr_t)u3, .size = 64};
        emit_op(b, OP_BIND_SSBO, &s2, sizeof s2);
        emit_op(b, OP_BIND_SSBO, &s3, sizeof s3);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_op(b, OP_BARRIER, &bar_cs, sizeof bar_cs);
        p_bind_buf s4d = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)u4, .size = 64};
        p_bind_buf s5d = {.stage = 5, .index = 1, .addr = (uint64_t)(uintptr_t)u5, .size = 64};
        emit_op(b, OP_BIND_SSBO, &s4d, sizeof s4d);
        emit_op(b, OP_BIND_SSBO, &s5d, sizeof s5d);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);

        uint64_t bar_delta = mtl_blit_barriers() - bar0;
        if (no_range) CHECK("DM_NVN_DISPATCH_BARRIER_RANGE=0 emits barriers for all OP_BARRIERs", bar_delta == 2);
        else CHECK("range filtering elides barriers across disjoint OP_BARRIER dispatches", bar_delta == 0);
        CHECK("disjoint dispatches produce exact outputs", u1[0] == 17 && u3[0] == 110 && u5[0] == 60);

        // 4B: Deferred hazard across a disjoint middle dispatch: D1(u0->u1) -> BARRIER -> D2(u2->u3) -> D3(u1->u4)
        u0[0] = 7; u1[0] = 0; u2[0] = 100; u3[0] = 200; u4[0] = 0;
        state_reset(); memset(&R, 0, sizeof R);
        bar0 = mtl_blit_barriers();
        mtl_sub_begin();
        b = calloc(1, sizeof *b);
        emit_op(b, OP_BIND_PROGRAM, &cp, sizeof cp);
        emit_op(b, OP_BIND_SSBO, &s0, sizeof s0);
        emit_op(b, OP_BIND_SSBO, &s1, sizeof s1);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_op(b, OP_BARRIER, &bar_cs, sizeof bar_cs);
        emit_op(b, OP_BIND_SSBO, &s2, sizeof s2);
        emit_op(b, OP_BIND_SSBO, &s3, sizeof s3);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        p_bind_buf s4 = {.stage = 5, .index = 0, .addr = (uint64_t)(uintptr_t)u1, .size = 64};
        p_bind_buf s5 = {.stage = 5, .index = 1, .addr = (uint64_t)(uintptr_t)u4, .size = 64};
        emit_op(b, OP_BIND_SSBO, &s4, sizeof s4);
        emit_op(b, OP_BIND_SSBO, &s5, sizeof s5);
        emit_op(b, OP_DISPATCH, &dp, sizeof dp);
        emit_end(b);
        mtl_exec(b->buf);
        finish();
        free(b);
        CHECK("deferred hazard keeps 1 barrier between D1 and D3", mtl_blit_barriers() - bar0 == 1);
        CHECK("dependent chain u0 -> u1 -> u4 produces 7 + 10 + 10 = 27", u1[0] == 17 && u3[0] == 110 && u4[0] == 27);

        // g_blit_alias clearing on blit_barrier()
        state_reset(); memset(&R, 0, sizeof R);
        mtl_sub_begin();
        (void)blit_buf((uint64_t)(uintptr_t)(pmem + 14 * page), (uint64_t)(uintptr_t)(pmem + 14 * page + 64),
                       (uint64_t)(uintptr_t)(pmem + 15 * page), (uint64_t)(uintptr_t)(pmem + 15 * page + 64));
        CHECK("blit_buf sets g_blit_alias = 1", g_blit_alias == 1);
        blit_barrier();
        CHECK("blit_barrier clears g_blit_alias = 0", g_blit_alias == 0);
        finish();
    }

    if (cap_path) [[MTLCaptureManager sharedCaptureManager] stopCapture];
    printf("t_m11_tbdr_hygiene: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
