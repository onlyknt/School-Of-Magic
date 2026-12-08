// A whole clear waiting as a lazy clear (lc_push) lands before a later scissored clear of the same target, never after it: the pass a triangle clear opens takes it as its load
// action (clear_color_tri, clear_ds_tri), and a scissored zero clear's copy lands it first (clear_rect_zero). FINAL FANTASY IX clears the window whole, then its 4:3 field view
// with a scissor, and draws the field in that pass; the whole clear landed in the next pass and wiped the field.
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s\n", label); } } while (0)

static uint8_t ops[1024]; static size_t nops;
static void *op(uint32_t code, size_t size) { op_hdr h = {code, (uint32_t)(sizeof h + size)}; memcpy(ops + nops, &h, sizeof h); void *a = ops + nops + sizeof h; memset(a, 0, size); nops += h.size; return a; }

static void adjacent_texture_clears(void) {
    tex_t t[2];
    id<MTLTexture> targets[2];
    const size_t snapshot_offset = (sizeof(p_clear_tex) + 7) & ~(size_t)7;
    nops = 0;
    for (int i = 0; i < 2; i++) {
        t[i] = (tex_t){.magic = MAGIC('T', 'E', 'X', 0), .serial = (uint64_t)(99820 + i),
            .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1}};
        MTLTextureDescriptor *desc = tex_desc(&t[i], 0);
        desc.usage |= MTLTextureUsageRenderTarget;
        targets[i] = [g_dev newTextureWithDescriptor:desc];
        CHECK(targets[i], "the independent clear target allocates");
        if (!targets[i]) return;
        res_add(targets[i]); mtl_tex_init(&t[i]); serial_put(t[i].serial, targets[i]);
        p_clear_tex *clear = op(OP_CLEAR_TEX, snapshot_offset + sizeof(tex_t));
        tex_t *snap = (void *)((uint8_t *)clear + snapshot_offset);
        *snap = t[i];
        *clear = (p_clear_tex){.tex = snap, .r = {0, 0, 0, 8, 8, 1}, .mask = 0xf, .c.f = {i == 0, i == 1, 0, 1}};
    }
    op(OP_END, 0);
    state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
    int encoders = g_cm_enc;
    mtl_exec(ops);
    CHECK(g_cm_enc == encoders + 1, "consecutive full clears use one render encoder");
    id<MTLBuffer> out = [g_dev newBufferWithLength:4096 options:MTLResourceStorageModeShared];
    res_add(out);
    for (int i = 0; i < 2; i++)
        enc_b_copy_texture_buffer(blit(), targets[i], 0, 0, MTLOriginMake(0, 0, 0), MTLSizeMake(8, 8, 1), out, (NSUInteger)i * 2048, 256, 2048);
    CHECK(mtl_wait(mtl_sub_commit(), 10000000000ull) && !mtl_last_commit_error(), "batched clear completes with Metal validation");
    for (int i = 0; i < 2; i++) {
        const uint8_t want[4] = {i == 0 ? 255 : 0, i == 1 ? 255 : 0, 0, 255};
        int exact = 1;
        for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++)
            exact &= !memcmp((const uint8_t *)out.contents + i * 2048 + y * 256 + x * 4, want, sizeof want);
        CHECK(exact, "each attachment has its exact clear colour");
        mtl_tex_release(&t[i]);
    }
}

