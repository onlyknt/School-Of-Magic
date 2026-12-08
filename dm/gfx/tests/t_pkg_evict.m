// Memory pressure frees the Metal copies of uploaded textures nothing used for 30 s (pkg_evict_idle): the copy leaves the residency set, its texture ID's pool table entry reads the dummy,
// a pool walk does not make it again up front, and a shader's next read through the pool does. A texture used lately, one the GPU wrote and a pinned one stay. On small devices (< 6 GB
// working set) a sweep every PKG_SWEEP_DS frees them without pressure (pkg_sweep)
#include "../nvn/nvn_mtl.m"
void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }
static int checks, failed;
#define CHECK(label, c) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL: %s (line %d)\n", label, __LINE__); } } while (0)
static void finish(void) { CHECK("submission completes", mtl_wait(mtl_sub_commit(), 5000000000ull)); CHECK("GPU has no submission error", !mtl_last_commit_error()); }
static int resident(id o) { pthread_mutex_lock(&g_res_mu); int r = [g_res_objects containsObject:o]; pthread_mutex_unlock(&g_res_mu); return r; }
enum { NT = 4, ID0 = 401 };   // 0 idle, 1 used lately, 2 written by the GPU, 3 pinned
static uint64_t entry(int id_, uint64_t *dummy) {   // the pool table's entry for id_ after a walk, in a submission of its own
    __unsafe_unretained id<MTLBuffer> tb = nil; uint64_t v;
    mtl_sub_begin(); os_unfair_lock_lock(&g_rmu);
    pool_gpu(0, MTLTextureType2D, 0, 0, &tb);
    const uint64_t *e = (const uint64_t *)((const uint8_t *)tb.contents + DMSH_POOL_HEAD); uint32_t n = *(const uint32_t *)tb.contents;
    v = e[id_]; if (dummy) *dummy = e[n];
    os_unfair_lock_unlock(&g_rmu); finish();
    return v;
}
static unsigned g_hook_calls; static uint64_t g_hook_mem, g_hook_size; static uint32_t g_hook_w, g_hook_h;
static void test_cold_hook(uint64_t mem, size_t size, uint32_t fmt, uint32_t w, uint32_t h, uint32_t levels, uint32_t layers) {
    (void)fmt; (void)levels; (void)layers;
    g_hook_calls++; g_hook_mem = mem; g_hook_size = size; g_hook_w = w; g_hook_h = h;
}
int main(void) { @autoreleasepool {
    mtl_init();
    g_tu_manual = 1; g_tu_now = 1000;
    CHECK("small_working_set matches < 6 GB", small_working_set(5461ull << 20) && !small_working_set(6ull << 30) && !small_working_set(12124ull << 20) && !small_working_set(0));
    size_t one = 1u << 20, poolsize = NT * one; uint8_t *mem = NULL; if (posix_memalign((void **)&mem, getpagesize(), poolsize)) abort(); memset(mem, 0x5a, poolsize);
    pool_t pool = {.magic = MAGIC('P', 'O', 'O', 'L'), .mem = mem, .size = poolsize, .flags = NVN_MEMORY_POOL_FLAGS_CPU_UNCACHED | NVN_MEMORY_POOL_FLAGS_GPU_CACHED};
    mtl_pool_add(mem, poolsize); nvn_dirty_add_range(mem, poolsize);
    tex_t t[NT];
    for (int i = 0; i < NT; i++) {
        t[i] = (tex_t){.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = 88100 + (uint64_t)i, .pool = &pool, .mem = mem + (size_t)i * one, .off = (int64_t)(i * one)};
        t[i].d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 256, .height = 256, .depth = 1, .levels = 1, .samples = 1}; nvn_tex_layout(&t[i].d, &t[i].L);
        mtl_tex_init(&t[i]); mtl_reg_tex(ID0 + i, &t[i], NULL);
    }
    (void)pool_seen_gpu();
    // A shader reads all four through the pool: each is made
    for (int i = 0; i < NT; i++) ((uint32_t *)g_seen_buf.contents)[(ID0 + i) / 32] |= 1u << ((ID0 + i) % 32);
    uint64_t dummy = 0, made[NT];
    (void)entry(ID0, &dummy);
    for (int i = 0; i < NT; i++) { made[i] = entry(ID0 + i, NULL); CHECK("a read texture is made", made[i] && made[i] != dummy); }
    NvPkg *pk[NT]; __weak id<MTLTexture> copy[NT];
    for (int i = 0; i < NT; i++) { pk[i] = tex_get(t[i].serial); CHECK("uploaded as a package", [pk[i] isKindOfClass:[NvPkg class]] && pk[i]->tex && resident(pk[i]->tex)); copy[i] = pk[i]->tex; }
    pthread_mutex_lock(&g_gws_mu); gws_set((uintptr_t)t[2].mem, (uintptr_t)t[2].mem + t[2].L.size); pthread_mutex_unlock(&g_gws_mu);   // the GPU wrote texture 2's storage
    mtl_tex_pin(t[3].serial);
    // Clear folded shader read bits (as tu_pass does once a second), then advance the clock 40 s (400 deciseconds) while keeping texture 1 fresh
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    g_tu_now = 1400;
    uint32_t old = g_tu_now - 400;
    for (int i = 0; i < NT; i++) { g_treg[ID0 + i].used = i == 1 ? g_tu_now : old; pk[i]->used_tu = i == 1 ? g_tu_now : old; }
    uint64_t was_n = g_evict_n;
    pk[0] = pk[1] = pk[2] = pk[3] = nil;
    atomic_store(&g_mp_want, 2);
    mtl_sub_begin(); finish();   // the trim runs at the submission's start
    CHECK("one texture freed", g_evict_n == was_n + 1);
    CHECK("the idle texture's serial no longer resolves to its copy", tex_get(t[0].serial) == nil);
    CHECK("the used, GPU-written and pinned ones stay", tex_get(t[1].serial) && tex_get(t[2].serial) && tex_get(t[3].serial));
    CHECK("its texture ID is marked", g_treg[ID0].evicted && !g_treg[ID0].view && !pool_seen(ID0));
    defer_drain_wait(); mtl_sub_begin(); finish(); mtl_drain(); defer_drain_wait();
    @autoreleasepool { id<MTLTexture> c = copy[0]; CHECK("the freed copy left the residency set", !c || !resident(c)); }
    @autoreleasepool { id<MTLTexture> c = copy[1]; CHECK("the used one is still resident", c && resident(c)); }
    // The walk leaves it the dummy (it would make a texture this small up front), the others keep theirs
    CHECK("the table entry reads the dummy", entry(ID0, NULL) == dummy);
    CHECK("again at the next walk", entry(ID0, NULL) == dummy && tex_get(t[0].serial) == nil);
    CHECK("the used texture's entry is unchanged", entry(ID0 + 1, NULL) == made[1]);
    // A shader reads it: made again at the next scan
    ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
    uint64_t back = entry(ID0, NULL);
    CHECK("a read makes it again", back && back != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    // Without memory pressure (and sweep off) nothing goes
    g_sweep_on = 0;
    for (int i = 0; i < NT; i++) { g_treg[ID0 + i].used = old; NvPkg *p = tex_get(t[i].serial); if ([p isKindOfClass:[NvPkg class]]) p->used_tu = old; }
    was_n = g_evict_n; mtl_sub_begin(); finish();
    CHECK("no pressure, no eviction", g_evict_n == was_n && tex_get(t[0].serial));
    // A small device's sweep (pkg_sweep): the same texture, idle again, goes without pressure; the next sweep waits PKG_SWEEP_DS
    for (int i = 0; i < NT; i++) { g_treg[ID0 + i].used = i == 1 ? g_tu_now : old; NvPkg *p = tex_get(t[i].serial); if ([p isKindOfClass:[NvPkg class]]) p->used_tu = i == 1 ? g_tu_now : old; }
    g_sweep_on = 1; g_sweep_last = 0; was_n = g_evict_n; uint64_t sweep0 = g_sweep_n;
    mtl_sub_begin(); finish();
    CHECK("a small device's sweep frees the idle texture without pressure", g_evict_n == was_n + 1 && g_sweep_n == sweep0 + 1 && tex_get(t[0].serial) == nil);
    CHECK("and leaves the used, GPU-written and pinned ones", tex_get(t[1].serial) && tex_get(t[2].serial) && tex_get(t[3].serial));
    ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
    CHECK("a read makes it again", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    { NvPkg *p = tex_get(t[0].serial); if (p) p->used_tu = old; } g_treg[ID0].used = old;
    was_n = g_evict_n; mtl_sub_begin(); finish();
    CHECK("the next sweep waits PKG_SWEEP_DS", g_evict_n == was_n && tex_get(t[0].serial));
    g_tu_now += PKG_SWEEP_DS;
    was_n = g_evict_n; mtl_sub_begin(); finish();
    CHECK("after PKG_SWEEP_DS the next sweep runs and frees it", g_evict_n == was_n + 1 && tex_get(t[0].serial) == nil);
    g_sweep_on = 0;
    // Sustained OS memory pressure on a >= 6 GB device (g_sweep_on == 0): a pressure event arrives while the texture is fresh (initial mem_trim frees nothing);
    // once the texture ages past PKG_IDLE_DS while pressure remains elevated (no second OS event), pkg_sweep frees it and credits g_mp_freed/g_mp_trims.
    ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
    CHECK("reloaded for sustained-pressure check", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    { NvPkg *p = tex_get(t[0].serial); if (p) p->used_tu = g_tu_now; } g_treg[ID0].used = g_tu_now;
    g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p = tex_get(t[1].serial); if (p) p->used_tu = g_tu_now; }
    // On macOS default mp_act_level() is 2: warn (1) alone does not trigger sustained sweep
    mem_pressure_event(1);
    g_tu_now += PKG_IDLE_DS + PKG_SWEEP_DS;
    g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p = tex_get(t[1].serial); if (p) p->used_tu = g_tu_now; }
    was_n = g_evict_n; mtl_sub_begin(); finish();
    CHECK("below mp_act_level sustained warn does not evict on macOS", TARGET_OS_IPHONE || (g_evict_n == was_n && tex_get(t[0].serial)));
    // Critical (2) arrives while texture 0 is fresh: initial mem_trim evicts nothing and stamps g_sweep_last
    g_treg[ID0].used = g_tu_now; { NvPkg *p = tex_get(t[0].serial); if (p) p->used_tu = g_tu_now; }
    mem_pressure_event(2);
    was_n = g_evict_n; uint64_t mp_trims0 = atomic_load(&g_mp_trims), mp_freed0 = atomic_load(&g_mp_freed); sweep0 = atomic_load(&g_sweep_n);
    mtl_sub_begin(); finish();
    CHECK("fresh texture survives initial critical trim", g_evict_n == was_n && tex_get(t[0].serial) && atomic_load(&g_mp_trims) == mp_trims0 + 1 && g_sweep_last == g_tu_now);
    // Advance past PKG_IDLE_DS with no new OS event while g_mp_cur remains 2: sustained sweep evicts texture 0 and credits pressure counters
    g_tu_now += PKG_IDLE_DS;
    g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p = tex_get(t[1].serial); if (p) p->used_tu = g_tu_now; }
    was_n = g_evict_n; mp_trims0 = atomic_load(&g_mp_trims); mp_freed0 = atomic_load(&g_mp_freed);
    mtl_sub_begin(); finish();
    CHECK("sustained pressure sweep evicts newly idle texture without another event", g_evict_n == was_n + 1 && tex_get(t[0].serial) == nil);
    CHECK("sustained pressure eviction credits pressure counters, not non-pressure sweep", atomic_load(&g_mp_trims) == mp_trims0 + 1 && atomic_load(&g_mp_freed) > mp_freed0 && atomic_load(&g_sweep_n) == sweep0);
    CHECK("sustained pressure sweep keeps used, GPU-written and pinned textures", tex_get(t[1].serial) && tex_get(t[2].serial) && tex_get(t[3].serial));
    // Returning to normal (0) stops sustained pressure sweeping
    ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
    CHECK("reloaded after sustained-pressure eviction", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    mem_pressure_event(0);
    g_tu_now += PKG_IDLE_DS + PKG_SWEEP_DS;
    g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p = tex_get(t[1].serial); if (p) p->used_tu = g_tu_now; }
    was_n = g_evict_n; mtl_sub_begin(); finish();
    CHECK("return to normal stops sustained pressure sweep", g_evict_n == was_n && tex_get(t[0].serial));
    pthread_mutex_lock(&g_smu); char why[256] = ""; int ok = own_check_locked(why, sizeof why); pthread_mutex_unlock(&g_smu);
    CHECK("resource owner invariants hold", ok);
    if (!ok) fprintf(stderr, "own_check_locked: %s\n", why);
    // Cold-texture eviction hook & budgeted oldest-first eviction (pkg_evict_idle_budget)
    ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
    CHECK("reloaded for budgeted hook check", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
    os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
    g_tu_now += 100;
    for (int i = 0; i < NT; i++) {
        uint32_t ts = i == 0 ? g_tu_now - 90 : (i == 1 ? g_tu_now - 50 : g_tu_now);
        g_treg[ID0 + i].used = ts; NvPkg *p = tex_get(t[i].serial); if (p) p->used_tu = ts;
    }
    g_hook_calls = 0; g_hook_mem = 0; g_hook_size = 0; g_hook_w = 0; g_hook_h = 0;
    nvn_mtl_set_cold_evict_hook(test_cold_hook);
    unsigned b_n = 0; uint64_t b_bytes = pkg_evict_idle_budget(&b_n, 80, 1);
    nvn_mtl_set_cold_evict_hook(NULL);
    CHECK("budgeted oldest-first evicts only the oldest eligible pkg and fires hook", b_n == 1 && b_bytes > 0 && tex_get(t[0].serial) == nil && tex_get(t[1].serial) != nil && g_hook_calls == 1 && g_hook_mem == (uint64_t)(uintptr_t)t[0].mem && g_hook_w == 256 && g_hook_h == 256);

    // <= 64 KB packaged texture allocated from an MTLHeapTypeAutomatic small-texture heap must still be evictable by pkg_evict_idle
    {
        tex_t sm = {.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = 88199, .pool = &pool, .mem = mem + (one / 2), .off = (int64_t)(one / 2)};
        sm.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 32, .height = 32, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&sm.d, &sm.L);
        mtl_tex_init(&sm); mtl_reg_tex(ID0 + NT, &sm, NULL);
        ((uint32_t *)g_seen_buf.contents)[(ID0 + NT) / 32] |= 1u << ((ID0 + NT) % 32);
        uint64_t sm_eid = entry(ID0 + NT, NULL);
        NvPkg *sm_pk = tex_get(sm.serial);
        CHECK("<= 64 KB packaged texture uses MTLHeapTypeAutomatic heap and registers only heap", sm_eid && sm_eid != dummy && [sm_pk isKindOfClass:[NvPkg class]] && sm_pk->tex.heap && sm_pk->tex.heap.type == MTLHeapTypeAutomatic && resident(sm_pk->tex.heap) && !resident(sm_pk->tex));
        os_unfair_lock_lock(&g_rmu); seen_stamp_used(g_tu_now, 1); os_unfair_lock_unlock(&g_rmu);
        g_tu_now += PKG_IDLE_DS + 10;
        for (int i = 0; i < NT; i++) { g_treg[ID0 + i].used = g_tu_now; NvPkg *p = tex_get(t[i].serial); if (p) p->used_tu = g_tu_now; }
        g_treg[ID0 + NT].used = g_tu_now - PKG_IDLE_DS - 5; sm_pk->used_tu = g_treg[ID0 + NT].used;
        sm_pk = nil;
        os_unfair_lock_lock(&g_rh_lk); unsigned rh_before = g_rh_n; os_unfair_lock_unlock(&g_rh_lk);
        was_n = g_evict_n; atomic_store(&g_mp_want, 2); mtl_sub_begin(); finish();
        os_unfair_lock_lock(&g_rh_lk); unsigned rh_after = g_rh_n; os_unfair_lock_unlock(&g_rh_lk);
        CHECK("<= 64 KB automatic-heap NvPkg is evicted by pkg_evict_idle without touching recycled heaps", g_evict_n == was_n + 1 && tex_get(sm.serial) == nil && g_treg[ID0 + NT].evicted && rh_after == rh_before);
        mtl_reg_tex(ID0 + NT, NULL, NULL); mtl_tex_release(&sm);
    }

    // Wave 2A Test 1: htab_gpu UBO handle lookup & reuse do NOT stamp unused NvPkg as "used lately",
    // and pool_seen_scan() clears consumed g_seen_buf bits so dormant textures are not re-stamped across submissions.
    {
        uint32_t *ubo = (uint32_t *)(mem + (one / 4));
        dm_guest_write_prepare(ubo, 64);
        memset(ubo, 0, 64);
        ubo[0] = (uint32_t)ID0;
        ubo[2] = (uint32_t)(ID0 + 1);
        S.ubo[0][0] = (p_bind_buf){.addr = (uint64_t)(uintptr_t)ubo, .size = 16};
        nvn_rbind hrb = {.kind = NVN_RB_TEXH, .reg = 0, .off = 0, .dtt = (uint8_t)MTLTextureType2D, .dpf = NVN_DPF_FLOAT};
        // Ensure ID0 is loaded and marked old, and g_seen_buf bit is consumed by pool_seen_scan()
        ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
        CHECK("ID0 reloaded for htab_gpu check", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
        uint32_t seen_word_after_scan = atomic_load_explicit((_Atomic uint32_t *)g_seen_buf.contents + ID0 / 32, memory_order_relaxed);
        CHECK("pool_seen_scan clears consumed g_seen_buf bit", (seen_word_after_scan & (1u << (ID0 % 32))) == 0);
        g_tu_now += PKG_IDLE_DS + 20;
        uint32_t stale_ts = g_tu_now - PKG_IDLE_DS - 10;
        g_treg[ID0].used = stale_ts;
        { NvPkg *p = tex_get(t[0].serial); if (p) p->used_tu = stale_ts; }
        g_treg[ID0 + 1].used = g_tu_now;
        { NvPkg *p = tex_get(t[1].serial); if (p) p->used_tu = g_tu_now; }
        // Build htab_gpu, then reuse it across a second submission (cache hit path)
        for (int pass_i = 0; pass_i < 2; pass_i++) {
            mtl_sub_begin();
            __unsafe_unretained id<MTLBuffer> htb = nil;
            os_unfair_lock_lock(&g_rmu);
            uint64_t hgpu = htab_gpu(0, &hrb, &htb);
            os_unfair_lock_unlock(&g_rmu);
            CHECK("htab_gpu resolves", hgpu != 0 && htb != nil);
            finish();
        }
        S.ubo[0][0] = (p_bind_buf){0};
        CHECK("htab_gpu build and reuse do not stamp idle NvPkg as used", g_treg[ID0].used == stale_ts && ((NvPkg *)tex_get(t[0].serial))->used_tu == stale_ts);
        unsigned h_ev = 0;
        uint64_t h_bytes = pkg_evict_idle_budget(&h_ev, PKG_IDLE_DS, 0);
        CHECK("idle NvPkg referenced only in UBO handle table is evicted", h_ev >= 1 && h_bytes > 0 && tex_get(t[0].serial) == nil);
    }

    // Wave 2A Test 2: gsb_swz-synced NvPkg (pk->stored > 0, !stored_missed, stored_fence <= g_done) IS evicted and fires cold hook,
    // while in-flight (stored_fence > g_done) and missed (stored_missed == 1) NvPkgs stay protected.
    {
        ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
        CHECK("ID0 reloaded for gsb_swz eviction check", entry(ID0, NULL) != dummy && [tex_get(t[0].serial) isKindOfClass:[NvPkg class]]);
        // Record GPU write and gsb_swz writeback via ClearTexture on t[0]
        mtl_tex_gpu_written(&t[0]);
        p_clear_tex ct = {.tex = &t[0], .r = {0, 0, 0, 256, 256, 1}, .mask = 15, .c.f = {0.25f, 0.5f, 0.75f, 1.0f}};
        mtl_sub_begin();
        clear_tex(&ct);
        NvPkg *pk0 = tex_get(t[0].serial);
        CHECK("gsb_swz increments stored and records stored_fence", pk0 && pk0->stored > 0 && !pk0->stored_missed && pk0->stored_fence == g_fence + 1 && pk0->stored_gws > 0);
        // Before completion (simulate in-flight stored_fence > g_done): must NOT evict
        g_tu_now += PKG_IDLE_DS + 20;
        uint32_t old_ts = g_tu_now - PKG_IDLE_DS - 10;
        g_treg[ID0].used = old_ts; pk0->used_tu = old_ts;
        g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p1 = tex_get(t[1].serial); if (p1) p1->used_tu = g_tu_now; }
        unsigned n_inflight = 0; uint64_t b_inflight = pkg_evict_idle_budget(&n_inflight, PKG_IDLE_DS, 0);
        CHECK("in-flight gsb_swz NvPkg is not evicted before stored_fence completes", n_inflight == 0 && b_inflight == 0 && tex_get(t[0].serial) != nil);
        finish();
        // With stored_missed == 1: must NOT evict
        pk0->stored_missed = 1;
        unsigned n_miss = 0; uint64_t b_miss = pkg_evict_idle_budget(&n_miss, PKG_IDLE_DS, 0);
        CHECK("NvPkg with stored_missed is not evicted", n_miss == 0 && b_miss == 0 && tex_get(t[0].serial) != nil);
        // Once !stored_missed and stored_fence <= g_done: MUST evict and fire cold evict hook
        pk0->stored_missed = 0; pk0 = nil;
        g_hook_calls = 0; g_hook_mem = 0; g_hook_size = 0; g_hook_w = 0; g_hook_h = 0;
        nvn_mtl_set_cold_evict_hook(test_cold_hook);
        unsigned n_sync = 0; uint64_t b_sync = pkg_evict_idle_budget(&n_sync, PKG_IDLE_DS, 0);
        nvn_mtl_set_cold_evict_hook(NULL);
        CHECK("gsb_swz-synced NvPkg is evicted and triggers cold_evict_hook", n_sync == 1 && b_sync > 0 && tex_get(t[0].serial) == nil && g_hook_calls == 1 && g_hook_mem == (uint64_t)(uintptr_t)t[0].mem && g_hook_w == 256 && g_hook_h == 256);
        CHECK("synced gws_span retired on eviction so future reload is not poisoned", !gws_owned((uintptr_t)t[0].mem, (uintptr_t)t[0].mem + t[0].L.size));
    }

    // Wave 2A Test 3: Sub-16 KB gws_span does not permanently poison a reused NvPkg address
    // (cleared by CPU write to the sub-16 KB bytes and by has_layout pkg_upload_(), while neighbour writes preserve gws_owned).
    {
        uintptr_t pg = (uintptr_t)getpagesize();
        uintptr_t sub_off = (one / 2) + (64u << 10);   // page-aligned, disjoint from sm
        tex_t sub = {.magic = MAGIC('T', 'E', 'X', 0), .has_layout = 1, .serial = 88301, .pool = &pool, .mem = mem + sub_off, .off = (int64_t)sub_off};
        sub.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 16, .height = 16, .depth = 1, .levels = 1, .samples = 1};
        nvn_tex_layout(&sub.d, &sub.L);   // 8 KB (< 16 KB)
        CHECK("fixture sub-16 KB texture < page size", sub.L.size < pg);
        dm_guest_write_prepare(sub.mem, sub.L.size);
        memset(sub.mem, 0x11, sub.L.size);
        // Case 3a: GPU writes sub-16 KB span (on a dirty-protected NvPkg page); neighbour in same 16 KB page writes -> gws_owned stays 1;
        // then CPU writes sub's own bytes -> gws_owned clears to 0!
        nvn_dirty_protect(sub.mem, pg);
        mtl_tex_gpu_written(&sub);
        CHECK("sub-16 KB gws_span starts GPU-owned", gws_owned((uintptr_t)sub.mem, (uintptr_t)sub.mem + sub.L.size));
        dm_guest_write_prepare((uint8_t *)sub.mem + sub.L.size, pg - sub.L.size);
        memset((uint8_t *)sub.mem + sub.L.size, 0x22, pg - sub.L.size);
        CHECK("neighbour write in same 16 KB page preserves sub-16 KB gws_owned", gws_owned((uintptr_t)sub.mem, (uintptr_t)sub.mem + sub.L.size));
        nvn_dirty_protect(sub.mem, pg);
        dm_guest_write_prepare(sub.mem, sub.L.size);
        memset(sub.mem, 0x33, sub.L.size);
        CHECK("CPU write to sub-16 KB span's own bytes clears gws_owned", !gws_owned((uintptr_t)sub.mem, (uintptr_t)sub.mem + sub.L.size));
        // Case 3b: Old sub-16 KB gws_span from a prior texture is cleared when a new has_layout NvPkg uploads at that address
        tex_t prior = sub; prior.serial = 88300;
        mtl_tex_gpu_written(&prior);
        CHECK("prior sub-16 KB span is GPU-owned", gws_owned((uintptr_t)sub.mem, (uintptr_t)sub.mem + sub.L.size));
        mtl_tex_init(&sub); mtl_reg_tex(ID0 + NT + 1, &sub, NULL);
        ((uint32_t *)g_seen_buf.contents)[(ID0 + NT + 1) / 32] |= 1u << ((ID0 + NT + 1) % 32);
        CHECK("reused sub-16 KB NvPkg uploads cleanly", entry(ID0 + NT + 1, NULL) != dummy && [tex_get(sub.serial) isKindOfClass:[NvPkg class]]);
        CHECK("pkg_upload_ of has_layout NvPkg clears stale sub-16 KB gws_span", !gws_owned((uintptr_t)sub.mem, (uintptr_t)sub.mem + sub.L.size));
        g_tu_now += PKG_IDLE_DS + 20;
        uint32_t old_sub = g_tu_now - PKG_IDLE_DS - 10;
        g_treg[ID0 + NT + 1].used = old_sub; ((NvPkg *)tex_get(sub.serial))->used_tu = old_sub;
        unsigned n_sub = 0;
        CHECK("reused sub-16 KB NvPkg is evictable", pkg_evict_idle_budget(&n_sub, PKG_IDLE_DS, 0) > 0 && n_sub >= 1 && tex_get(sub.serial) == nil);
        mtl_reg_tex(ID0 + NT + 1, NULL, NULL); mtl_tex_release(&sub);
    }

    // Wave 2A Test 4: mtl_ws_guard() trims upload staging + progressively decays idle_ds (down to 0) to reach target,
    // and CPU-visible COMPRESSIBLE GPU-only targets are registered for tu_pass() + cold INIT_FILL eviction.
    {
        // Reload t[0] and t[1] and keep all live NvPkgs fresh (only 20 ds old, below normal 150 ds threshold!)
        ((uint32_t *)g_seen_buf.contents)[ID0 / 32] |= 1u << (ID0 % 32);
        ((uint32_t *)g_seen_buf.contents)[(ID0 + 1) / 32] |= 1u << ((ID0 + 1) % 32);
        CHECK("ID0 reloaded for progressive ws_guard check", entry(ID0, NULL) != dummy && entry(ID0 + 1, NULL) != dummy);
        // Create an upload staging block in an idle slot so ws_guard trims it too
        size_t up_off = 0;
        mtl_sub_begin();
        up_begin(); (void)up_alloc(1 << 20, &up_off); up_flush();
        finish();
        int has_up_blk = 0; for (int s = 0; s < 3; s++) has_up_blk += g_up_slot_blk[s] != nil;
        CHECK("upload slot holds a staging block before ws_guard", has_up_blk >= 1);

        // Also create a cold TEX_META_INIT_FILL texture and two overlapping CPU-visible COMPRESSIBLE GPU-only targets
        size_t if_off = one + (one / 2), rt_off = 2 * one + (one / 2);
        tex_t if_tex = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 88401, .pool = &pool, .mem = mem + if_off, .off = (int64_t)if_off};
        if_tex.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 256, .height = 256, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE};
        nvn_tex_layout(&if_tex.d, &if_tex.L);
        dm_guest_write_prepare(if_tex.mem, if_tex.L.size);
        memset(if_tex.mem, 0x77, if_tex.L.size);
        mtl_tex_init(&if_tex);
        tex_t rt_a = {.magic = MAGIC('T', 'E', 'X', 0), .serial = 88402, .pool = &pool, .mem = mem + rt_off, .off = (int64_t)rt_off};
        rt_a.d = (nvn_texdesc){.target = NVN_TEXTURE_TARGET_2D, .format = NVN_FORMAT_RGBA8, .width = 128, .height = 128, .depth = 1, .levels = 1, .samples = 1, .flags = NVN_TEXTURE_FLAGS_COMPRESSIBLE};
        nvn_tex_layout(&rt_a.d, &rt_a.L);
        dm_guest_write_prepare(rt_a.mem, rt_a.L.size);
        memset(rt_a.mem, 0, rt_a.L.size);
        tex_t rt_b = rt_a; rt_b.serial = 88403; rt_b.d.format = NVN_FORMAT_R32F; nvn_tex_layout(&rt_b.d, &rt_b.L);
        mtl_tex_init(&rt_a); mtl_tex_init(&rt_b);

        mtl_sub_begin();
        id<MTLTexture> mt_if = tex_mtl(&if_tex);
        id<MTLTexture> mt_rta = tex_mtl(&rt_a);
        tu_wrote(mt_rta);
        CHECK("CPU-visible COMPRESSIBLE GPU-only target is registered in g_tu", mt_rta && tu_use_of(mt_rta, &(own_use){0}));
        CHECK("INIT_FILL texture recorded in TEX_META_INIT_FILL", mt_if && ((NvTexMeta *)objc_getAssociatedObject(mt_if, &g_tex_meta_key))->kind == TEX_META_INIT_FILL);
        finish();

        // Draw rt_b over rt_a's bytes in a later submission, then run tu_pass after TU_IDLE
        g_tu_now += 10;
        mtl_sub_begin();
        id<MTLTexture> mt_rtb = tex_mtl(&rt_b);
        tu_wrote(mt_rtb);
        finish();
        for (int s = 0; s <= ALIAS_IDLE; s++) { mtl_sub_begin(); finish(); }
        g_tu_now += TU_IDLE + 5;
        g_tu_last = g_tu_now - 10;
        tu_pass();
        CHECK("CPU-visible COMPRESSIBLE RT drawn over and idle is reclaimed by tu_pass", tex_get(rt_a.serial) == nil && tex_get(rt_b.serial) != nil);

        // Set ages for progressive ws_guard: t[0] and if_tex are only 20 ds old (would NOT be evicted at 150/80/40 ds, WILL be evicted at 10/0 ds!)
        g_tu_now += 20;
        uint32_t age20 = g_tu_now - 20;
        g_treg[ID0].used = age20; { NvPkg *p0 = tex_get(t[0].serial); if (p0) p0->used_tu = age20; }
        g_treg[ID0 + 1].used = g_tu_now; { NvPkg *p1 = tex_get(t[1].serial); if (p1) p1->used_tu = g_tu_now; }
        init_fill_stamp(mt_if, age20, 0);
        mt_if = nil; mt_rta = nil; mt_rtb = nil;

        int saved_wsg = g_wsg_mb;
        uint32_t saved_wsg_last = g_wsg_last;
        uint64_t wsg_trims0 = atomic_load(&g_wsg_trims);
        g_wsg_mb = 1;   // force target (1 MB) < currentAllocatedSize
        g_wsg_last = 0;
        mtl_ws_guard();
        g_wsg_mb = saved_wsg;
        g_wsg_last = saved_wsg_last;

        int up_after = 0; for (int s = 0; s < 3; s++) up_after += g_up_slot_blk[s] != nil;
        CHECK("mtl_ws_guard trims upload staging blocks", up_after == 0);
        CHECK("mtl_ws_guard progressively decays idle_ds to evict 20 ds cold NvPkg and cold INIT_FILL", atomic_load(&g_wsg_trims) == wsg_trims0 + 1 && tex_get(t[0].serial) == nil && tex_get(if_tex.serial) == nil);
        CHECK("routine target mtl_ws_guard preserves 0 ds active NvPkg", tex_get(t[1].serial) != nil);

        // Verify g_up_src_copy_blk survives routine target trims (!emerg) and is reclaimed on explicit drop (emerg / mem_trim).
        g_up_src_copy_blk[0] = [g_dev newBufferWithLength:UP_SRC_COPY_BLOCK options:MTLResourceStorageModeShared | MTLResourceCPUCacheModeWriteCombined];
        if (g_up_src_copy_blk[0]) res_add(g_up_src_copy_blk[0]);
        res_commit();
        unsigned sc_un = 0;
        up_slot_trim(&sc_un, 1, 0);
        CHECK("routine trim keeps g_up_src_copy_blk warm", g_up_src_copy_blk[0] != nil);
        up_slot_trim(&sc_un, 1, 1);
        res_commit();
        CHECK("pressure/emergency trim reclaims g_up_src_copy_blk", g_up_src_copy_blk[0] == nil && sc_un >= 1);
        mtl_tex_release(&if_tex); mtl_tex_release(&rt_a); mtl_tex_release(&rt_b);
    }

    // Wave 2A Test 5: Mixed pools >= BIG_MIN (32 MB) are chunked and wire only touched chunks, not untouched texture pages.
    {
        size_t msz = 32u << 20;   // exactly BIG_MIN
        uint8_t *mm = mmap(NULL, msz, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0);
        CHECK("32 MB mixed pool mmapped", mm != MAP_FAILED);
        if (mm != MAP_FAILED) {
            int nb0 = g_nbig, np0 = g_npool;
            mtl_pool_add(mm, msz);
            CHECK("32 MB mixed pool enters g_big chunked without wiring whole pool", g_nbig == nb0 + 1 && g_npool == np0);
            void *mb = NULL; uint64_t mo = 0;
            CHECK("UBO lookup in stride 0 succeeds", mtl_addr((uint64_t)(uintptr_t)mm + 64, 256, &mb, &mo));
            id<MTLBuffer> chunk = (__bridge id<MTLBuffer>)mb;
            CHECK("chunk buffer covers <= 2 * BIG_S (not entire 32 MB)", chunk && chunk.length <= 2u * BIG_S && chunk.length < msz);
            pthread_mutex_lock(&g_mu);
            uint64_t wired = pool_wired_bytes_locked((uintptr_t)mm, (uintptr_t)mm + msz);
            int untouched_chunk = pool_peek((uint64_t)(uintptr_t)(mm + (24u << 20)));
            pthread_mutex_unlock(&g_mu);
            CHECK("untouched upper texture pages remain unchunked and unwired", untouched_chunk == -1 && wired < msz);
            mtl_pool_del(mm); mtl_drain();
            munmap(mm, msz);
        }
    }

    mtl_tex_unpin(t[3].serial);
    for (int i = 0; i < NT; i++) { mtl_reg_tex(ID0 + i, NULL, NULL); mtl_tex_release(&t[i]); }
    mtl_drain(); mtl_alias_drop_pool(&pool); nvn_dirty_remove_range(mem); mtl_pool_del(mem); mtl_drain(); free(mem);
    printf("t_pkg_evict: %d checks, %d failed\n", checks, failed); return failed != 0;
} }
