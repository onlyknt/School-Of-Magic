// Compute dispatches ordered by the game's own barriers (nvn_mtl.m dispatch_enc_cs, the default): a barrier where the game issued one, where a copy's
// range meets the dispatch's, and between a dispatch whose reach is no range and the copies on either side of it; none between dispatches the game did not order. Run in both modes
// (DM_NVN_DISPATCH_BARRIER=full / game) and with DM_NVN_DISPATCH_RANGELESS=0 / 1 (a dispatch with no range in the full order on both sides, or by the game's barriers; the profile key
// dispatch_rangeless sets the default): the results are the same, the barriers differ.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)
#define EXPECT(label, want, got) do { checks++; long long w_ = (long long)(want), g_ = (long long)(got); if (w_ != g_) { failed++; fprintf(stderr, "FAIL: %s: expected %lld, got %lld\n", label, w_, g_); } } while (0)
enum { N = 64 };
static NvShader *kernel(id<MTLLibrary> lib, NSString *name) {
    NvShader *cs = [NvShader new]; cs->stage = 5; cs->fn = [lib newFunctionWithName:name]; cs->ae = [cs->fn newArgumentEncoderWithBufferIndex:0];
    cs->rf.tg[0] = cs->rf.tg[1] = cs->rf.tg[2] = 1; cs->rf.nb = 2; cs->rf.drv_read[0] = 1;
    cs->rf.b[0] = (nvn_rbind){.kind=NVN_RB_SBUFP, .rw=1, .reg=0, .aid=0};
    cs->rf.b[1] = (nvn_rbind){.kind=NVN_RB_DRV0, .aid=1};
    return cs;
}
static void begin(void) { mtl_sub_begin(); state_reset(); memset(&R, 0, sizeof R); }
static void end(const char *what) { uint64_t fence = mtl_sub_commit(); CHECK(mtl_wait(fence, 5000000000ull), what); mtl_drain(); CHECK(!mtl_last_commit_error(), "no GPU error"); }