int main(void) { @autoreleasepool {
    mtl_init();
    id<MTLCommandQueue> queue = [g_dev newCommandQueue];
    // kind 0: a colour clear drawn as a triangle; 1: a zero colour clear copied into the rectangle; 2: a depth clear drawn as a triangle
    struct { int kind, side; p_scissor scissor; float whole, part; uint64_t taken, landed; const char *label; } cases[] = {
        {0, 8, {2, 1, 3, 2}, 1.f, .5f, 1, 0, "waiting whole colour clear, then a scissored colour clear drawn as a triangle: the triangle's pass takes it as its load action"},
        {1, 8, {2, 1, 3, 2}, 1.f, 0.f, 0, 1, "waiting whole colour clear, then a scissored zero clear copied into its rectangle: it lands before the copy"},
        {2, 8, {2, 1, 3, 2}, .75f, .25f, 1, 0, "waiting whole depth clear, then a scissored depth clear drawn as a triangle: the triangle's pass takes it as its load action"},
        {1, 1536, {2, 1, 1532, 1533}, 1.f, 0.f, 0, 1, "a scissored zero clear taller than one copy changes only its rectangle"},
    };
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; i++) {
        int depth = cases[i].kind == 2, side = cases[i].side;
        p_scissor sc = cases[i].scissor;
        tex_t t = {.magic = MAGIC('T','E','X',0), .serial = 99801 + i};
        t.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = depth ? NVN_FORMAT_DEPTH32F : NVN_FORMAT_RGBA8, .width = side, .height = side, .depth = 1, .levels = 1, .samples = 1};
        MTLTextureDescriptor *d = tex_desc(&t, 0); d.usage |= MTLTextureUsageRenderTarget;
        id<MTLTexture> base = [g_dev newTextureWithDescriptor:d];
        CHECK(base != nil, "target allocates"); if (!base) continue;
        MTLRenderPassDescriptor *init = [MTLRenderPassDescriptor renderPassDescriptor];   // old content, distinct from both clears
        if (depth) { init.depthAttachment.texture = base; init.depthAttachment.loadAction = MTLLoadActionClear; init.depthAttachment.storeAction = MTLStoreActionStore; init.depthAttachment.clearDepth = .5; }
        else { init.colorAttachments[0].texture = base; init.colorAttachments[0].loadAction = MTLLoadActionClear; init.colorAttachments[0].storeAction = MTLStoreActionStore; init.colorAttachments[0].clearColor = MTLClearColorMake(0, 0, 1, 1); }
        id<MTLCommandBuffer> cb = [queue commandBuffer]; [[cb renderCommandEncoderWithDescriptor:init] endEncoding]; [cb commit]; [cb waitUntilCompleted];
        res_add(base); mtl_tex_init(&t); serial_put(t.serial, base);
        state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
        uint64_t taken0, landed0; mtl_lc_stats(&taken0, &landed0);
        p_set_rt rt = {0}; if (depth) rt.depth = &t; else { rt.n = 1; rt.color[0] = &t; }
        nops = 0;
        *(p_set_rt *)op(OP_SET_RT, sizeof rt) = rt;
        float w = cases[i].whole, p = cases[i].part;
        if (depth) *(p_clear_ds *)op(OP_CLEAR_DS, sizeof(p_clear_ds)) = (p_clear_ds){.depth = w, .depth_mask = 1};
        else *(p_clear_color *)op(OP_CLEAR_COLOR, sizeof(p_clear_color)) = (p_clear_color){0, 0xf, {w, 0, 0, 1}};
        *(p_set_rt *)op(OP_SET_RT, sizeof rt) = rt;   // the same targets again with no draw: the whole clear waits (lc_push)
        *(p_scissor *)op(OP_SCISSOR, sizeof sc) = sc;
        if (depth) *(p_clear_ds *)op(OP_CLEAR_DS, sizeof(p_clear_ds)) = (p_clear_ds){.depth = p, .depth_mask = 1};
        else *(p_clear_color *)op(OP_CLEAR_COLOR, sizeof(p_clear_color)) = (p_clear_color){0, 0xf, {p, p, p, p}};
        op(OP_END, 0);
        mtl_exec(ops);
        uint64_t taken1, landed1; mtl_lc_stats(&taken1, &landed1);
        mtl_sub_commit(); mtl_drain();
        CHECK(!mtl_last_commit_error(), "replay completes without GPU error");
        size_t row = (size_t)side * 4, image = row * side;
        id<MTLBuffer> out = [g_dev newBufferWithLength:image options:MTLResourceStorageModeShared];
        CHECK(out != nil, "readback buffer allocates"); if (!out) { mtl_tex_release(&t); continue; }
        cb = [queue commandBuffer]; id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
        [b copyFromTexture:base sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(side, side, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:row destinationBytesPerImage:image];
        [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
        int valid = 1;
        for (int y = 0; y < side; y++) for (int x = 0; x < side; x++) {
            int inside = x >= sc.x && x < sc.x + sc.w && y >= sc.y && y < sc.y + sc.h;
            float v = inside ? p : w;
            const uint8_t *px = (const uint8_t *)out.contents + y * row + x * 4;
            if (depth) { float got; memcpy(&got, px, 4); valid &= got == v; }
            else { uint8_t r = (uint8_t)lrintf(v * 255), a = inside ? r : 255, g = inside ? r : 0;
                valid &= abs(px[0] - r) <= 1 && abs(px[1] - g) <= 1 && abs(px[2] - g) <= 1 && abs(px[3] - a) <= 1; }
        }
        CHECK(valid, cases[i].label);
        CHECK(taken1 - taken0 == cases[i].taken && landed1 - landed0 == cases[i].landed, "waiting clears taken / landed as expected");
        printf("case %u: %s %s (taken %llu, landed %llu)\n", i, cases[i].label, valid ? "PASS" : "FAIL", (unsigned long long)(taken1 - taken0), (unsigned long long)(landed1 - landed0));
        mtl_tex_release(&t);
    }
    CHECK(zero_buf(1).length == (4u << 20), "the large rectangle keeps the zero buffer at 4 MiB");
    adjacent_texture_clears();
    // Bindless/pool shader adopts a barrier-free waiting clear via lc_take, but lands it first once a barrier intervenes.
    {
        tex_t t = {.magic = MAGIC('T','E','X',0), .serial = 99830,
            .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1}};
        MTLTextureDescriptor *d = tex_desc(&t, 0); d.usage |= MTLTextureUsageRenderTarget;
        id<MTLTexture> mt = [g_dev newTextureWithDescriptor:d]; CHECK(mt != nil, "bindless lazy clear target allocates");
        if (mt) {
            res_add(mt); mtl_tex_init(&t); serial_put(t.serial, mt);
            NvProg *pr = [NvProg new]; pr->sh[1] = [NvShader new]; pr->sh[1]->stage = 1; pr->sh[1]->rf.bindless = 1; pr->sh[1]->rf.pool = 1;
            for (int with_bar = 0; with_bar < 2; with_bar++) {
                state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
                p_set_rt rt = {.n = 1, .color = {&t}}, rt_view = rt, empty = {0};
                rt_view.has_cview[0] = 1; rt_view.cview[0] = (view_t){.set_format = 1, .format = NVN_FORMAT_RGBA8, .set_levels = 1, .base_level = 0, .nlevels = 1};
                R.rt = rt; R.has_rt = 1; R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0, 1, 0, 1);
                lc_push(); R.rt = empty;
                if (with_bar) g_fb_bar++;
                R.rt = rt_view; R.has_rt = 1;
                uint64_t t0, l0, t1, l1; mtl_lc_stats(&t0, &l0);
                lc_take(pr);
                mtl_lc_stats(&t1, &l1);
                CHECK((t1 - t0) == (uint64_t)!with_bar && (l1 - l0) == (uint64_t)with_bar,
                      with_bar ? "bindless draw lands waiting clear after barrier" : "bindless draw adopts barrier-free waiting clear");
                mtl_sub_commit(); mtl_drain();
            }
            mtl_tex_release(&t);
        }
    }
    // A waiting clear covering multiple layers must not be adopted by a single-layer view of layer 0.
    {
        tex_t arr = {.magic = MAGIC('T','E','X',0), .serial = 99831,
            .d = {.target = NVN_TEXTURE_TARGET_2D_ARRAY, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 4, .levels = 1, .samples = 1}};
        MTLTextureDescriptor *d = tex_desc(&arr, 0); d.usage |= MTLTextureUsageRenderTarget;
        id<MTLTexture> mt = [g_dev newTextureWithDescriptor:d]; CHECK(mt != nil, "array lazy clear target allocates");
        if (mt) {
            res_add(mt); mtl_tex_init(&arr); serial_put(arr.serial, mt);
            NvProg *pr = [NvProg new]; pr->sh[1] = [NvShader new]; pr->sh[1]->stage = 1;
            state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
            p_set_rt rt_all = {.n = 1, .color = {&arr}}, rt_one = rt_all, empty = {0};
            rt_one.has_cview[0] = 1; rt_one.cview[0] = (view_t){.set_layers = 1, .min_layer = 0, .nlayers = 1};
            R.rt = rt_all; R.has_rt = 1; R.clear_c[0] = 1; R.cc[0] = MTLClearColorMake(0, 0, 1, 1);
            lc_push(); R.rt = empty;
            R.rt = rt_one; R.has_rt = 1;
            uint64_t t0, l0, t1, l1; mtl_lc_stats(&t0, &l0);
            uint64_t p0 = g_stat_pass, bwl0 = g_bw_load;
            lc_take(pr);
            mtl_lc_stats(&t1, &l1);
            CHECK((t1 - t0) == 0 && (l1 - l0) == 1, "multi-layer waiting clear lands instead of being adopted by single-layer view");
            CHECK(g_stat_pass == p0 && g_bw_load == bwl0, "multi-layer standalone clear does not open an extra empty Load+Store pass");
            mtl_sub_commit(); mtl_drain();
            mtl_tex_release(&arr);
        }
    }
    // Unrelated waiting clear survives opening another RT pass, OP_RESET_COUNTER, and OP_DISPATCH on an unrelated target,
    // and lands mid-pass if a later draw in an open pass samples it.
    {
        NSError *err = nil;
        id<MTLLibrary> lib = [g_dev newLibraryWithSource:@"#include <metal_stdlib>\nusing namespace metal;\n"
            "struct V { float4 p [[position]]; };\n"
            "vertex V v_tri(uint id [[vertex_id]]) { float2 p = float2((id & 1) ? 3.f : -1.f, (id & 2) ? 3.f : -1.f); return V{float4(p, 0, 1)}; }\n"
            "fragment float4 f_solid(V in [[stage_in]]) { return float4(0, 1, 0, 1); }\n"
            "struct FsArgs { texture2d<float> tx [[id(0)]]; sampler sm [[id(1)]]; };\n"
            "fragment float4 f_sample(V in [[stage_in]], constant FsArgs &a [[buffer(0)]]) { return a.tx.sample(a.sm, float2(0.5f, 0.5f)); }\n"
            "struct CsArgs { texture2d<float, access::write> im [[id(0)]]; };\n"
            "kernel void c_write(constant CsArgs &a [[buffer(0)]], uint3 p [[thread_position_in_grid]]) { if (!any(p != uint3(0))) a.im.write(float4(0, 0, 1, 1), uint2(0, 0)); }\n"
            options:nil error:&err];
        CHECK(lib != nil, "selective lazy-clear shaders compile");
        if (lib) {
            tex_t ta = {.magic = MAGIC('T','E','X',0), .serial = 99840, .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1}};
            tex_t tb = {.magic = MAGIC('T','E','X',0), .serial = 99841, .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1}};
            tex_t tc = {.magic = MAGIC('T','E','X',0), .serial = 99842, .d = {.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 8, .height = 8, .depth = 1, .levels = 1, .samples = 1}};
            MTLTextureDescriptor *d = tex_desc(&ta, 0); d.usage |= MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
            id<MTLTexture> ma = [g_dev newTextureWithDescriptor:d], mb = [g_dev newTextureWithDescriptor:d], mc = [g_dev newTextureWithDescriptor:d];
            CHECK(ma && mb && mc, "selective lazy-clear targets allocate");
            if (ma && mb && mc) {
                res_add(ma); mtl_tex_init(&ta); serial_put(ta.serial, ma); mtl_reg_tex(101, &ta, NULL);
                res_add(mb); mtl_tex_init(&tb); serial_put(tb.serial, mb); mtl_reg_tex(102, &tb, NULL);
                res_add(mc); mtl_tex_init(&tc); serial_put(tc.serial, mc); mtl_reg_tex(103, &tc, NULL);
                samp_par sp = {0}; mtl_reg_samp(10, &sp);

                prog_t pd_id = {.serial = 99843}, ps_id = {.serial = 99844}, pc_id = {.serial = 99845};
                NvProg *pd_p = [NvProg new];
                pd_p->sh[0] = [NvShader new]; pd_p->sh[0]->stage = 0; pd_p->sh[0]->fn = [lib newFunctionWithName:@"v_tri"];
                pd_p->sh[1] = [NvShader new]; pd_p->sh[1]->stage = 1; pd_p->sh[1]->fn = [lib newFunctionWithName:@"f_solid"];
                pd_p->sh[1]->rf.color_known = 1; pd_p->sh[1]->rf.color_mask = 1; pd_p->sh[1]->rf.fcols_known = 1; pd_p->sh[1]->rf.fcols = 1;
                serial_put(pd_id.serial, pd_p);

                NvProg *ps_p = [NvProg new];
                ps_p->sh[0] = pd_p->sh[0];
                ps_p->sh[1] = [NvShader new]; ps_p->sh[1]->stage = 1; ps_p->sh[1]->fn = [lib newFunctionWithName:@"f_sample"];
                ps_p->sh[1]->ae = [ps_p->sh[1]->fn newArgumentEncoderWithBufferIndex:0];
                ps_p->sh[1]->rf.nb = 2;
                ps_p->sh[1]->rf.b[0] = (nvn_rbind){.kind=NVN_RB_TEX, .reg=0, .dtt=MTLTextureType2D, .dpf=NVN_DPF_FLOAT, .aid=0};
                ps_p->sh[1]->rf.b[1] = (nvn_rbind){.kind=NVN_RB_SAMP, .reg=0, .aid=1};
                ps_p->sh[1]->rf.color_known = 1; ps_p->sh[1]->rf.color_mask = 1; ps_p->sh[1]->rf.fcols_known = 1; ps_p->sh[1]->rf.fcols = 1;
                serial_put(ps_id.serial, ps_p);

                NvProg *pc_p = [NvProg new];
                pc_p->sh[5] = [NvShader new]; pc_p->sh[5]->stage = 5; pc_p->sh[5]->fn = [lib newFunctionWithName:@"c_write"];
                pc_p->sh[5]->ae = [pc_p->sh[5]->fn newArgumentEncoderWithBufferIndex:0];
                pc_p->sh[5]->rf.tg[0] = pc_p->sh[5]->rf.tg[1] = pc_p->sh[5]->rf.tg[2] = 1;
                pc_p->sh[5]->rf.nb = 1;
                pc_p->sh[5]->rf.b[0] = (nvn_rbind){.kind=NVN_RB_IMG, .rw=1, .reg=0, .dtt=MTLTextureType2D, .dpf=NVN_DPF_FLOAT, .aid=0};
                serial_put(pc_id.serial, pc_p);

                state_reset(); memset(&R, 0, sizeof R); mtl_sub_begin();
                uint64_t t0, l0, t1, l1; mtl_lc_stats(&t0, &l0);
                p_set_rt rta = {.n = 1, .color = {&ta}}, rtb = {.n = 1, .color = {&tb}};
                p_draw dr = {.prim = NVN_DRAW_PRIMITIVE_TRIANGLES, .count = 3, .instances = 1};
                p_dispatch dp = {.x = 1, .y = 1, .z = 1};
                uint64_t reset_t = NVN_COUNTER_TYPE_TIMESTAMP;

                // 1. Queue whole clear of ta, then open another RT pass on tb: ta's clear survives in g_lc
                nops = 0;
                *(p_set_rt *)op(OP_SET_RT, sizeof rta) = rta;
                *(p_clear_color *)op(OP_CLEAR_COLOR, sizeof(p_clear_color)) = (p_clear_color){0, 0xf, {1.f, 0.f, 0.f, 1.f}};
                *(p_set_rt *)op(OP_SET_RT, sizeof rtb) = rtb;
                *(p_clear_color *)op(OP_CLEAR_COLOR, sizeof(p_clear_color)) = (p_clear_color){0, 0xf, {0.f, 0.f, 1.f, 1.f}};
                *(p_bind_program *)op(OP_BIND_PROGRAM, sizeof(p_bind_program)) = (p_bind_program){.prog = &pd_id, .stages = 3};
                *(p_draw *)op(OP_DRAW, sizeof dr) = dr;
                op(OP_END, 0);
                g_ret_n = 1; mtl_exec(ops); g_ret_n = 0;
                mtl_lc_stats(&t1, &l1);
                CHECK(g_nlc == 1 && g_enc != nil && l1 == l0, "unrelated waiting clear survives opening another RT pass");

                // 2. OP_RESET_COUNTER and OP_DISPATCH on unrelated tc leave ta's waiting clear in g_lc
                nops = 0;
                *(uint64_t *)op(OP_RESET_COUNTER, sizeof reset_t) = reset_t;
                *(p_bind_program *)op(OP_BIND_PROGRAM, sizeof(p_bind_program)) = (p_bind_program){.prog = &pc_id, .stages = 0x20};
                S.img[5][0] = 103;
                *(p_dispatch *)op(OP_DISPATCH, sizeof dp) = dp;
                op(OP_END, 0);
                g_ret_n = 1; mtl_exec(ops); g_ret_n = 0;
                mtl_lc_stats(&t1, &l1);
                CHECK(g_nlc == 1 && l1 == l0, "unrelated waiting clear survives OP_RESET_COUNTER and OP_DISPATCH on unrelated target");

                // 3. Open pass on tb again, then mid-pass draw sampling ta: ta's waiting clear lands mid-pass before the draw
                nops = 0;
                *(p_set_rt *)op(OP_SET_RT, sizeof rtb) = rtb;
                *(p_bind_program *)op(OP_BIND_PROGRAM, sizeof(p_bind_program)) = (p_bind_program){.prog = &pd_id, .stages = 3};
                *(p_draw *)op(OP_DRAW, sizeof dr) = dr;
                op(OP_END, 0);
                g_ret_n = 1; mtl_exec(ops); g_ret_n = 0;
                mtl_lc_stats(&t1, &l1);
                CHECK(g_nlc == 1 && g_enc != nil && l1 == l0, "unrelated waiting clear still waits across second open pass before sampling");

                S.tex[1][0] = 101; S.samp[1][0] = (10u << 20);
                nops = 0;
                *(p_bind_program *)op(OP_BIND_PROGRAM, sizeof(p_bind_program)) = (p_bind_program){.prog = &ps_id, .stages = 3};
                *(p_draw *)op(OP_DRAW, sizeof dr) = dr;
                op(OP_END, 0);
                mtl_exec(ops);
                mtl_lc_stats(&t1, &l1);
                CHECK(g_nlc == 0 && l1 == l0 + 1, "waiting clear lands mid-pass when a later draw in an open pass samples it");

                CHECK(mtl_wait(mtl_sub_commit(), 10000000000ull) && !mtl_last_commit_error(), "selective lazy-clear replay completes without GPU error");
                mtl_drain();

                id<MTLBuffer> out = [g_dev newBufferWithLength:256 * 8 options:MTLResourceStorageModeShared];
                id<MTLCommandBuffer> cb = [queue commandBuffer]; id<MTLBlitCommandEncoder> b = [cb blitCommandEncoder];
                [b copyFromTexture:mb sourceSlice:0 sourceLevel:0 sourceOrigin:MTLOriginMake(0, 0, 0) sourceSize:MTLSizeMake(8, 8, 1) toBuffer:out destinationOffset:0 destinationBytesPerRow:256 destinationBytesPerImage:256 * 8];
                [b endEncoding]; [cb commit]; [cb waitUntilCompleted];
                const uint8_t want_red[4] = {255, 0, 0, 255};
                int exact = 1;
                for (int y = 0; y < 8; y++) for (int x = 0; x < 8; x++)
                    exact &= !memcmp((const uint8_t *)out.contents + y * 256 + x * 4, want_red, 4);
                CHECK(exact, "mid-pass sampled draw reads the landed clear color (red)");

                mtl_reg_tex(101, NULL, NULL); mtl_reg_tex(102, NULL, NULL); mtl_reg_tex(103, NULL, NULL);
                mtl_tex_release(&ta); mtl_tex_release(&tb); mtl_tex_release(&tc);
            }
        }
    }
    printf("lazy clear order: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
