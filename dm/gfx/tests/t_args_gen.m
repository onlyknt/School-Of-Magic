// Argument blocks are valid by binding generation (g_args_gen / g_args_ugen, encode_args_), not by a stage flag the latest encode clears: after a binding change and another shader's
// encode on the same stage, the first shader writes its block again (PR #2249's sequence); with no change, shaders that take turns on a stage keep their blocks; a uniform-only change
// patches each block once. bind_stages never hands back the slot of the bound combined program for a new combination, so OP_BIND_PROGRAM sees the change.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static NvShader *shader(id<MTLLibrary> lib, NSString *name) {
    static uint64_t identity = 0x7200000000000000ull;
    NvShader *s = [NvShader new]; s->stage = 2; s->fn = [lib newFunctionWithName:name]; s->rf.nb = 2;
    snprintf(s->key, sizeof s->key, "%016llx_b", (unsigned long long)identity++);
    s->ae = [s->fn newArgumentEncoderWithBufferIndex:0]; s->arg_len = s->ae.encodedLength;
    s->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
    s->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
    return s;
}
static uint64_t enc_n(void) { uint64_t e, r, p; mtl_args_stats(&e, &r, &p); return e; }
static uint64_t reuse_n(void) { uint64_t e, r, p; mtl_args_stats(&e, &r, &p); return r; }
static uint64_t patch_n(void) { uint64_t e, r, p; mtl_args_stats(&e, &r, &p); return p; }
static void bind_ssbo(void *addr) { p_bind_buf b = {.stage = 2, .index = 0, .addr = (uint64_t)addr, .size = 64}; state_op(OP_BIND_SSBO, &b); }
static void kgen_snap(NvShader *s, int st) { s->ab_ggen = g_args_ggen[st]; s->ab_pushgen = g_args_pgen[st]; s->ab_rgen = g_args_rgen_gen; for (int k = 0; k < 4; k++) s->ab_kgen[k] = g_args_kgen[st][k]; }   // Wave 13J (+13L push, +13M rgen)
static uint64_t m13_next_serial = 96500;
static id<MTLTexture> m13_texture(tex_t *t, uint8_t r) {
    *t = (tex_t){.magic = MAGIC('T', 'E', 'X', 0), .serial = m13_next_serial++};
    t->d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 4, .height = 4, .depth = 1, .levels = 1, .samples = 1};
    MTLTextureDescriptor *d = tex_desc(t, 0); d.storageMode = MTLStorageModeShared;
    id<MTLTexture> out = [g_dev newTextureWithDescriptor:d];
    if (!out) return nil;
    res_add(out); mtl_tex_init(t); serial_put(t->serial, out);
    uint8_t px[64]; for (int i = 0; i < 16; i++) { px[4 * i] = r; px[4 * i + 1] = 0; px[4 * i + 2] = 0; px[4 * i + 3] = 255; }
    [out replaceRegion:MTLRegionMake2D(0, 0, 4, 4) mipmapLevel:0 withBytes:px bytesPerRow:16];
    return out;
}
static void bind_tex_slot0(int tid) { p_bind_handles h = {.stage = 2, .first = 0, .n = 1}; h.h[0] = (uint64_t)tid; state_op(OP_BIND_TEX, &h); }   // Wave 13M
static void bind_ubo(void *addr) { p_bind_buf b = {.stage = 2, .index = 0, .addr = (uint64_t)addr, .size = 16}; state_op(OP_BIND_UBO, &b); }

static void composite_slots(void) {
    // NCMP + 1 vertex programs and one fragment program: every vertex program with the fragment one is a combination of its own
    enum { N = 65 }; static prog_t pv[N], pf = {.serial = 930000};
    NvShader *fs = [NvShader new]; fs->stage = 1; NvProg *fp = [NvProg new]; fp->sh[1] = fs; serial_put(pf.serial, fp);
    NSMutableArray *keep = [NSMutableArray array];
    for (int k = 0; k < N; k++) { pv[k].serial = 930001 + k; NvShader *vs = [NvShader new]; vs->stage = 0; NvProg *vp = [NvProg new]; vp->sh[0] = vs; serial_put(pv[k].serial, vp); [keep addObject:vs]; }
    memset(S.bst, 0, sizeof S.bst); S.prog = NULL;
    bind_stages(&pf, 2);
    const prog_t *first = NULL;
    for (int k = 0; k < N - 1; k++) { const prog_t *c = bind_stages(&pv[k], 1); if (!k) first = c; S.prog = c; }   // the ring full, the first combination next to be replaced
    S.prog = bind_stages(&pv[0], 1);
    CHECK(S.prog == first, "binding the first combination again finds its slot");
    const prog_t *np = bind_stages(&pv[N - 1], 1);
    CHECK(np != S.prog, "a new combination never takes the bound combination's slot");
    CHECK(np && prog_get(np)->sh[0] == keep[N - 1] && prog_get(np)->sh[1] == fs, "the new combination holds its own stages");
    CHECK(prog_get(S.prog)->sh[0] == keep[0], "the bound combination is left as it was");
    memset(S.bst, 0, sizeof S.bst); S.prog = NULL;
}