int main(void) { @autoreleasepool {
    mtl_init();
    int game = dbar_game();
    NSError *error = nil;
    id<MTLLibrary> lib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
        "struct Args { device uint *buf [[id(0)]]; constant uint *c0 [[id(1)]]; };\n"
        "struct TexArgs { texture2d<float> tx [[id(0)]]; sampler sm [[id(1)]]; constant uint *push [[id(2)]]; };\n"
        "kernel void chain(constant Args &a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { if (!any(p != uint3(0))) a.buf[0] = a.buf[0] * 3u + 1u; }\n"
        "kernel void slot(constant Args &a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { if (!any(p != uint32_t(0))) a.buf[0] = a.buf[1] + 1u; }\n"
        "kernel void tex_samp_push(constant TexArgs &a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { if (!any(p != uint3(0))) { (void)a.tx.sample(a.sm, float2(0.5f)); (void)a.push[0]; } }\n" options:nil error:&error];
    CHECK(lib != nil, "synthetic compute shaders compile"); if (!lib) return 1;
    prog_t pc = {.serial=970001}, ps = {.serial=970002};
    NvProg *chain = [NvProg new], *slot = [NvProg new]; chain->sh[5] = kernel(lib, @"chain"); slot->sh[5] = kernel(lib, @"slot");
    serial_put(pc.serial, chain); serial_put(ps.serial, slot);
    size_t page = (size_t)getpagesize(), size = 4 * page;
    uint8_t *mem = NULL, *commands = NULL;
    if (posix_memalign((void **)&mem, page, size) || posix_memalign((void **)&commands, page, size)) return 1;
    memset(mem, 0, size); memset(commands, 0, size); mtl_pool_add(mem, size); mtl_pool_add(commands, size);
    uint32_t *word = (uint32_t *)mem;
    p_dispatch one = {.x=1, .y=1, .z=1};
    size_t used = 0;
    #define EMIT(OP, X) do { size_t z = (8 + sizeof(X) + 7) & ~7ull; op_hdr h = {OP, (uint32_t)z}; memcpy(commands + used, &h, 8); memcpy(commands + used + 8, &(X), sizeof(X)); used += z; } while (0)
    #define RUN() do { op_hdr e_ = {OP_END, 8}; memcpy(commands + used, &e_, 8); mtl_exec(commands); used = 0; } while (0)

    // 1. A chain on one word, each dispatch behind the game's barrier: the sequential result in both modes
    { word[0] = 5; uint32_t want = 5; for (int i = 0; i < N; i++) want = want * 3u + 1u;
      int32_t bits = NVN_BARRIER_ORDER_PRIMITIVES_BIT;
      for (int i = 0; i < N; i++) { if (i) EMIT(OP_BARRIER, bits); EMIT(OP_DISPATCH, one); }
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=64};
      uint64_t b0 = mtl_blit_barriers(), g0 = g_dbar_game; RUN();
      EXPECT("a barrier before every dispatch the game ordered", N - 1, mtl_blit_barriers() - b0);
      if (game) EXPECT("counted as the game's own", N - 1, g_dbar_game - g0);
      end("the chain completes"); EXPECT("the chain runs in order", want, word[0]); }

    // 2. Dispatches into slots of their own, no game barrier: none in game mode, one each in full mode
    { for (int i = 0; i < N; i++) { word[16 * i] = 0; word[16 * i + 1] = (uint32_t)i; }
      begin(); S.cprog = &ps; uint64_t b0 = mtl_blit_barriers(), f0 = g_dbar_free;
      for (int i = 0; i < N; i++) { S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)(mem + 64 * i), .size=64}; dispatch(&one); }
      EXPECT("barriers between dispatches the game did not order", game ? 0 : N - 1, mtl_blit_barriers() - b0);
      if (game) EXPECT("counted as none", N, g_dbar_free - f0);
      end("the slots complete"); int ok = 1; for (int i = 0; i < N; i++) ok &= word[16 * i] == (uint32_t)i + 1;
      CHECK(ok, "every slot's dispatch ran"); }

    // 3. A fill, then a dispatch that reads it: ordered by the copy's range in both modes
    { word[0] = 0;
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=64};
      uint64_t b0 = mtl_blit_barriers(), c0 = g_dbar_copy;
      mtl_sub_fill((uint64_t)mem, 4, 7); dispatch(&one);
      EXPECT("a barrier between a fill and the dispatch that reads it", 1, mtl_blit_barriers() - b0);
      if (game) EXPECT("counted as a copy's range", 1, g_dbar_copy - c0);
      end("the fill and its dispatch complete"); EXPECT("the dispatch sees the fill", 7 * 3 + 1, word[0]); }

    // 4. A dispatch, then a copy of what it wrote: the copy is ordered after it in both modes
    { word[0] = 2; word[512] = 0;
      struct { uint64_t source, destination, bytes; } copy = {(uint64_t)mem, (uint64_t)(mem + 2048), 4};
      EMIT(OP_DISPATCH, one); EMIT(OP_COPY_B2B, copy);
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=64};
      uint64_t b0 = mtl_blit_barriers(); RUN();
      EXPECT("a barrier between a dispatch and the copy that reads what it wrote", 1, mtl_blit_barriers() - b0);
      end("the dispatch and its copy complete"); EXPECT("the copy sees the dispatch", 2 * 3 + 1, word[512]); }

    // 5. A binding whose reach is no range (no size). With the game's barriers between them, a chain runs in order in every mode; the full order (full mode, or
    // DM_NVN_DISPATCH_RANGELESS=0) puts a barrier between each, dispatch_enc_cs only where the game asked
    int unk = game && dbar_unknown_game();
    { word[0] = 1; int32_t bits = NVN_BARRIER_ORDER_PRIMITIVES_BIT;
      EMIT(OP_DISPATCH, one); EMIT(OP_BARRIER, bits); EMIT(OP_DISPATCH, one); EMIT(OP_BARRIER, bits); EMIT(OP_DISPATCH, one);
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=0};
      uint64_t b0 = mtl_blit_barriers(); RUN();
      EXPECT("a barrier before each rangeless dispatch the game ordered", 2, mtl_blit_barriers() - b0);
      end("the rangeless chain completes"); EXPECT("the chain runs in order", ((1 * 3 + 1) * 3 + 1) * 3 + 1, word[0]); }

    // 6. Rangeless dispatches into slots of their own, with no game barrier, then a dispatch with a range: none between them unless in the full order
    { for (int i = 0; i < 8; i++) { word[16 * i] = 0; word[16 * i + 1] = (uint32_t)i; }
      begin(); S.cprog = &ps; uint64_t b0 = mtl_blit_barriers(), f0 = g_dbar_ufree;
      for (int i = 0; i < 8; i++) { S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)(mem + 64 * i), .size=i < 7 ? 0 : 64}; dispatch(&one); }
      EXPECT("barriers between rangeless dispatches the game did not order", unk ? 0 : 7, mtl_blit_barriers() - b0);
      if (unk) EXPECT("counted as none", 7, g_dbar_ufree - f0);
      end("the rangeless slots complete"); int ok = 1; for (int i = 0; i < 8; i++) ok &= word[16 * i] == (uint32_t)i + 1;
      CHECK(ok, "every rangeless slot's dispatch ran"); }

    // 7. A fill, then a rangeless dispatch that reads it, then a copy of what it wrote: both ordered in every mode
    { word[0] = 0; word[512] = 0;
      struct { uint64_t source, destination, bytes; } copy = {(uint64_t)mem, (uint64_t)(mem + 2048), 4};
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=0};
      uint64_t b0 = mtl_blit_barriers();
      mtl_sub_fill((uint64_t)mem, 4, 4); dispatch(&one);
      EMIT(OP_COPY_B2B, copy); RUN();
      EXPECT("a barrier between a fill and the rangeless dispatch, and between it and the copy", 2, mtl_blit_barriers() - b0);
      end("the fill, the rangeless dispatch and the copy complete"); EXPECT("the dispatch sees the fill", 4 * 3 + 1, word[0]); EXPECT("the copy sees the dispatch", 4 * 3 + 1, word[512]); }

    // 8. What a dispatch wrote orders nothing in the next copy encoder, which starts behind a full barrier of its own: two fills there, the second over the dispatch's range, get no barrier
    { word[0] = 0;
      begin(); S.cprog = &pc; S.ssbo[5][0] = (p_bind_buf){.addr=(uint64_t)mem, .size=64}; dispatch(&one); end("the dispatch completes");
      begin(); uint64_t b0 = mtl_blit_barriers();
      mtl_sub_fill((uint64_t)(mem + 2048), 4, 1); mtl_sub_fill((uint64_t)mem, 4, 9);
      EXPECT("no barrier from a closed encoder's dispatch", 0, mtl_blit_barriers() - b0);
      end("the fills complete"); EXPECT("the second fill lands", 9, word[0]); }

    // 9. Non-buffer TEX/SAMP/PUSH dispatch + OP_UPDATE_UB: no ping-pong barriers, and OP_UPDATE_UB defers while g_blit is open
    prog_t pt = {.serial = 970003};
    NvShader *tsp = [NvShader new]; tsp->stage = 5; tsp->fn = [lib newFunctionWithName:@"tex_samp_push"]; tsp->ae = [tsp->fn newArgumentEncoderWithBufferIndex:0];
    tsp->rf.tg[0] = tsp->rf.tg[1] = tsp->rf.tg[2] = 1; tsp->rf.nb = 3;
    tsp->rf.b[0] = (nvn_rbind){.kind=NVN_RB_TEX, .reg=0, .dtt=MTLTextureType2D, .dpf=NVN_DPF_FLOAT, .aid=0};
    tsp->rf.b[1] = (nvn_rbind){.kind=NVN_RB_SAMP, .reg=0, .aid=1};
    tsp->rf.b[2] = (nvn_rbind){.kind=NVN_RB_PUSH, .aid=2};
    NvProg *ptp = [NvProg new]; ptp->sh[5] = tsp; serial_put(pt.serial, ptp);
    tex_t tex = {.magic = MAGIC('T','E','X',0), .serial = 970010,
        .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 4, .height = 4, .depth = 1, .levels = 1, .samples = 1}};
    nvn_tex_layout(&tex.d, &tex.L);
    MTLTextureDescriptor *td = tex_desc(&tex, 0); td.usage |= MTLTextureUsageRenderTarget;
    id<MTLTexture> mt = [g_dev newTextureWithDescriptor:td]; CHECK(mt != nil, "non-buffer texture allocates");
    if (mt) {
        res_add(mt); mtl_tex_init(&tex); serial_put(tex.serial, mt);
        mtl_reg_tex(10, &tex, NULL); samp_par sp = {0}; mtl_reg_samp(10, &sp);
        #define EMIT_UPD(DST, VAL) do { uint32_t v_ = (VAL); size_t z_ = (8 + 16 + 4 + 7) & ~7ull; op_hdr h_ = {OP_UPDATE_UB, (uint32_t)z_}; uint64_t dn_[2] = {(DST), 4}; memcpy(commands + used, &h_, 8); memcpy(commands + used + 8, dn_, 16); memcpy(commands + used + 24, &v_, 4); used += z_; } while (0)
        { word[0] = 0; word[16] = 0; word[32] = 0;
          begin(); S.cprog = &pt; S.tex[5][0] = 10; S.samp[5][0] = (10u << 20);
          geo_access ga = cs_access_of(tsp, 0);
          CHECK(ga.n == 0 && !ga.unknown, "non-buffer TEX/SAMP/PUSH shader has no buffer ranges and is not unknown");
          mtl_sub_fill((uint64_t)mem, 4, 11);
          EMIT(OP_DISPATCH, one); EMIT_UPD((uint64_t)(mem + 64), 22);
          EMIT(OP_DISPATCH, one); EMIT_UPD((uint64_t)(mem + 128), 33);
          EMIT(OP_DISPATCH, one);
          uint64_t b0 = mtl_blit_barriers(), f0 = g_dbar_free, c0 = g_dbar_copy, u0 = g_dbar_unknown;
          RUN();
          if (ubd_lazy() > 0 && ubd_on()) CHECK(g_nubd == 2, "OP_UPDATE_UB keeps deferring while g_blit is open");
          if (game) {
              EXPECT("non-buffer TEX/SAMP/PUSH dispatch + OP_UPDATE_UB emits no ping-pong barriers", 0, mtl_blit_barriers() - b0);
              EXPECT("non-buffer dispatches counted as barrier-free", 3, g_dbar_free - f0);
              EXPECT("no copy or unknown barrier on non-buffer dispatches", 0, (g_dbar_copy - c0) + (g_dbar_unknown - u0));
          }
          end("non-buffer dispatch and deferred updates complete");
          CHECK(word[0] == 11 && word[16] == 22 && word[32] == 33, "deferred OP_UPDATE_UB values land at commit"); }

        // 10. g_blit_full after blit() (e.g. copy_b2t) still emits a barrier before an a.n == 0 dispatch
        { begin(); S.cprog = &pt; S.tex[5][0] = 10; S.samp[5][0] = (10u << 20);
          p_copy_b2t cp = {.tex = &tex, .src = (uint64_t)mem, .r = {0, 0, 0, 4, 4, 1}};
          EMIT(OP_COPY_B2T, cp); EMIT(OP_DISPATCH, one);
          uint64_t b0 = mtl_blit_barriers(), c0 = g_dbar_copy;
          RUN();
          EXPECT("g_blit_full after blit() still barriers an a.n == 0 dispatch", 1, mtl_blit_barriers() - b0);
          if (game) EXPECT("counted as a copy barrier", 1, g_dbar_copy - c0);
          end("copy_b2t and a.n == 0 dispatch complete"); }

        // 11. NVN_RB_TEXH resolves UBO handle tables cleanly unless a copy/write hit the handle table UBO
        { NvShader *th = [NvShader new]; th->stage = 5; th->rf.nb = 1; th->rf.htab = 1; th->rf.bindless = 1;
          th->rf.b[0] = (nvn_rbind){.kind = NVN_RB_TEXH, .reg = 0, .off = 0, .dtt = MTLTextureType2D, .dpf = NVN_DPF_FLOAT, .aid = 0};
          uint32_t *ht = (uint32_t *)(mem + 512);
          memset(ht, 0, 64);
          ht[0] = 10;
          begin(); S.ubo[5][0] = (p_bind_buf){.addr = (uint64_t)(mem + 512), .size = 64};
          geo_access ga = cs_access_of(th, 0);
          CHECK(!ga.unknown && ga.n == 1 && ga.r[0].lo == (uint64_t)(mem + 512), "NVN_RB_TEXH resolves clean UBO handle table");
          mtl_sub_fill((uint64_t)(mem + 512), 4, 10);
          ga = cs_access_of(th, 0);
          CHECK(ga.unknown, "NVN_RB_TEXH falls back to unknown when handle table UBO has a pending write");
          end("TEXH dependency check completes"); }
        #undef EMIT_UPD
        mtl_reg_tex(10, NULL, NULL); mtl_tex_release(&tex);
    }

    mtl_pool_del(mem); mtl_pool_del(commands); mtl_drain();
    printf("t_dispatch_barrier (%s%s): %d checks, %d failed\n", game ? "game" : "full", game && !unk ? ", rangeless in the full order" : "", checks, failed); return failed != 0;
} }
