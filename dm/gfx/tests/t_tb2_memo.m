// Wave 13A: the tbuf_rows_binding memo (Tb2Memo in nvn_mtl.m) -- hit returns the cached lead,
// tail, rid and view; per-tid drop, g_tb2_gone slot eviction and global invalidation each reject
// stale entries (the ABA/lifetime guards), and the bias-mode key keeps the two rows forms apart.
#include "../nvn/nvn_mtl.m"
#include <unistd.h>
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (%d)\n", label, __LINE__); } } while (0)

static id<MTLTexture> make_tex(void) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatRGBA8Unorm width:4 height:4 mipmapped:NO];
    d.storageMode = MTLStorageModeShared;
    id<MTLTexture> t = [g_dev newTextureWithDescriptor:d];
    CHECK(t != nil, "synthetic texture allocated");
    return t;
}

int main(void) { @autoreleasepool {
    alarm(45); setenv("DM_PSO_ARCHIVE", "off", 1); setenv("DM_PSO_PREBUILD", "0", 1); setenv("DM_PSO_MANIFEST", "off", 1); setenv("DM_PSO_USER", "/dev/null", 1); setenv("DM_PSO_RECORD", "/dev/null", 1);
    mtl_init();
    id<MTLTexture> texA = make_tex(), texB = make_tex(), viewA = make_tex(), viewB = make_tex();
    if (!texA || !texB || !viewA || !viewB) return 2;
    uint32_t gi1 = 0, gi2 = 1;
    uint32_t lead = 0, tail = 0; uint64_t rid = 0;
    __unsafe_unretained id<MTLTexture> out = nil;
    uint64_t hits0 = g_tb2_memo_hits;

    // 1. Populate two tids; a hit returns the cached lead/tail/rid/view.
    tb2_memo_invalidate_all();
    tb2_gone_bump_slot(gi1);
    tb2_gone_bump_slot(gi2);
    tb2_memo_put(100, texA, 0x25, 0, gi1, 1, 98, 0xAAA1, viewA);
    tb2_memo_put(101, texB, 0x25, 0, gi2, 2, 97, 0xBBB2, viewB);
    CHECK(tb2_memo_lookup(100, texA, 0x25, 0, &lead, &tail, &rid, &out), "tid 100 hits after put");
    CHECK(lead == 1 && tail == 98 && rid == 0xAAA1 && out == viewA, "tid 100 returns cached lead/tail/rid/view");
    CHECK(g_tb2_memo_hits == hits0 + 1, "memo hit counted");

    // The bias-mode rows form is a different view: no hit across modes.
    CHECK(!tb2_memo_lookup(100, texA, 0x25, 1, &lead, &tail, &rid, &out), "bias-mode key separates the rows forms");

    // 2. Per-tid drop invalidates only that tid (the treg overwrite hook).
    tb2_memo_drop_tid(100);
    CHECK(!tb2_memo_lookup(100, texA, 0x25, 0, &lead, &tail, &rid, &out), "dropped tid misses");
    CHECK(tb2_memo_lookup(101, texB, 0x25, 0, &lead, &tail, &rid, &out), "other tid still hits after drop");
    CHECK(lead == 2 && tail == 97 && rid == 0xBBB2 && out == viewB, "other tid returns its cached values");

    // 3. A g_tb2_gone slot bump (eviction/reuse) rejects the stale view.
    tb2_gone_bump_slot(gi2);
    CHECK(!tb2_memo_lookup(101, texB, 0x25, 0, &lead, &tail, &rid, &out), "evicted gone slot misses");

    // 4. Global invalidation (pool teardown) clears everything.
    tb2_memo_put(100, texA, 0x25, 0, gi1, 1, 98, 0xAAA1, viewA);
    CHECK(tb2_memo_lookup(100, texA, 0x25, 0, &lead, &tail, &rid, &out), "re-put hits");
    tb2_memo_invalidate_all();
    CHECK(!tb2_memo_lookup(100, texA, 0x25, 0, &lead, &tail, &rid, &out), "global invalidation misses");

    printf("t_tb2_memo: %d checks, %d failed\n", checks, failed);
    return failed != 0;
} }