int main(void) { @autoreleasepool {
    mtl_init();
    NSError *error = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Args { device uint *p [[id(0)]]; constant uint *c [[id(1)]]; };\n"
        "kernel void va(constant Args &a [[buffer(0)]]) { a.p[0] += a.c[0]; }\n"
        "kernel void vb(constant Args &a [[buffer(0)]]) { a.p[1] = 0xb; }\n" options:nil error:&error];
    CHECK(lib != nil, "synthetic shaders compile"); if (!lib) return 1;
    NvShader *a = shader(lib, @"va"), *b = shader(lib, @"vb");
    uint8_t *data; if (posix_memalign((void **)&data, getpagesize(), 32768)) return 1;
    memset(data, 0, 32768); mtl_pool_add(data, 32768);
    uint32_t *x = (uint32_t *)data, *y = (uint32_t *)(data + 4096), *u1 = (uint32_t *)(data + 8192), *u2 = (uint32_t *)(data + 12288), *u3 = (uint32_t *)(data + 16384);
    u1[0] = 1; u2[0] = 16;
    NSError *e = nil;
    id<MTLComputePipelineState> pa = [g_dev newComputePipelineStateWithFunction:a->fn error:&e], pb = [g_dev newComputePipelineStateWithFunction:b->fn error:&e];
    CHECK(pa && pb, "pipelines");
    mtl_sub_begin(); state_reset();
    id<MTL4ComputeCommandEncoder> en = enc_c_begin(); args_dirty_all();
    #define RUN(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en, sh, 2, 0), #sh " encoded"); enc_c_pso(en, ps); enc_c_dispatch(en, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                             [en barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
    bind_ssbo(x); bind_ubo(u1);
    uint64_t e0 = enc_n(), r0 = reuse_n();
    RUN(a, pa);   // x[0] += 1
    CHECK(enc_n() == e0 + 1, "the first encode writes a block");
    RUN(a, pa);   // x[0] += 1
    CHECK(enc_n() == e0 + 1 && reuse_n() == r0 + 1, "the same shader with nothing changed reuses its block");
    // the sequence of PR #2249: a binding change, another shader of the stage writes its block, then the first shader again
    bind_ssbo(y);
    CHECK(args_changed(2), "a storage binding changes the stage's generation");
    RUN(b, pb);   // y[1] = 0xb
    CHECK(!args_changed(2), "the other shader's block is written at the new generation");
    uint64_t e1 = enc_n(), r1 = reuse_n(), p1 = patch_n();
    RUN(a, pa);   // y[0] += 1
    CHECK(enc_n() == e1 && patch_n() == p1 + 1 && reuse_n() == r1, "the first shader patches its SSBO slot after another shader's encode (Wave 13M)");
    // nothing changed: shaders that take turns on the stage keep their blocks
    uint64_t e2 = enc_n(), r2 = reuse_n();
    RUN(b, pb); RUN(a, pa); RUN(b, pb);   // y[0] += 1
    CHECK(enc_n() == e2 && reuse_n() == r2 + 3, "shaders taking turns with no binding change reuse their blocks");
    // a uniform-only change: each shader's block is patched once, then reused
    bind_ubo(u2);
    uint64_t e3 = enc_n(), p3 = patch_n(), r3 = reuse_n();
    RUN(a, pa);   // y[0] += 16
    RUN(b, pb);
    RUN(a, pa);   // y[0] += 16
    CHECK(enc_n() == e3 && patch_n() == p3 + 2 && reuse_n() == r3 + 1, "a uniform change patches each shader's block once");
    enc_c_end(en);
    CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "submission completed"); mtl_drain();
    CHECK(x[0] == 2, "the first two dispatches wrote the first storage binding");
    CHECK(y[0] == 34 && y[1] == 0xb, "after the change every dispatch wrote the new binding, with the uniform buffer bound at the time");
    composite_slots();
    // args_cbuf_only patch across an arena rollover: allocate the patched block at the end of the current arena,
    // then let cbsize_table inside the patch loop roll g_cur_arena over to a new arena.
    {
        id<MTLLibrary> lib2 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct Args2 { device uint *p [[id(0)]]; constant uint *c [[id(1)]]; constant uint *sz [[id(2)]]; };\n"
            "kernel void vc(constant Args2 &a [[buffer(0)]]) { a.p[0] += a.c[0] + (a.sz[0] > 0 ? 1u : 0u); }\n" options:nil error:&error];
        CHECK(lib2 != nil, "synthetic cbsize shader compiles");
        NvShader *vc = [NvShader new]; vc->stage = 2; vc->fn = [lib2 newFunctionWithName:@"vc"]; vc->rf.nb = 3;
        snprintf(vc->key, sizeof vc->key, "72000000000000ff_c");
        vc->ae = [vc->fn newArgumentEncoderWithBufferIndex:0]; vc->arg_len = vc->ae.encodedLength;
        vc->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
        vc->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
        vc->rf.b[2] = (nvn_rbind){.kind = NVN_RB_CBSIZE, .reg = 0, .aid = 2};
        id<MTLComputePipelineState> pvc = [g_dev newComputePipelineStateWithFunction:vc->fn error:&e];
        CHECK(pvc != nil, "cbsize pipeline");

        x[0] = 0;
        mtl_sub_begin(); state_reset();
        id<MTL4ComputeCommandEncoder> en2 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x); bind_ubo(u1);
        #define RUN2(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en2, sh, 2, 0), #sh " encoded"); enc_c_pso(en2, ps); enc_c_dispatch(en2, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                  [en2 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
        RUN2(vc, pvc);   // full encode: x[0] += u1[0] + 1 (= 2)

        bind_ubo(u2);
        size_t arg_step = (vc->arg_len + 255) & ~(size_t)255;
        if (!g_cur_arena || g_cur_arena->used + arg_step > g_cur_arena->len) {
            id<MTLBuffer> tmp; arena_alloc(arg_step, &tmp);
        }
        g_cur_arena->used = g_cur_arena->len - arg_step;
        NvArena *old_arena = g_cur_arena;
        size_t expected_off = old_arena->used;
        uint64_t expected_gpu = old_arena->gpu + expected_off;

        uint64_t p_before = patch_n();
        g_arena_epoch++; // force cbsize_table_u to allocate so this test exercises arena rollover inside patch
        RUN2(vc, pvc);   // patched encode across arena rollover: x[0] += u2[0] + 1 (= 17 -> total 19)
        CHECK(patch_n() == p_before + 1, "cbsize shader used args_cbuf_only patch path");
        CHECK(g_cur_arena != old_arena, "cbsize_table inside patch rolled over to a new arena");
        CHECK(vc->ab_buf == old_arena->buf && vc->ab_off == expected_off, "patched block stayed in the old arena at the expected offset");
        CHECK(vc->ab_gpu == expected_gpu, "patched block GPU address matches its own arena, not the rolled-over arena");
        enc_c_end(en2);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "rollover submission completed"); mtl_drain();
        CHECK(x[0] == 19, "GPU read the patched argument block from the old arena");
        #undef RUN2
    }
    // ub_padded across an arena rollover: short UBO + partial deferred update (ubp_get) after ub_padded takes the last slot of g_cur_arena.
    {
        id<MTLLibrary> lib3 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct Args3 { device uint *p [[id(0)]]; constant uint *c [[id(1)]]; };\n"
            "kernel void vd(constant Args3 &a [[buffer(0)]]) { a.p[0] = a.c[0] + a.c[1] + a.c[79]; }\n" options:nil error:&error];
        CHECK(lib3 != nil, "synthetic ub_padded shader compiles");
        NvShader *vd = [NvShader new]; vd->stage = 2; vd->fn = [lib3 newFunctionWithName:@"vd"]; vd->rf.nb = 2;
        snprintf(vd->key, sizeof vd->key, "72000000000000fe_d");
        vd->ae = [vd->fn newArgumentEncoderWithBufferIndex:0]; vd->arg_len = vd->ae.encodedLength;
        vd->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
        vd->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1, .fixw = 80};
        id<MTLComputePipelineState> pvd = [g_dev newComputePipelineStateWithFunction:vd->fn error:&e];
        CHECK(pvd != nil, "ub_padded pipeline");

        x[0] = 0; u3[0] = 7; u3[1] = 0;
        mtl_sub_begin(); state_reset();
        id<MTL4ComputeCommandEncoder> en3 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x);
        p_bind_buf b3 = {.stage = 2, .index = 0, .addr = (uint64_t)u3, .size = 16};
        state_op(OP_BIND_UBO, &b3);
        uint32_t patch_val = 42;
        mtl_sub_update(&patch_val, (uint64_t)u3 + 4, 4);   // partial deferred update inside [u3, u3+16) -> ub_padded calls ubp_get

        size_t pad_step = (4u * 80u + 255u) & ~(size_t)255u;   // 512 bytes
        if (!g_cur_arena || g_cur_arena->used + pad_step > g_cur_arena->len) {
            id<MTLBuffer> tmp; arena_alloc(pad_step, &tmp);
        }
        g_cur_arena->used = g_cur_arena->len - pad_step;
        NvArena *old_arena = g_cur_arena;

        CHECK(encode_args((id<MTLCommandEncoder>)en3, vd, 2, 0), "vd encoded");
        CHECK(g_cur_arena != old_arena, "ubp_get inside ub_padded rolled over to a new arena");
        enc_c_pso(en3, pvd); enc_c_dispatch(en3, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
        enc_c_end(en3);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "ub_padded rollover submission completed"); mtl_drain();
        CHECK(x[0] == 49, "GPU read the zero-padded UBO copy from the old arena");
    }
    // Switching graphics or compute programs preserves unaffected stages' argument blocks, and bindless pool shaders still patch on UBO-only changes while rebuilding on pool snapshot/base changes
    {
        id<MTLLibrary> lib4 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct ArgsP { device uint *p [[id(0)]]; constant uint *c [[id(1)]]; const device uint64_t *pool [[id(2)]]; };\n"
            "kernel void vp(constant ArgsP &a [[buffer(0)]]) { a.p[0] = a.c[0] + (uint)(a.pool[0] != 0); }\n"
            "kernel void vp2(constant ArgsP &a [[buffer(0)]]) { a.p[0] = a.c[0] + 2u; }\n" options:nil error:&error];
        CHECK(lib4 != nil, "synthetic bindless-pool shader compiles");
        NvShader *vp = [NvShader new]; vp->stage = 2; vp->fn = [lib4 newFunctionWithName:@"vp"]; vp->rf.nb = 3; vp->rf.pool = 1; vp->rf.bindless = 1;
        snprintf(vp->key, sizeof vp->key, "72000000000000fd_p");
        vp->ae = [vp->fn newArgumentEncoderWithBufferIndex:0]; vp->arg_len = vp->ae.encodedLength;
        vp->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
        vp->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
        vp->rf.b[2] = (nvn_rbind){.kind = NVN_RB_TEXP, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .aid = 2};
        NvShader *vp2 = [NvShader new]; vp2->stage = 2; vp2->fn = [lib4 newFunctionWithName:@"vp2"]; vp2->rf.nb = 2;
        snprintf(vp2->key, sizeof vp2->key, "72000000000000fc_p");
        vp2->ae = [vp2->fn newArgumentEncoderWithBufferIndex:0]; vp2->arg_len = vp2->ae.encodedLength;
        vp2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
        vp2->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
        prog_t p1 = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = 940001}, p2 = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = 940002}, pc = {.magic = MAGIC('P', 'R', 'O', 'G'), .serial = 940003};
        NvProg *np1 = [NvProg new]; np1->sh[2] = vp; serial_put(p1.serial, np1);
        NvProg *np2 = [NvProg new]; np2->sh[2] = vp2; serial_put(p2.serial, np2);
        NvProg *npc = [NvProg new]; npc->sh[5] = vp2; serial_put(pc.serial, npc);
        id<MTLComputePipelineState> pvp = [g_dev newComputePipelineStateWithFunction:vp->fn error:&e];
        id<MTLComputePipelineState> pvp2 = [g_dev newComputePipelineStateWithFunction:vp2->fn error:&e];
        CHECK(pvp && pvp2, "bindless-pool pipelines");

        // Verify SAMPP, IMGP, and TEXQUERY are also accepted by args_cbuf_only while TEXH/TEXU remain rejected
        static const uint8_t ok_kinds[] = {NVN_RB_TEXP, NVN_RB_SAMPP, NVN_RB_IMGP, NVN_RB_TEXQUERY};
        for (size_t k = 0; k < sizeof ok_kinds / sizeof ok_kinds[0]; k++) {
            NvShader *s = [NvShader new]; s->rf.nb = 2;
            s->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
            s->rf.b[1] = (nvn_rbind){.kind = ok_kinds[k], .aid = 1};
            CHECK(args_cbuf_only(s) == 1, "bindless pool/query kind allows CBUF-only patching");
        }
        static const uint8_t no_kinds[] = {NVN_RB_TEXH, NVN_RB_SAMPH, NVN_RB_TEXU, NVN_RB_IMGU};
        for (size_t k = 0; k < sizeof no_kinds / sizeof no_kinds[0]; k++) {
            NvShader *s = [NvShader new]; s->rf.nb = 2;
            s->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
            s->rf.b[1] = (nvn_rbind){.kind = no_kinds[k], .aid = 1};
            CHECK(args_cbuf_only(s) == 0, "UBO-handle kind stays excluded from CBUF-only patching");
        }

        mtl_sub_begin(); state_reset();
        id<MTL4ComputeCommandEncoder> en4 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x); bind_ubo(u1);
        p_bind_program bp1 = {&p1, 0x1f}, bp2 = {&p2, 0x1f}, bpc = {&pc, 0x20};
        uint64_t ep0 = enc_n(), pp0 = patch_n(), rp0 = reuse_n();
        state_op(OP_BIND_PROGRAM, &bp1);
        CHECK(encode_args((id<MTLCommandEncoder>)en4, vp, 2, 0), "vp encoded");
        state_op(OP_BIND_PROGRAM, &bp2);
        CHECK(encode_args((id<MTLCommandEncoder>)en4, vp2, 2, 0), "vp2 encoded");
        uint64_t g0 = g_args_gen[0], g1 = g_args_gen[1], g2 = g_args_gen[2], g3 = g_args_gen[3], g4 = g_args_gen[4], g5 = g_args_gen[5];
        state_op(OP_BIND_PROGRAM, &bpc);
        CHECK(g_args_gen[0] == g0 && g_args_gen[1] == g1 && g_args_gen[2] == g2 && g_args_gen[3] == g3 && g_args_gen[4] == g4 && g_args_gen[5] == g5, "compute program switch dirties no stage generation (Wave 13L: blocks are per-shader)");
        { uint64_t gg2 = g_args_ggen[2], ga2 = g_args_gen[2];
          state_op(OP_BIND_PROGRAM, &bp2); state_op(OP_BIND_PROGRAM, &bp1);
          CHECK(g_args_ggen[2] == gg2 && g_args_gen[2] == ga2, "graphics program switches dirty no generation (Wave 13O: blocks are per-shader)");
          args_snap_t sn; args_snap_save(&sn); args_dirty_all_tag(GG_PROG);
          CHECK(g_args_ggen[2] != gg2, "a probe dirty bumps ggen (Wave 13O setup)");
          args_snap_restore(&sn);
          CHECK(g_args_ggen[2] == gg2 && g_args_gen[2] == ga2, "args_snap restores the generations (Wave 13O probe pattern)"); }
        state_op(OP_BIND_PROGRAM, &bp1);
        CHECK(encode_args((id<MTLCommandEncoder>)en4, vp, 2, 0), "vp reused after program switch");
        CHECK(enc_n() == ep0 + 2 && reuse_n() == rp0 + 1, "OP_BIND_PROGRAM switch with unchanged bindings reuses block");
        bind_ubo(u2);
        CHECK(encode_args((id<MTLCommandEncoder>)en4, vp, 2, 0), "vp patched after UBO change");
        CHECK(enc_n() == ep0 + 2 && patch_n() == pp0 + 1, "bindless pool shader uses patch path when only UBO changes");
        g_pool_snap_gen++;
        bind_ubo(u1);
        CHECK(encode_args((id<MTLCommandEncoder>)en4, vp, 2, 0), "vp re-encoded after pool snapshot gen bump");
        CHECK(enc_n() == ep0 + 3 && patch_n() == pp0 + 1, "pool snapshot bump forces full encode instead of patching");
        enc_c_end(en4);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "bindless pool patch submission completed"); mtl_drain();
        serial_del(p1.serial); serial_del(p2.serial); serial_del(pc.serial);
    }
    // Wave 13J: per-kind generations - a bind class a shader does not read leaves its block current (mask 0
    // never falls to a kind bind), the classes it reads invalidate it, and a generic dirty invalidates all.
    {
        NvShader *k0 = [NvShader new]; k0->rf.nb = 2;   // CBUF + pool only: mask 0
        k0->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
        k0->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXP, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .aid = 1};
        NvShader *k1 = [NvShader new]; k1->rf.nb = 2;   // direct TEX + IMG: mask bits 0+3
        k1->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 3, .aid = 0};
        k1->rf.b[1] = (nvn_rbind){.kind = NVN_RB_IMG, .reg = 1, .aid = 1};
        p_bind_handles th = {.stage = 2, .first = 0, .n = 1}; th.h[0] = 0x1110001;
        p_bind_handles sh2 = {.stage = 2, .first = 0, .n = 1}; sh2.h[0] = 0x2220002;
        p_bind_handles ih = {.stage = 2, .first = 0, .n = 1}; ih.h[0] = 0x3330003;
        kgen_snap(k0, 2); kgen_snap(k1, 2);
        CHECK(args_gen_ok(k0, 2) && args_gen_ok(k1, 2), "snapshot generations are current");
        CHECK(k0->ab_kind_mask == 0 && k1->ab_kind_mask == ((1u << 0) | (1u << 3)), "kind masks built from bindings");
        state_op(OP_BIND_TEX, &th);
        CHECK(args_gen_ok(k1, 2) && args_gen_ok(k0, 2), "a texture bind to slot 0 leaves the slot-3 reader current (Wave 13L per-slot)");
        kgen_snap(k1, 2);
        state_op(OP_BIND_SAMP, &sh2);
        CHECK(args_gen_ok(k1, 2) && args_gen_ok(k0, 2), "a sampler bind leaves TEX/IMG and mask-0 shaders current");
        state_op(OP_BIND_IMG, &ih);
        CHECK(!args_gen_ok(k1, 2) && args_gen_ok(k0, 2), "an image bind invalidates only image readers");
        kgen_snap(k1, 2);
        bind_ssbo(x);
        CHECK(args_gen_ok(k1, 2) && args_gen_ok(k0, 2), "a storage bind leaves TEX/IMG and mask-0 shaders current");
        // Wave 13L per-slot: k1 reads TEX slot 3 - a bind to slot 5 leaves it current, to slot 3 invalidates
        { p_bind_handles t5 = {.stage = 2, .first = 5, .n = 1}; t5.h[0] = 0x7770007; state_op(OP_BIND_TEX, &t5);
          CHECK(args_gen_ok(k1, 2), "tex bind to an unread slot leaves the shader current");
          p_bind_handles t3 = {.stage = 2, .first = 3, .n = 1}; t3.h[0] = 0x8880008; state_op(OP_BIND_TEX, &t3);
          CHECK(!args_gen_ok(k1, 2), "tex bind to the read slot invalidates");
          kgen_snap(k1, 2); }
        // Wave 13L per-reg SSBO: k2 reads SBUFP reg 0 only
        { NvShader *k2 = [NvShader new]; k2->rf.nb = 2;
          k2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .aid = 0};
          k2->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
          kgen_snap(k2, 2);
          p_bind_buf b1 = {.stage = 2, .index = 1, .addr = (uint64_t)y, .size = 64}; state_op(OP_BIND_SSBO, &b1);
          CHECK(args_gen_ok(k2, 2), "ssbo bind to an unread reg leaves the shader current");
          bind_ssbo(y);
          CHECK(!args_gen_ok(k2, 2), "ssbo bind to the read reg invalidates"); }
        // Wave 13L push: only push readers fall to a push-constant change
        { NvShader *k3 = [NvShader new]; k3->rf.nb = 2;
          k3->rf.b[0] = (nvn_rbind){.kind = NVN_RB_PUSH, .reg = 0, .aid = 0};
          k3->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
          struct { p_push_const h; uint8_t buf[16]; } pcw = {.h = {.compute = 0, .offset = 0, .size = 16}}; memset(pcw.buf, 0x5a, 16);   // p_push_const's data is a flexible array: storage follows the header
          kgen_snap(k3, 2); kgen_snap(k0, 2);
          state_op(OP_PUSH_CONST, &pcw.h);
          CHECK(!args_gen_ok(k3, 2), "push change invalidates a push reader");
          CHECK(args_gen_ok(k0, 2), "push change leaves a non-push shader current"); }
        args_dirty(2);
        CHECK(!args_gen_ok(k1, 2) && !args_gen_ok(k0, 2), "a generic dirty invalidates every shader on the stage");
        // encode level: shader a reads SSBO+CBUF (mask bit 2): TEX/SAMP binds reuse its block, an SSBO bind re-encodes
        mtl_sub_begin(); state_reset();
        id<MTL4ComputeCommandEncoder> en5 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x); bind_ubo(u1);
        uint64_t ek0 = enc_n(), rk5 = reuse_n();
        CHECK(encode_args((id<MTLCommandEncoder>)en5, a, 2, 0), "a encoded (kind test)"); enc_c_pso(en5, pa); enc_c_dispatch(en5, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
        [en5 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        state_op(OP_BIND_TEX, &th); th.h[0] = 0x4440004; state_op(OP_BIND_TEX, &th);
        state_op(OP_BIND_SAMP, &sh2); sh2.h[0] = 0x5550005; state_op(OP_BIND_SAMP, &sh2);
        CHECK(encode_args((id<MTLCommandEncoder>)en5, a, 2, 0), "a re-encoded check");
        CHECK(enc_n() == ek0 + 1 && reuse_n() == rk5 + 1, "TEX/SAMP binds reuse an SSBO-only shader's block");
        enc_c_pso(en5, pa); enc_c_dispatch(en5, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
        [en5 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
        bind_ssbo(y);
        uint64_t pk0 = patch_n();
        CHECK(encode_args((id<MTLCommandEncoder>)en5, a, 2, 0), "a after ssbo bind");
        CHECK(enc_n() == ek0 + 1 && patch_n() == pk0 + 1, "an SSBO bind patches the SSBO reader's block (Wave 13M)");
        CHECK(sbw_hits((uint64_t)y, (uint64_t)y + 64), "patched rw SSBO hazard note replayed (Wave 13M)");
        enc_c_pso(en5, pa); enc_c_dispatch(en5, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
        enc_c_end(en5);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "kind-test submission completed"); mtl_drain();
        CHECK(y[0] == 35, "the patched SSBO slot wrote the new binding");
    }
    // Wave 13M: direct TEX patch (incl. combined CBUF+TEX+SSBO and slow fallback), TBUF routing, 2D-rows
    // fallback/patch, ab_tex_hi/ab_has_rid builds, and the reg/ser vs pool split of args_sync_dirty.
    {
        id<MTLLibrary> lib5 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct ArgsT { device uint *p [[id(0)]]; texture2d<float> tex [[id(1)]]; constant uint *c [[id(2)]]; };\n"
            "kernel void ve(constant ArgsT &a [[buffer(0)]]) { a.p[0] = (uint)(a.tex.read(uint2(0,0)).x * 255.0f + 0.5f) + a.c[0]; }\n"
            "struct ArgsB { device uint *p [[id(0)]]; texture_buffer<uint> tb [[id(1)]]; };\n"
            "kernel void vf(constant ArgsB &a [[buffer(0)]]) { a.p[0] = a.tb.read(0u).x; }\n"
            "struct ArgsR { device uint *p [[id(0)]]; texture2d<uint> tex [[id(1)]]; };\n"
            "kernel void vr(constant ArgsR &a [[buffer(0)]]) { a.p[0] = a.tex.read(uint2(0,0)).x; }\n" options:nil error:&error];
        CHECK(lib5 != nil, "synthetic tex/tbuf shaders compile");
        tex_t ta, tb2;
        id<MTLTexture> txa = m13_texture(&ta, 10), txb = m13_texture(&tb2, 30);
        CHECK(txa && txb, "synthetic textures allocated");
        mtl_reg_tex(201, &ta, NULL); mtl_reg_tex(202, &tb2, NULL);
        NvShader *vt = [NvShader new]; vt->stage = 2; vt->fn = [lib5 newFunctionWithName:@"ve"]; vt->rf.nb = 3;
        snprintf(vt->key, sizeof vt->key, "72000000000000f5_t");
        vt->ae = [vt->fn newArgumentEncoderWithBufferIndex:0]; vt->arg_len = vt->ae.encodedLength;
        vt->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
        vt->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
        vt->rf.b[2] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 2};
        id<MTLComputePipelineState> pve = [g_dev newComputePipelineStateWithFunction:vt->fn error:&e];
        CHECK(pve != nil, "tex pipeline");
        x[0] = 0; y[0] = 0;
        mtl_sub_begin(); state_reset();
        id<MTL4ComputeCommandEncoder> en6 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x); bind_ubo(u1); bind_tex_slot0(201);
        #define RUN6(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en6, sh, 2, 0), #sh " encoded"); enc_c_pso(en6, ps); enc_c_dispatch(en6, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                 [en6 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
        uint64_t et0 = enc_n(), pt0 = patch_n();
        RUN6(vt, pve);   // slow: x = 10 + 1
        CHECK(enc_n() == et0 + 1, "first TEX encode is slow");
        bind_tex_slot0(202);
        RUN6(vt, pve);   // patch TEX slot: x = 30 + 1
        CHECK(enc_n() == et0 + 1 && patch_n() == pt0 + 1, "TEX rebind patches the direct TEX slot (Wave 13M)");
        bind_ssbo(y); bind_ubo(u2); bind_tex_slot0(201);
        RUN6(vt, pve);   // combined patch: y = 10 + 16
        CHECK(enc_n() == et0 + 1 && patch_n() == pt0 + 2, "combined CBUF+TEX+SSBO patch (Wave 13M)");
        bind_tex_slot0(999);   // unregistered: the fast resolve misses, slow dummies it
        RUN6(vt, pve);   // slow (SSBO still y): y = 0 + 16
        CHECK(enc_n() == et0 + 2 && patch_n() == pt0 + 2, "unready TEX descriptor falls back to slow (Wave 13M)");
        bind_tex_slot0(202);
        RUN6(vt, pve);   // patch again (SSBO still y): y = 30 + 16
        CHECK(enc_n() == et0 + 2 && patch_n() == pt0 + 3, "TEX patch again after a slow re-encode (Wave 13M)");
        enc_c_end(en6);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "tex patch submission completed"); mtl_drain();
        CHECK(x[0] == 31 && y[0] == 46, "patched TEX/SSBO/CBUF slots read at the GPU");
        #undef RUN6
        // TBUF routing: a buffer slot bound to 2D textures dummies in slow and in patch alike.
        {
            NvShader *vb = [NvShader new]; vb->stage = 2; vb->fn = [lib5 newFunctionWithName:@"vf"]; vb->rf.nb = 2;
            snprintf(vb->key, sizeof vb->key, "72000000000000f4_b");
            vb->ae = [vb->fn newArgumentEncoderWithBufferIndex:0]; vb->arg_len = vb->ae.encodedLength;
            vb->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vb->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TBUF, .reg = 0, .aid = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_UINT};
            id<MTLComputePipelineState> pvf = [g_dev newComputePipelineStateWithFunction:vb->fn error:&e];
            CHECK(pvf != nil, "tbuf pipeline");
            x[0] = 77;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en7 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); bind_tex_slot0(201);
            uint64_t eb0 = enc_n(), pb0 = patch_n();
            CHECK(encode_args((id<MTLCommandEncoder>)en7, vb, 2, 0), "vb encoded"); enc_c_pso(en7, pvf); enc_c_dispatch(en7, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
            [en7 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice];
            bind_tex_slot0(202);
            CHECK(encode_args((id<MTLCommandEncoder>)en7, vb, 2, 0), "vb re-encoded");
            CHECK(enc_n() == eb0 + 1 && patch_n() == pb0 + 1, "TBUF rebind patches the direct TBUF slot (Wave 13M)");
            enc_c_pso(en7, pvf); enc_c_dispatch(en7, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1));
            enc_c_end(en7);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "tbuf patch submission completed"); mtl_drain();
            CHECK(x[0] == 0, "TBUF over a 2D texture reads the dummy in both routes");
        }
        // 2D rows: a f1d TEX slot bound to a buffer texture. Non-view-pool resolves through the rows fast path in
        // patch; view-pool bails to slow (whose rows rid path builds the view). Either way the value is right.
        {
            uint32_t *btmem = (uint32_t *)(void *)(data + 20480);
            for (int i = 0; i < 16; i++) btmem[i] = 200u + (uint32_t)i;
            tex_t bt = {.magic = MAGIC('T', 'E', 'X', 0), .serial = m13_next_serial++, .mem = data + 20480, .off = 20480};
            bt.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32UI, .width = 16, .height = 1, .depth = 1, .levels = 1, .samples = 1};
            nvn_tex_layout(&bt.d, &bt.L); mtl_tex_init(&bt); mtl_reg_tex(203, &bt, NULL);
            uint32_t *bt2mem = (uint32_t *)(void *)(data + 22528);
            for (int i = 0; i < 16; i++) bt2mem[i] = 300u + (uint32_t)i;
            tex_t bt2 = {.magic = MAGIC('T', 'E', 'X', 0), .serial = m13_next_serial++, .mem = data + 22528, .off = 22528};
            bt2.d = bt.d;
            nvn_tex_layout(&bt2.d, &bt2.L); mtl_tex_init(&bt2); mtl_reg_tex(204, &bt2, NULL);
            NvShader *vr = [NvShader new]; vr->stage = 2; vr->fn = [lib5 newFunctionWithName:@"vr"]; vr->rf.nb = 2;
            snprintf(vr->key, sizeof vr->key, "72000000000000f3_r");
            vr->ae = [vr->fn newArgumentEncoderWithBufferIndex:0]; vr->arg_len = vr->ae.encodedLength;
            vr->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vr->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .f1d = 1};
            id<MTLComputePipelineState> pvr = [g_dev newComputePipelineStateWithFunction:vr->fn error:&e];
            CHECK(pvr != nil, "rows pipeline");
            x[0] = 0;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en8 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); bind_tex_slot0(203);
            uint64_t er0 = enc_n(), pr0 = patch_n();
            #define RUN8(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en8, sh, 2, 0), #sh " encoded"); enc_c_pso(en8, ps); enc_c_dispatch(en8, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en8 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
            RUN8(vr, pvr);   // slow rows: x = 200
            bind_tex_slot0(204);
            RUN8(vr, pvr);   // rows of the other buffer texture: x = 300
            bind_tex_slot0(203);
            RUN8(vr, pvr);   // rows again: patch (fast rows) or slow (view-pool bail): x = 200
            if (view_pool_on()) CHECK(enc_n() == er0 + 3 && patch_n() == pr0, "rows rebind falls back to slow under view-pool (Wave 13M)");
            else CHECK(enc_n() == er0 + 1 && patch_n() == pr0 + 2, "rows rebind patches through the rows fast path (Wave 13M)");
            enc_c_end(en8);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "rows submission completed"); mtl_drain();
            CHECK(x[0] == 200, "2D rows over a buffer texture reads element 0");
            #undef RUN8
            // Wave 13O: tbias-patched f1d TEX (UE4 vertex-pulling shape): slow stamps the tbias snapshot;
            // a rebind patches the slot AND rewrites the lead entry (patch_tex_rid bailed on tbx in 13N).
            {
                id<MTLLibrary> lib6 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                    "struct ArgsTB { device uint *p [[id(0)]]; texture2d<uint> tex [[id(1)]]; constant uint *tb [[id(2)]]; };\n"
                    "kernel void vg(constant ArgsTB &a [[buffer(0)]]) { a.p[0] = a.tb[0] + a.tex.read(uint2(0,0)).x; }\n" options:nil error:&error];
                CHECK(lib6 != nil, "synthetic tbias shader compiles");
                NvShader *vtb = [NvShader new]; vtb->stage = 2; vtb->fn = [lib6 newFunctionWithName:@"vg"]; vtb->rf.nb = 3; vtb->rf.tbias_n = 2;
                snprintf(vtb->key, sizeof vtb->key, "72000000000000f0_tb");
                vtb->ae = [vtb->fn newArgumentEncoderWithBufferIndex:0]; vtb->arg_len = vtb->ae.encodedLength;
                vtb->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
                vtb->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .f1d = 1, .tbx = 1};
                vtb->rf.b[2] = (nvn_rbind){.kind = NVN_RB_TBIAS, .aid = 2};
                id<MTLComputePipelineState> pvg = [g_dev newComputePipelineStateWithFunction:vtb->fn error:&e];
                CHECK(pvg != nil, "tbias pipeline");
                void *tv203 = NULL, *tv204 = NULL; uint8_t vttd;
                (void)tex_fast_rid_meta(203, &tv203, &vttd, NULL);
                (void)tex_fast_rid_meta(204, &tv204, &vttd, NULL);
                uint32_t lead203 = tbuf_lead(203, (__bridge id<MTLTexture>)tv203), lead204 = tbuf_lead(204, (__bridge id<MTLTexture>)tv204);
                CHECK(tv203 && tv204, "rows textures resolve for lead expectations (Wave 13O)");
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en12 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); bind_tex_slot0(203);
                #define RUN12(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en12, sh, 2, 0), #sh " encoded"); enc_c_pso(en12, ps); enc_c_dispatch(en12, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                         [en12 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t etb0 = enc_n(), ptb0 = patch_n();
                RUN12(vtb, pvg);   // slow: x = lead203 + 200
                CHECK(enc_n() == etb0 + 1, "first tbias encode is slow (Wave 13O)");
                CHECK(vtb->ab_tbias_cpu && vtb->ab_tbias_cpu[0] == lead203, "slow stamps the tbias snapshot with the lead (Wave 13O)");
                bind_tex_slot0(204);
                RUN12(vtb, pvg);   // patch slot + rewrite lead: x = lead204 + 300
                if (view_pool_on()) CHECK(enc_n() == etb0 + 2 && patch_n() == ptb0, "tbias rebind falls back to slow under view-pool (Wave 13O)");
                else CHECK(enc_n() == etb0 + 1 && patch_n() == ptb0 + 1, "f1d TEX rebind patches with tbx (Wave 13O)");
                CHECK(vtb->ab_tbias_cpu && vtb->ab_tbias_cpu[0] == lead204, "patched tbias entry rewritten to the new lead (Wave 13O)");
                enc_c_end(en12);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "tbias submission completed"); mtl_drain();
                if (view_pool_on()) CHECK(x[0] == lead204 + 300, "slow tbias table read at the GPU under view-pool (Wave 13O)");
                else CHECK(x[0] == lead204 + 300, "patched tbias table read at the GPU (Wave 13O)");
                #undef RUN12
                // direct resolver checks: TBUF tbx returns tbuf_lead without shadowing (slow's in-place read)
                bind_tex_slot0(203);
                nvn_rbind tbb = {.kind = NVN_RB_TBUF, .reg = 0, .aid = 1, .dtt = MTLTextureTypeTextureBuffer, .dpf = NVN_DPF_UINT, .tbx = 1};
                uint64_t ridd; uint32_t ldd = 999;
                { void *tvv = NULL; uint8_t vttt = 0; (void)tex_fast_rid_meta(203, &tvv, &vttt, NULL);
                  int tvp = vttt == MTLTextureTypeTextureBuffer && g_treg[203].tvp_base_slot1 && tvv == g_treg[203].tvp_buf_bk;
                  int rr = patch_tbuf_rid(&tbb, 2, &ridd, &ldd);
                  CHECK(tvp ? rr == 0 : (rr == 1 && ldd == lead203), "patch_tbuf_rid returns the lead for tbx (tvp pool buffers bail to slow) (Wave 13O)"); }
                nvn_rbind txb = {.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .f1d = 1, .tbx = 1};
                ldd = 999; uint32_t tdd = 999;
                if (!view_pool_on()) CHECK(patch_tex_rid(&txb, 2, &ridd, &ldd, &tdd) == 1 && ldd == lead203 && tdd == (uint32_t)((__bridge id<MTLTexture>)tv203).width - lead203, "patch_tex_rid rows returns the memo lead and tail for tbx (Wave 13O lead, Wave 13P tail)");   // view-pool bails the rows resolve to slow, as in the rows test above
            }
            mtl_reg_tex(203, NULL, NULL); mtl_reg_tex(204, NULL, NULL);
        }
        // Wave 13P: f1d tbias patch byte-for-byte vs slow. Two buffer textures with different leads (1 vs 2
        // elements past the view alignment) and different widths (10 vs 20, hence different tails): a tbx>0
        // rebind must rewrite BOTH the lead and the tail-group word (13O left the stale tail, clamping the new
        // mesh's fetches); a tbx==0 rebind must bind slow's bias_mode-0 (lead-shifted) view, not 13O's forced
        // bias_mode-1 root-offset view; an unbound (dummy) rebind must clear both words to 0 as slow does.
        {
            NSUInteger al13p = tbuf_view_align(MTLPixelFormatR32Uint);
            uint64_t offA = ((24576 + al13p - 1) / al13p) * al13p + 4, offB = ((28672 + al13p - 1) / al13p) * al13p + 8;
            uint32_t *memA = (uint32_t *)(void *)(data + offA), *memB = (uint32_t *)(void *)(data + offB);
            for (int i = 0; i < 10; i++) memA[i] = 1000u + (uint32_t)i;
            memA[-1] = 901;   // the element the bias_mode-1 (root-offset) view reads at 0
            for (int i = 0; i < 20; i++) memB[i] = 2000u + (uint32_t)i;
            ((uint32_t *)(void *)(data + offB))[-2] = 902; ((uint32_t *)(void *)(data + offB))[-1] = 903;
            tex_t btA = {.magic = MAGIC('T', 'E', 'X', 0), .serial = m13_next_serial++, .mem = data + offA, .off = (int64_t)offA};
            btA.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32UI, .width = 10, .height = 1, .depth = 1, .levels = 1, .samples = 1};
            nvn_tex_layout(&btA.d, &btA.L); mtl_tex_init(&btA); mtl_reg_tex(210, &btA, NULL);
            tex_t btB = {.magic = MAGIC('T', 'E', 'X', 0), .serial = m13_next_serial++, .mem = data + offB, .off = (int64_t)offB};
            btB.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_BUFFER, .format = NVN_FORMAT_R32UI, .width = 20, .height = 1, .depth = 1, .levels = 1, .samples = 1};
            nvn_tex_layout(&btB.d, &btB.L); mtl_tex_init(&btB); mtl_reg_tex(211, &btB, NULL);
            void *tvA = NULL, *tvB = NULL; uint8_t vttA = 0, vttB = 0;
            (void)tex_fast_rid_meta(210, &tvA, &vttA, NULL); (void)tex_fast_rid_meta(211, &tvB, &vttB, NULL);
            uint32_t leadA = tbuf_lead(210, (__bridge id<MTLTexture>)tvA), leadB = tbuf_lead(211, (__bridge id<MTLTexture>)tvB);
            CHECK(tvA && tvB && leadA == 1 && leadB == 2, "13P fixtures: buffer views start 1 and 2 elements before their textures");
            id<MTLLibrary> lib7 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "struct ArgsTB2 { device uint *p [[id(0)]]; texture2d<uint> tex [[id(1)]]; constant uint *tb [[id(2)]]; };\n"
                "kernel void vg2(constant ArgsTB2 &a [[buffer(0)]]) { a.p[0] = a.tb[0]; a.p[1] = a.tb[1]; a.p[2] = a.tex.read(uint2(0,0)).x; }\n"
                "struct ArgsR2 { device uint *p [[id(0)]]; texture2d<uint> tex [[id(1)]]; };\n"
                "kernel void vr2(constant ArgsR2 &a [[buffer(0)]]) { a.p[0] = a.tex.read(uint2(0,0)).x; }\n" options:nil error:&error];
            CHECK(lib7 != nil, "synthetic 13P tbias shaders compile");
            NvShader *vtb2 = [NvShader new]; vtb2->stage = 2; vtb2->fn = [lib7 newFunctionWithName:@"vg2"]; vtb2->rf.nb = 3; vtb2->rf.tbias_n = 2;
            snprintf(vtb2->key, sizeof vtb2->key, "72000000000000f0_p2");
            vtb2->ae = [vtb2->fn newArgumentEncoderWithBufferIndex:0]; vtb2->arg_len = vtb2->ae.encodedLength;
            vtb2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vtb2->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .f1d = 1, .tbx = 1};
            vtb2->rf.b[2] = (nvn_rbind){.kind = NVN_RB_TBIAS, .aid = 2};
            id<MTLComputePipelineState> pvg2 = [g_dev newComputePipelineStateWithFunction:vtb2->fn error:&e];
            NvShader *vtb2s = [NvShader new]; vtb2s->stage = 2; vtb2s->fn = vtb2->fn; vtb2s->rf.nb = 3; vtb2s->rf.tbias_n = 2;   // fresh-slow twin of vtb2
            snprintf(vtb2s->key, sizeof vtb2s->key, "72000000000000f0_s2");
            vtb2s->ae = [vtb2s->fn newArgumentEncoderWithBufferIndex:0]; vtb2s->arg_len = vtb2s->ae.encodedLength;
            vtb2s->rf.b[0] = vtb2->rf.b[0]; vtb2s->rf.b[1] = vtb2->rf.b[1]; vtb2s->rf.b[2] = vtb2->rf.b[2];
            NvShader *vtb0 = [NvShader new]; vtb0->stage = 2; vtb0->fn = [lib7 newFunctionWithName:@"vr2"]; vtb0->rf.nb = 2;
            snprintf(vtb0->key, sizeof vtb0->key, "72000000000000f0_p0");
            vtb0->ae = [vtb0->fn newArgumentEncoderWithBufferIndex:0]; vtb0->arg_len = vtb0->ae.encodedLength;
            vtb0->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vtb0->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_UINT, .f1d = 1, .tbx = 0};
            id<MTLComputePipelineState> pvr2 = [g_dev newComputePipelineStateWithFunction:vtb0->fn error:&e];
            NvShader *vtb0s = [NvShader new]; vtb0s->stage = 2; vtb0s->fn = vtb0->fn; vtb0s->rf.nb = 2;   // fresh-slow twin of vtb0
            snprintf(vtb0s->key, sizeof vtb0s->key, "72000000000000f0_s0");
            vtb0s->ae = [vtb0s->fn newArgumentEncoderWithBufferIndex:0]; vtb0s->arg_len = vtb0s->ae.encodedLength;
            vtb0s->rf.b[0] = vtb0->rf.b[0]; vtb0s->rf.b[1] = vtb0->rf.b[1];
            CHECK(pvg2 != nil && pvr2 != nil, "13P tbias pipelines");
            #define SLOT1(s_) ({ uint64_t v13p = 0; memcpy(&v13p, (s_)->ab_cpu + 8, 8); v13p; })
            x[0] = x[1] = x[2] = 0; y[0] = 0;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en13 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); bind_tex_slot0(210);
            #define RUN13(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en13, sh, 2, 0), #sh " encoded"); enc_c_pso(en13, ps); enc_c_dispatch(en13, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en13 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
            uint64_t e13 = enc_n();
            RUN13(vtb2, pvg2);   // slow over 210: tb = {1, 10}, read(0) = 901 (root element)
            CHECK(enc_n() == e13 + 1, "13P tbx first encode is slow");
            CHECK(vtb2->ab_tbias_cpu && vtb2->ab_tbias_cpu[0] == leadA && vtb2->ab_tbias_cpu[1] == 10, "slow stamps {lead, tail} for the first buffer (Wave 13P)");
            uint64_t e13b = enc_n(), p13b = patch_n();
            bind_tex_slot0(211);
            RUN13(vtb2, pvg2);   // rebind over 211 (lead 2, width 20): patch slot AND both tbias words
            if (view_pool_on()) CHECK(enc_n() == e13b + 1 && patch_n() == p13b, "13P tbx rebind falls back to slow under view-pool");
            else CHECK(enc_n() == e13b && patch_n() == p13b + 1, "13P tbx rebind patches slot and tbias (lead and tail)");
            CHECK(vtb2->ab_tbias_cpu && vtb2->ab_tbias_cpu[0] == leadB && vtb2->ab_tbias_cpu[1] == 20, "patched tbias rewrites the tail word too, not 13O's stale 10 (Wave 13P)");
            uint64_t e13c = enc_n();
            CHECK(encode_args((id<MTLCommandEncoder>)en13, vtb2s, 2, 0), "13P fresh-slow twin encoded");
            CHECK(enc_n() == e13c + 1 && vtb2s->ab_tbias_cpu && !memcmp(vtb2->ab_tbias_cpu, vtb2s->ab_tbias_cpu, 2 * sizeof(uint32_t)), "patched tbias table is byte-identical to a fresh slow encode (Wave 13P)");
            CHECK(SLOT1(vtb2) == SLOT1(vtb2s), "patched TEX slot RID is identical to slow's (Wave 13P)");
            uint64_t e13d = enc_n(), p13d = patch_n();
            bind_tex_slot0(0);   // unbound: the dummy path, slow's table words are both 0
            RUN13(vtb2, pvg2);
            CHECK(enc_n() == e13d && patch_n() == p13d + 1, "13P dummy rebind patches the slot (the dummy resolve precedes the view-pool rows bail)");
            CHECK(vtb2->ab_tbias_cpu && vtb2->ab_tbias_cpu[0] == 0 && vtb2->ab_tbias_cpu[1] == 0, "patched dummy tbias clears lead and tail to slow's zeros (Wave 13P)");
            bind_ssbo(y); bind_tex_slot0(210);
            uint64_t e13e = enc_n();
            RUN13(vtb0, pvr2);   // slow, tbx==0: bias_mode 0, read(0) = element 0 of 210 (1000)
            CHECK(enc_n() == e13e + 1, "13P tbx==0 first encode is slow");
            uint64_t e13f = enc_n(), p13f = patch_n();
            bind_tex_slot0(211);
            RUN13(vtb0, pvr2);   // patch: must keep bias_mode 0 - read(0) = element 0 of 211 (2000), not the root element (902)
            if (view_pool_on()) CHECK(enc_n() == e13f + 1 && patch_n() == p13f, "13P tbx==0 rebind falls back to slow under view-pool");
            else CHECK(enc_n() == e13f && patch_n() == p13f + 1, "13P tbx==0 rebind patches");
            uint64_t e13g = enc_n();
            CHECK(encode_args((id<MTLCommandEncoder>)en13, vtb0s, 2, 0), "13P tbx==0 fresh-slow twin encoded");
            CHECK(enc_n() == e13g + 1 && SLOT1(vtb0) == SLOT1(vtb0s), "patched tbx==0 slot RID is slow's bias_mode-0 RID, identical offset shift (Wave 13P)");
            bind_ssbo(x);
            RUN13(vtb2, pvg2);   // final dispatch: patched tbx row over 211
            enc_c_end(en13);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13P tbias submission completed"); mtl_drain();
            CHECK(x[0] == leadB && x[1] == 20 && x[2] == 902, "patched tbias {lead, tail} and root-offset view read at the GPU (Wave 13P)");
            CHECK(y[0] == 2000, "patched tbx==0 view reads the texture's own element 0 at the GPU (Wave 13P)");
            #undef RUN13
            #undef SLOT1
            mtl_reg_tex(210, NULL, NULL); mtl_reg_tex(211, NULL, NULL);
        }
        // Wave 13Q: TEXH/SAMPH/UBOP UBO rebinds patch in encode_args_patch (dirty_ncb) instead of bailing
        // noncb to slow; patched slots must equal a fresh slow encode's GPU addresses exactly. Uses the
        // still-registered 201/202 textures with sampler handles in the same UBO words (tex | sid<<20).
        {
            samp_par sp13 = {.minf = NVN_MIN_FILTER_NEAREST, .magf = NVN_MAG_FILTER_NEAREST, .ws = NVN_WRAP_MODE_CLAMP_TO_EDGE, .wt = NVN_WRAP_MODE_CLAMP_TO_EDGE, .wr = NVN_WRAP_MODE_CLAMP_TO_EDGE, .lod_max = 1000};
            mtl_reg_samp(1, &sp13); sp13.ws = NVN_WRAP_MODE_REPEAT; mtl_reg_samp(2, &sp13);
            uint64_t *hu1 = (uint64_t *)(void *)(data + 20480), *hu2 = (uint64_t *)(void *)(data + 21504);
            memset(hu1, 0, 64); memset(hu2, 0, 64);
            hu1[0] = 201 | (1ull << 20); hu2[0] = 202 | (2ull << 20);
            uint32_t *ubA = (uint32_t *)(void *)(data + 26624), *ubB = (uint32_t *)(void *)(data + 27136);
            for (int i = 0; i < 16; i++) { ubA[i] = 777; ubB[i] = 888; }
            id<MTLLibrary> lib8 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                "struct ArgsHT { device uint *p [[id(0)]]; constant ulong *ht [[id(1)]]; constant ulong *hs [[id(2)]]; };\n"
                "kernel void vh(constant ArgsHT &a [[buffer(0)]]) { a.p[0] = (uint)(a.ht[2] + a.hs[2]); }\n"
                "struct ArgsUB { device uint *p [[id(0)]]; device uint *u [[id(1)]]; };\n"
                "kernel void vu(constant ArgsUB &a [[buffer(0)]]) { a.p[0] = a.u[0]; }\n" options:nil error:&error];
            CHECK(lib8 != nil, "synthetic 13Q htab/ubop shaders compile");
            #define BIND_UBO13Q(reg_, addr_) do { p_bind_buf bb13 = {.stage = 2, .index = (reg_), .addr = (uint64_t)(addr_), .size = 64}; state_op(OP_BIND_UBO, &bb13); } while (0)
            #define SLOT13Q(s_, aid_) ({ uint64_t v13 = 0; memcpy(&v13, (s_)->ab_cpu + 8 * (aid_), 8); v13; })
            NvShader *vht = [NvShader new]; vht->stage = 2; vht->fn = [lib8 newFunctionWithName:@"vh"]; vht->rf.nb = 3; vht->rf.htab = 1;
            snprintf(vht->key, sizeof vht->key, "72000000000000f0_hq");
            vht->ae = [vht->fn newArgumentEncoderWithBufferIndex:0]; vht->arg_len = vht->ae.encodedLength;
            vht->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vht->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXH, .reg = 3, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
            vht->rf.b[2] = (nvn_rbind){.kind = NVN_RB_SAMPH, .reg = 3, .aid = 2};
            id<MTLComputePipelineState> pvh = [g_dev newComputePipelineStateWithFunction:vht->fn error:&e];
            NvShader *vhts = [NvShader new]; vhts->stage = 2; vhts->fn = vht->fn; vhts->rf.nb = 3; vhts->rf.htab = 1;   // fresh-slow twin
            snprintf(vhts->key, sizeof vhts->key, "72000000000000f0_hs");
            vhts->ae = [vhts->fn newArgumentEncoderWithBufferIndex:0]; vhts->arg_len = vhts->ae.encodedLength;
            vhts->rf.b[0] = vht->rf.b[0]; vhts->rf.b[1] = vht->rf.b[1]; vhts->rf.b[2] = vht->rf.b[2];
            CHECK(pvh != nil, "13Q htab pipeline");
            x[0] = 0;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en14 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); BIND_UBO13Q(3, hu1);
            uint64_t eh0 = enc_n(), ph0 = patch_n();
            CHECK(encode_args((id<MTLCommandEncoder>)en14, vht, 2, 0), "13Q vht first encode");   // slow (encode-only: slots compared CPU-side below)
            CHECK(enc_n() == eh0 + 1 && patch_n() == ph0, "13Q TEXH/SAMPH first encode is slow");
            uint64_t ht1 = SLOT13Q(vht, 1), hs1 = SLOT13Q(vht, 2);
            CHECK(ht1 && hs1 && ht1 != hs1, "slow stamps distinct TEXH/SAMPH table addresses (Wave 13Q)");
            uint64_t eh1 = enc_n(), ph1 = patch_n();
            BIND_UBO13Q(3, hu2);   // the TEXH/SAMPH UBO rebinds to the second handle table
            CHECK(encode_args((id<MTLCommandEncoder>)en14, vht, 2, 0), "13Q vht re-encoded");
            CHECK(enc_n() == eh1 && patch_n() == ph1 + 1, "TEXH/SAMPH UBO rebind patches, not slow (Wave 13Q dirty_ncb)");
            uint64_t ht2 = SLOT13Q(vht, 1), hs2 = SLOT13Q(vht, 2);
            CHECK(ht2 != ht1 && hs2 != hs1, "patched TEXH/SAMPH slots move to the new tables (Wave 13Q)");
            uint64_t eh2 = enc_n();
            CHECK(encode_args((id<MTLCommandEncoder>)en14, vhts, 2, 0), "13Q fresh-slow twin encoded");
            CHECK(enc_n() == eh2 + 1 && SLOT13Q(vhts, 1) == ht2 && SLOT13Q(vhts, 2) == hs2, "patched TEXH/SAMPH addresses identical to fresh slow (Wave 13Q)");
            uint64_t eh3 = enc_n(), ph3 = patch_n();
            g_htab_snap_gen++;   // an htab eviction since the block was encoded: patch must bail (scope gate) and slow re-encode
            BIND_UBO13Q(3, hu1);
            CHECK(encode_args((id<MTLCommandEncoder>)en14, vht, 2, 0), "13Q vht after snap-gen bump");
            CHECK(enc_n() == eh3 + 1 && patch_n() == ph3, "htab snap-gen bump bails the patch to slow cleanly (Wave 13Q)");
            CHECK(SLOT13Q(vht, 1) == ht1 && SLOT13Q(vht, 2) == hs1, "slow re-encode restamps the original tables (Wave 13Q)");
            enc_c_end(en14);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13Q htab submission completed"); mtl_drain();
            // UBOP: a compute-style UBO-pointer slot re-resolves from S.ubo[reg] (slow's shared SBUFP branch)
            {
                NvShader *vub = [NvShader new]; vub->stage = 2; vub->fn = [lib8 newFunctionWithName:@"vu"]; vub->rf.nb = 2;
                snprintf(vub->key, sizeof vub->key, "72000000000000f0_uq");
                vub->ae = [vub->fn newArgumentEncoderWithBufferIndex:0]; vub->arg_len = vub->ae.encodedLength;
                vub->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
                vub->rf.b[1] = (nvn_rbind){.kind = NVN_RB_UBOP, .reg = 4, .aid = 1};
                id<MTLComputePipelineState> pvu = [g_dev newComputePipelineStateWithFunction:vub->fn error:&e];
                NvShader *vubs = [NvShader new]; vubs->stage = 2; vubs->fn = vub->fn; vubs->rf.nb = 2;   // fresh-slow twin
                snprintf(vubs->key, sizeof vubs->key, "72000000000000f0_us");
                vubs->ae = [vubs->fn newArgumentEncoderWithBufferIndex:0]; vubs->arg_len = vubs->ae.encodedLength;
                vubs->rf.b[0] = vub->rf.b[0]; vubs->rf.b[1] = vub->rf.b[1];
                CHECK(pvu != nil, "13Q ubop pipeline");
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en15 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); BIND_UBO13Q(4, ubA);
                #define RUN15(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en15, sh, 2, 0), #sh " encoded"); enc_c_pso(en15, ps); enc_c_dispatch(en15, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en15 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t eu0 = enc_n(), pu0 = patch_n();
                RUN15(vub, pvu);   // slow over ubA: x = 777
                CHECK(enc_n() == eu0 + 1 && patch_n() == pu0, "13Q UBOP first encode is slow");
                uint64_t ubslotA = SLOT13Q(vub, 1);
                uint64_t eu1 = enc_n(), pu1 = patch_n();
                BIND_UBO13Q(4, ubB);
                RUN15(vub, pvu);   // patched over ubB: x = 888
                CHECK(enc_n() == eu1 && patch_n() == pu1 + 1, "UBOP UBO rebind patches, not slow (Wave 13Q dirty_ncb)");
                CHECK(SLOT13Q(vub, 1) != ubslotA, "patched UBOP slot moves to the new buffer (Wave 13Q)");
                uint64_t eu2 = enc_n();
                CHECK(encode_args((id<MTLCommandEncoder>)en15, vubs, 2, 0), "13Q UBOP fresh-slow twin encoded");
                CHECK(enc_n() == eu2 + 1 && SLOT13Q(vubs, 1) == SLOT13Q(vub, 1), "patched UBOP address identical to fresh slow (Wave 13Q)");
                enc_c_end(en15);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13Q ubop submission completed"); mtl_drain();
                CHECK(x[0] == 888, "patched UBOP slot reads the new UBO buffer at the GPU (Wave 13Q)");
                #undef RUN15
            }
            // Wave 13R border (Case A): bmask/bk depend only on sampler bindings, so a dirty separate TEX
            // slot patches cleanly with rf.border set (was patch_bail bord, 50-67k/300f); ab_bmask stamps 0.
            {
                id<MTLLibrary> lib9 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                    "struct ArgsBD { device uint *p [[id(0)]]; texture2d<float> tex [[id(1)]]; constant uint *bd [[id(2)]]; };\n"
                    "kernel void vbd(constant ArgsBD &a [[buffer(0)]]) { a.p[0] = (uint)(a.tex.read(uint2(0,0)).x * 255.0f + 0.5f) + a.bd[0]; }\n" options:nil error:&error];
                CHECK(lib9 != nil, "synthetic 13R border shader compiles");
                NvShader *vbd = [NvShader new]; vbd->stage = 2; vbd->fn = [lib9 newFunctionWithName:@"vbd"]; vbd->rf.nb = 3; vbd->rf.border = 3;
                snprintf(vbd->key, sizeof vbd->key, "72000000000000f0_bd");
                vbd->ae = [vbd->fn newArgumentEncoderWithBufferIndex:0]; vbd->arg_len = vbd->ae.encodedLength;
                vbd->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
                vbd->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
                vbd->rf.b[2] = (nvn_rbind){.kind = NVN_RB_BORDER, .aid = 2};
                id<MTLComputePipelineState> pvbd = [g_dev newComputePipelineStateWithFunction:vbd->fn error:&e];
                CHECK(pvbd != nil, "13R border pipeline");
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en16 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); bind_tex_slot0(201);
                #define RUN16(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en16, sh, 2, 0), #sh " encoded"); enc_c_pso(en16, ps); enc_c_dispatch(en16, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en16 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t eb0 = enc_n(), pb0 = patch_n();
                RUN16(vbd, pvbd);   // slow: x = 10 + 0 (zero border bank)
                CHECK(enc_n() == eb0 + 1, "13R border first encode is slow");
                CHECK(vbd->ab_bmask == 0, "slow stamps ab_bmask 0 with no border twin active (Wave 13R)");
                uint64_t eb1 = enc_n(), pb1 = patch_n();
                bind_tex_slot0(202);
                RUN16(vbd, pvbd);   // dirty TEX: patches (no bord bail, Case A), x = 30
                CHECK(enc_n() == eb1 && patch_n() == pb1 + 1, "border shader patches on dirty TEX with bmask==0 (Wave 13R Case A, was bail bord)");
                CHECK(vbd->ab_bmask == 0, "patched border block preserved, ab_bmask still 0 (Wave 13R)");
                enc_c_end(en16);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13R border submission completed"); mtl_drain();
                CHECK(x[0] == 30, "patched border shader reads the new texture + zero border bank at the GPU (Wave 13R)");
                #undef RUN16
            }
            // Wave 13S: TEXU (single + array) UBO rebinds patch in encode_args_patch (was 100% of noncb,
            // 30-81k/300f); patched slots must equal a fresh slow encode and read the new texture.
            {
                id<MTLLibrary> lib10 = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
                    "struct ArgsTU { device uint *p [[id(0)]]; texture2d<float> tex [[id(1)]]; };\n"
                    "kernel void vtu(constant ArgsTU &a [[buffer(0)]]) { a.p[0] = (uint)(a.tex.read(uint2(0,0)).x * 255.0f + 0.5f); }\n"
                    "struct ArgsTUA { device uint *p [[id(0)]]; array<texture2d<float>, 2> tex [[id(1)]]; };\n"
                    "kernel void vtua(constant ArgsTUA &a [[buffer(0)]]) { a.p[0] = (uint)(a.tex[0].read(uint2(0,0)).x * 255.0f + 0.5f); }\n" options:nil error:&error];
                CHECK(lib10 != nil, "synthetic 13S texu shaders compile");
                NvShader *vtu = [NvShader new]; vtu->stage = 2; vtu->fn = [lib10 newFunctionWithName:@"vtu"]; vtu->rf.nb = 2;
                snprintf(vtu->key, sizeof vtu->key, "72000000000000f0_tu");
                vtu->ae = [vtu->fn newArgumentEncoderWithBufferIndex:0]; vtu->arg_len = vtu->ae.encodedLength;
                vtu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
                vtu->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 3, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
                id<MTLComputePipelineState> ptu = [g_dev newComputePipelineStateWithFunction:vtu->fn error:&e];
                NvShader *vtus = [NvShader new]; vtus->stage = 2; vtus->fn = vtu->fn; vtus->rf.nb = 2;
                snprintf(vtus->key, sizeof vtus->key, "72000000000000f0_ts");
                vtus->ae = [vtus->fn newArgumentEncoderWithBufferIndex:0]; vtus->arg_len = vtus->ae.encodedLength;
                vtus->rf.b[0] = vtu->rf.b[0]; vtus->rf.b[1] = vtu->rf.b[1];
                NvShader *vtua = [NvShader new]; vtua->stage = 2; vtua->fn = [lib10 newFunctionWithName:@"vtua"]; vtua->rf.nb = 2;
                snprintf(vtua->key, sizeof vtua->key, "72000000000000f0_ta");
                vtua->ae = [vtua->fn newArgumentEncoderWithBufferIndex:0]; vtua->arg_len = vtua->ae.encodedLength;
                vtua->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
                vtua->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 3, .aid = 1, .n = 2, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
                id<MTLComputePipelineState> ptua = [g_dev newComputePipelineStateWithFunction:vtua->fn error:&e];
                CHECK(ptu != nil && ptua != nil, "13S texu pipelines");
                hu1[0] = 201; hu1[1] = 202; hu2[0] = 202; hu2[1] = 201;
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en17 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); BIND_UBO13Q(3, hu1);
                #define RUN17(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en17, sh, 2, 0), #sh " encoded"); enc_c_pso(en17, ps); enc_c_dispatch(en17, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en17 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t et0 = enc_n(), pt0 = patch_n();
                RUN17(vtu, ptu);   // slow single TEXU over 201: x = 10
                CHECK(enc_n() == et0 + 1, "13S TEXU single first encode is slow");
                uint64_t et1 = enc_n(), pt1 = patch_n();
                BIND_UBO13Q(3, hu2);
                RUN17(vtu, ptu);   // patched over 202: x = 30
                CHECK(enc_n() == et1 && patch_n() == pt1 + 1, "TEXU single UBO rebind patches, not slow (Wave 13S)");
                uint64_t et2 = enc_n();
                CHECK(encode_args((id<MTLCommandEncoder>)en17, vtus, 2, 0), "13S TEXU fresh-slow twin encoded");
                CHECK(enc_n() == et2 + 1 && SLOT13Q(vtus, 1) == SLOT13Q(vtu, 1), "patched TEXU slot identical to fresh slow (Wave 13S)");
                enc_c_end(en17);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13S texu submission completed"); mtl_drain();
                CHECK(x[0] == 30, "patched TEXU reads the new texture at the GPU (Wave 13S single)");
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en18 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); BIND_UBO13Q(3, hu1);
                #define RUN18(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en18, sh, 2, 0), #sh " encoded"); enc_c_pso(en18, ps); enc_c_dispatch(en18, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en18 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t ea0 = enc_n(), pa0 = patch_n();
                RUN18(vtua, ptua);   // slow array over [201,202]: element 0 reads 10
                CHECK(enc_n() == ea0 + 1, "13S TEXU array first encode is slow");
                uint64_t ea1 = enc_n(), pa1 = patch_n();
                BIND_UBO13Q(3, hu2);
                RUN18(vtua, ptua);   // patched over [202,201]: element 0 reads 30
                CHECK(enc_n() == ea1 && patch_n() == pa1 + 1, "TEXU array UBO rebind patches, not slow (Wave 13S)");
                enc_c_end(en18);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13S texu-array submission completed"); mtl_drain();
                CHECK(x[0] == 30, "patched TEXU array element 0 reads the new texture at the GPU (Wave 13S array)");
                #undef RUN17
                #undef RUN18
            }
            // Wave 13S rgen: an unrelated live-serial bump revalidates zero-copy (same block, reuse);
            // a live replacement of the bound texture's object patches a fresh slice with the new RID.
            {
                x[0] = 0;
                mtl_sub_begin(); state_reset();
                id<MTL4ComputeCommandEncoder> en19 = enc_c_begin(); args_dirty_all();
                bind_ssbo(x); bind_ubo(u1); bind_tex_slot0(201);
                #define RUN19(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en19, sh, 2, 0), #sh " encoded"); enc_c_pso(en19, ps); enc_c_dispatch(en19, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en19 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
                uint64_t er0 = enc_n();
                RUN19(vt, pve);   // slow: x = 10 + 1
                CHECK(enc_n() == er0 + 1, "13S rgen baseline encode is slow");
                uint64_t er1 = enc_n(), pr1 = patch_n(), rr1 = reuse_n();
                atomic_fetch_add(&g_ser_live_gen, 1); args_sync_dirty();   // an unrelated finalize elsewhere
                RUN19(vt, pve);
                CHECK(enc_n() == er1 && patch_n() == pr1 && reuse_n() == rr1 + 1, "ser-only bump revalidates zero-copy: same block reused, no slow, no slice (Wave 13S)");
                CHECK(vt->ab_rgen_ser == g_args_rgen_ser_gen, "revalidation restamps ab_rgen_ser (Wave 13S)");
                uint64_t ser201 = g_treg[201].t.serial; id old201 = tex_get(ser201);
                tex_t trepl; id<MTLTexture> replobj = m13_texture(&trepl, 99);
                CHECK(replobj != nil && old201 != nil, "13S replacement texture made");
                serial_put(ser201, replobj); args_sync_dirty();   // live replacement, reg arm untouched
                uint64_t er2 = enc_n(), pr2 = patch_n();
                RUN19(vt, pve);
                CHECK(enc_n() == er2 && patch_n() == pr2 + 1, "live RID replacement falls through to a patched slice (Wave 13S)");
                serial_put(ser201, old201); args_sync_dirty();   // restore 201 for the blocks below
                enc_c_end(en19);
                CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "13S rgen submission completed"); mtl_drain();
                CHECK(x[0] == 100, "patched slice reads the replacement texture at the GPU (Wave 13S: 99 + cbuf 1)");
                #undef RUN19
            }
            #undef BIND_UBO13Q
            #undef SLOT13Q
        }
        // Wave 13N: a separate-texture slot (reg 128+) patches per-slot (was texhi-blocked), and a TEXU
        // shader patches on an SSBO-only change (the UBO-handle kinds no longer bail unconditionally).
        {
            NvShader *vts = [NvShader new]; vts->stage = 2; vts->fn = [lib5 newFunctionWithName:@"ve"]; vts->rf.nb = 3;
            snprintf(vts->key, sizeof vts->key, "72000000000000f2_s");
            vts->ae = [vts->fn newArgumentEncoderWithBufferIndex:0]; vts->arg_len = vts->ae.encodedLength;
            vts->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vts->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = NVN_SEPTEX_SLOT0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
            vts->rf.b[2] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 2};
            id<MTLComputePipelineState> pve2 = [g_dev newComputePipelineStateWithFunction:vts->fn error:&e];
            CHECK(pve2 != nil, "separate-slot pipeline");
            x[0] = 0;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en9 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); bind_ubo(u1);
            p_bind_handles hs = {.stage = 2, .first = NVN_SEPTEX_SLOT0, .n = 1}; hs.h[0] = 201; state_op(OP_BIND_TEX, &hs);
            uint64_t es0 = enc_n(), ps0 = patch_n();
            #define RUN9(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en9, sh, 2, 0), #sh " encoded"); enc_c_pso(en9, ps); enc_c_dispatch(en9, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                     [en9 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
            RUN9(vts, pve2);   // slow: x = 10 + 1
            CHECK(enc_n() == es0 + 1, "first separate-slot encode is slow (Wave 13N)");
            hs.h[0] = 202; state_op(OP_BIND_TEX, &hs);
            RUN9(vts, pve2);   // patch slot 128: x = 30 + 1
            CHECK(enc_n() == es0 + 1 && patch_n() == ps0 + 1, "separate-slot (reg>=128) rebind patches (Wave 13N)");
            enc_c_end(en9);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "separate-slot submission completed"); mtl_drain();
            CHECK(x[0] == 31, "patched separate slot read at the GPU (Wave 13N)");
            #undef RUN9
        }
        {
            NvShader *vu = [NvShader new]; vu->stage = 2; vu->fn = [lib5 newFunctionWithName:@"ve"]; vu->rf.nb = 3;
            snprintf(vu->key, sizeof vu->key, "72000000000000f1_u");
            vu->ae = [vu->fn newArgumentEncoderWithBufferIndex:0]; vu->arg_len = vu->ae.encodedLength;
            vu->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 1, .reg = 0, .aid = 0};
            vu->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXU, .reg = 0, .off = 0, .aid = 1, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
            vu->rf.b[2] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 2};
            id<MTLComputePipelineState> pvu = [g_dev newComputePipelineStateWithFunction:vu->fn error:&e];
            CHECK(pvu != nil, "TEXU pipeline");
            x[0] = 0; y[0] = 0;
            mtl_sub_begin(); state_reset();
            id<MTL4ComputeCommandEncoder> en10 = enc_c_begin(); args_dirty_all();
            bind_ssbo(x); bind_ubo(u1);
            uint64_t eu0 = enc_n(), pu0 = patch_n();
            #define RUN10(sh, ps) do { CHECK(encode_args((id<MTLCommandEncoder>)en10, sh, 2, 0), #sh " encoded"); enc_c_pso(en10, ps); enc_c_dispatch(en10, MTLSizeMake(1,1,1), MTLSizeMake(1,1,1)); \
                                      [en10 barrierAfterEncoderStages:MTLStageDispatch beforeEncoderStages:MTLStageDispatch visibilityOptions:MTL4VisibilityOptionDevice]; } while (0)
            RUN10(vu, pvu);   // slow (the UBO word names no registered texture: dummy)
            CHECK(enc_n() == eu0 + 1, "first TEXU encode is slow (Wave 13N)");
            bind_ssbo(y);   // SSBO-only change: the TEXU slot copies unchanged under args_noncb_clean
            RUN10(vu, pvu);
            CHECK(enc_n() == eu0 + 1 && patch_n() == pu0 + 1, "SSBO-only change patches a TEXU shader (Wave 13N)");
            enc_c_end(en10);
            CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "TEXU patch submission completed"); mtl_drain();
            CHECK(y[0] == 1, "patched SSBO slot read at the GPU with the copied TEXU slot (Wave 13N)");
            #undef RUN10
        }
        mtl_reg_tex(201, NULL, NULL); mtl_reg_tex(202, NULL, NULL);
        // ab_tex_hi / ab_has_rid builds. Wave 13N: slots 0..NTEX-1 tracked (UE separate binds at 128+ no longer
        // trip texhi); only reg >= NTEX and unmappable TEXA ranges keep it (thi_why names the cause).
        {
            NvShader *kh = [NvShader new]; kh->rf.nb = 2;
            kh->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 70, .aid = 0, .dtt = MTLTextureType2D};
            kh->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXD, .reg = 0, .n = 4, .aid = 1, .dtt = MTLTextureType2D};
            args_kind_mask_build(kh);
            CHECK(kh->ab_tex_hi == 0 && kh->ab_has_rid == 1, "TEX reg 70 / TEXD range build no texhi (Wave 13N)");
            CHECK((kh->ab_tex_mask[1] >> 6 & 1ull) && (kh->ab_tex_mask[0] & 0xfull) == 0xfull && (kh->ab_tex_mask[2] & 0xfull) == 0xfull, "TEX slot 70 + TEXD combined/separate ranges tracked (Wave 13N)");
            NvShader *ksep = [NvShader new]; ksep->rf.nb = 1;
            ksep->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = NVN_SEPTEX_SLOT0 + 12, .aid = 0, .dtt = MTLTextureType2D};
            args_kind_mask_build(ksep);
            CHECK(ksep->ab_tex_hi == 0 && (ksep->ab_tex_mask[2] >> 12 & 1ull), "separate slot 128+ tracked per-slot, no texhi (Wave 13N)");
            NvShader *khi2 = [NvShader new]; khi2->rf.nb = 1;
            khi2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = NTEX + 44, .aid = 0, .dtt = MTLTextureType2D};
            args_kind_mask_build(khi2);
            CHECK(khi2->ab_tex_hi == 1 && khi2->ab_tex_hi_why == 0, "reg >= NTEX keeps texhi, thi_why reghi (Wave 13N)");
            NvShader *kta = [NvShader new]; kta->rf.nb = 1;
            kta->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXA, .off = DMSH_C2_TEX + 2 * DMSH_C2_ROW, .n = 3, .aid = 0, .dtt = MTLTextureType2D};
            args_kind_mask_build(kta);
            CHECK(kta->ab_tex_hi == 0 && (kta->ab_tex_mask[0] & 0x1cull) == 0x1cull, "TEXA over the tex table tracks slots 2..4 (Wave 13N)");
            NvShader *kta2 = [NvShader new]; kta2->rf.nb = 1;
            kta2->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXA, .off = DMSH_C2_SAMP, .n = 2, .aid = 0, .dtt = MTLTextureType2D};
            args_kind_mask_build(kta2);
            CHECK(kta2->ab_tex_hi == 1 && kta2->ab_tex_hi_why == 2, "TEXA outside the tex tables keeps texhi, thi_why texa (Wave 13N)");
            NvShader *ksd = [NvShader new]; ksd->rf.nb = 1;
            ksd->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SAMPD, .reg = 0, .n = 4, .aid = 0};
            args_kind_mask_build(ksd);
            CHECK(ksd->ab_tex_hi == 0 && ksd->ab_kind_mask == ((1u << 0) | (1u << 1)) && (ksd->ab_tex_mask[0] & 0xfull) == 0xfull, "SAMPD tracks tex slots 0..3 + sampler kind (Wave 13N)");
            NvShader *kp = [NvShader new]; kp->rf.nb = 2;
            kp->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
            kp->rf.b[1] = (nvn_rbind){.kind = NVN_RB_TEXP, .reg = 0, .aid = 1, .dtt = MTLTextureType2D};
            args_kind_mask_build(kp);
            CHECK(kp->ab_has_rid == 0 && kp->ab_kind_mask == 0, "pool-only shader encodes no RID (Wave 13M)");
        }
        // rgen split: a ser-only change keeps non-RID shaders current (no ggen bump) and drops RID shaders;
        // a pool change generically dirties both.
        {
            args_sync_dirty();
            NvShader *kr = [NvShader new]; kr->rf.nb = 2;
            kr->rf.b[0] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 0};
            kr->rf.b[1] = (nvn_rbind){.kind = NVN_RB_SBUFP, .reg = 0, .aid = 1};
            NvShader *kt = [NvShader new]; kt->rf.nb = 1;
            kt->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEX, .reg = 3, .aid = 0, .dtt = MTLTextureType2D};
            args_kind_mask_build(kr); args_kind_mask_build(kt);
            CHECK(kr->ab_has_rid == 0 && kt->ab_has_rid == 1, "RID classification built (Wave 13M)");
            kgen_snap(kr, 2); kgen_snap(kt, 2);
            uint64_t gg = g_args_ggen[2];
            own_note(424242); args_sync_dirty();   // plain g_ser_gen (a brand-new serial's note): the live generation is unmoved (Wave 13N)
            CHECK(g_args_ggen[2] == gg && args_gen_ok(kr, 2) && args_gen_ok(kt, 2), "plain ser change keeps even a RID shader current (Wave 13N)");
            atomic_fetch_add(&g_ser_live_gen, 1); args_sync_dirty();
            CHECK(g_args_ggen[2] == gg && args_gen_ok(kr, 2), "live-ser-only change keeps a non-RID shader current, ggen untouched (Wave 13M)");
            CHECK(!args_gen_ok(kt, 2) && args_gen_why(kt, 2) == 6, "live-ser change drops a RID shader as rgen (Wave 13M/N)");
            kgen_snap(kt, 2);
            atomic_fetch_add(&g_pool_gen, 1); args_sync_dirty();
            CHECK(g_args_ggen[2] != gg && !args_gen_ok(kr, 2) && args_gen_why(kr, 2) == 0, "pool change generically dirties every shader (Wave 13M)");
        }
    }
    // Wave 13N: cross-pass scope - within one submission a non-rw, non-fb block reuses (fast) in a later
    // pass and patches on a UBO change; compute (stage 5) ignores the pass serial; an rw shader or an
    // active feedback substitution still re-encodes across passes.
    {
        NvShader *xr = [NvShader new]; xr->stage = 2; xr->fn = [lib newFunctionWithName:@"va"]; xr->rf.nb = 2;
        snprintf(xr->key, sizeof xr->key, "72000000000000e1_x");
        xr->ae = [xr->fn newArgumentEncoderWithBufferIndex:0]; xr->arg_len = xr->ae.encodedLength;
        xr->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 0, .reg = 0, .aid = 0};
        xr->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
        args_kind_mask_build(xr);
        CHECK(!xr->ab_has_rw, "read-only SSBO shader builds ab_has_rw = 0 (Wave 13N)");
        x[0] = 0;
        mtl_sub_begin(); state_reset();
        g_draw_seq = 1;   // draws happened (g_fb_pool_seq = 0 names no current draw's fb pool); production advances it per draw
        id<MTL4ComputeCommandEncoder> en11 = enc_c_begin(); args_dirty_all();
        bind_ssbo(x); bind_ubo(u1);
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xr, 2, 0), "xr first encode");
        uint64_t ex0 = enc_n(), rx0 = reuse_n(), px0 = patch_n();
        g_pass.serial++;   // a new pass of the same submission (rp_begin_ex no longer dirties)
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xr, 2, 0), "xr cross-pass encode");
        CHECK(enc_n() == ex0 && reuse_n() == rx0 + 1 && patch_n() == px0, "cross-pass same-submission reuse (Wave 13N)");
        bind_ubo(u2);
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xr, 2, 0), "xr cross-pass UBO encode");
        CHECK(enc_n() == ex0 && patch_n() == px0 + 1, "cross-pass UBO change patches (Wave 13N)");
        // compute stage 5: the pass serial is not part of its scope at all
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xr, 5, 0), "xr stage-5 first encode");
        uint64_t ex5 = enc_n(), rx5 = reuse_n();
        g_pass.serial++;
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xr, 5, 0), "xr stage-5 cross-pass encode");
        CHECK(enc_n() == ex5 && reuse_n() == rx5 + 1, "compute reuse ignores the pass serial (Wave 13N)");
        // a writable-SSBO shader does not reuse across passes
        NvShader *xrw = shader(lib, @"va");
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xrw, 2, 0), "xrw first encode");
        args_kind_mask_build(xrw);
        CHECK(xrw->ab_has_rw == 1, "writable SSBO shader builds ab_has_rw = 1 (Wave 13N)");
        uint64_t erw = enc_n(), rrw = reuse_n(), prw = patch_n();
        g_pass.serial++;
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xrw, 2, 0), "xrw cross-pass encode");
        CHECK(reuse_n() == rrw && (enc_n() == erw + 1 || patch_n() == prw + 1), "rw shader re-encodes across passes (Wave 13N)");
        // active feedback substitution blocks cross-pass reuse
        NvShader *xf = [NvShader new]; xf->stage = 2; xf->fn = [lib newFunctionWithName:@"va"]; xf->rf.nb = 2;
        snprintf(xf->key, sizeof xf->key, "72000000000000e0_f");
        xf->ae = [xf->fn newArgumentEncoderWithBufferIndex:0]; xf->arg_len = xf->ae.encodedLength;
        xf->rf.b[0] = (nvn_rbind){.kind = NVN_RB_SBUFP, .rw = 0, .reg = 0, .aid = 0};
        xf->rf.b[1] = (nvn_rbind){.kind = NVN_RB_CBUF, .reg = 0, .aid = 1};
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xf, 2, 0), "xf first encode");
        uint64_t exf = enc_n(), rxf = reuse_n();
        g_pass.serial++;
        g_fb_n = 1;   // feedback substitution active for this draw (fb_prepare's own dirty is covered by t_geometry)
        CHECK(encode_args((id<MTLCommandEncoder>)en11, xf, 2, 0), "xf encode under feedback");
        CHECK(enc_n() == exf + 1 && reuse_n() == rxf, "feedback-active cross-pass reuse blocked (Wave 13N)");
        g_fb_n = 0;
        enc_c_end(en11);
        CHECK(mtl_wait(mtl_sub_commit(), 5000000000ull), "cross-pass submission completed"); mtl_drain();
    }
    // Wave 13Q: queue_program_preserve snapshots bound prog_t structs into the queue and repoints the
    // bindings at the identical shaders - it must not dirty GG_PROG (was 110-128k ggen misses/300f).
    {
        mtl_queue_activate(780777);
        prog_t pp = {.magic = MAGIC('P', 'R', 'O', 'G'), .nstage = 1, .serial = nvn_new_serial()};
        NvProg *po = [NvProg new]; serial_put(pp.serial, po);
        S.bst[0] = &pp; S.bst[1] = S.bst[2] = S.bst[3] = S.bst[4] = NULL; S.cprog = NULL; S.rprog = NULL;
        uint64_t gg0[NVN_RESOURCE_STAGES]; for (int st = 0; st < NVN_RESOURCE_STAGES; st++) gg0[st] = g_args_ggen[st];
        queue_program_preserve();
        int gg_same = 1; for (int st = 0; st < NVN_RESOURCE_STAGES; st++) gg_same &= g_args_ggen[st] == gg0[st];
        CHECK(gg_same, "queue_program_preserve preserves g_args_ggen on every stage (Wave 13Q)");
        CHECK(S.bst[0] && S.bst[0] != &pp && S.bst[0]->serial == pp.serial, "preserve repoints bst at the queue-owned copy of the same serial (Wave 13Q)");
        mtl_queue_forget(780777);
    }
    // Wave 13R: the geo_run_walk/geo_draw_compute restore pattern (args_snap_save before the walk,
    // args_snap_restore + state_restore_caches_nodirty after) leaves every stage generation as it was,
    // while the nodirty cache resets (cbsize) still happen - was a GG_PROG dirty on both sites (600/300f).
    {
        args_dirty_all();
        uint64_t gg13[NVN_RESOURCE_STAGES]; for (int st = 0; st < NVN_RESOURCE_STAGES; st++) gg13[st] = g_args_ggen[st];
        uint64_t cg13 = g_cbsize_gen[2];
        args_snap_t sn13; args_snap_save(&sn13);
        args_dirty_all_tag(GG_PROG); bind_ubo(u2);   // the walk's dirties (generic + a UBO bind)
        args_snap_restore(&sn13); state_restore_caches_nodirty();
        int gg_same13 = 1; for (int st = 0; st < NVN_RESOURCE_STAGES; st++) gg_same13 &= g_args_ggen[st] == gg13[st];
        CHECK(gg_same13, "snap-restore leaves all stage ggens as before the walk (Wave 13R geo restore pattern)");
        CHECK(g_cbsize_gen[2] != cg13, "nodirty restore still resets the cbsize cache (Wave 13R)");
    }
    printf("t_args_gen: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
