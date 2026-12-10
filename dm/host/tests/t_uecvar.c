// Unreal console variables named in main's fixups (dm_ue_cvar: the rewriter's ue_cvar.py finds them; dm/tools/tests/test_ue_cvar.py tests the search) and the texture pool raise
// (dm_ue_cvar_tick): the values the host raises, keeps and leaves, plus opt-in float/int rendering overrides, defaults and invalid inputs
#include "../hle_uecvar.c"
#include <assert.h>
#include <sys/mman.h>
#include <sys/wait.h>
#include <unistd.h>

static module_t test_modules[1];
module_t *g_mod = test_modules;
int g_nmod;
static int writes;
void dm_guest_write_prepare(void *p, size_t n) { (void)p; assert(n == 4); writes++; }

enum { SIZE = 0x30000 };
static void cvar(const char *name, uint64_t off) { strcpy(g_mod[0].ue_cvar[g_mod[0].n_ue_cvar].name, name); g_mod[0].ue_cvar[g_mod[0].n_ue_cvar++].off = off; }

static void check(int which) {
    uint8_t *base = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0); assert(base != MAP_FAILED);
    g_nmod = 1; strcpy(g_mod[0].name, "main"); g_mod[0].base = base; g_mod[0].size = SIZE;
    uint64_t obj = 0x205c8;
    cvar("t.MaxFPS", 0x20100);
    if (which != 1) cvar("r.Streaming.PoolSize", obj);                  // 1: the rewriter found no such variable (not registered, or registered twice)
    int32_t vals[2] = {200, 200};
    *(uintptr_t *)(base + obj + 0x10) = (uintptr_t)vals;
    if (which == 3) {
        unsetenv("DM_UE_TEXTURE_POOL");
        setenv("DM_UE_TEXTURE_POOL_MAX", "1000", 1);
        vals[0] = vals[1] = 2500;
        dm_ue_cvar_tick(); assert(vals[0] == 1000 && vals[1] == 1000 && writes == 2);
        dm_ue_cvar_tick(); assert(writes == 2);
        vals[0] = vals[1] = 600;
        dm_ue_cvar_tick(); assert(vals[0] == 600 && vals[1] == 600 && writes == 2);
        vals[0] = 3000; vals[1] = -1;
        dm_ue_cvar_tick(); assert(vals[0] == 1000 && vals[1] == 1000 && writes == 4);
        munmap(base, SIZE);
        return;
    }
    setenv("DM_UE_TEXTURE_POOL", which == 2 ? "0" : "1000", 1);
    if (which == 1) { assert(!dm_ue_cvar("r.Streaming.PoolSize")); dm_ue_cvar_tick(); assert(vals[0] == 200 && writes == 0); return; }
    if (which == 2) { dm_ue_cvar_tick(); assert(vals[0] == 200 && vals[1] == 200 && writes == 0); return; }
    assert(dm_ue_cvar("r.Streaming.PoolSize") == obj && dm_ue_cvar("t.MaxFPS") == 0x20100);
    assert(!dm_ue_cvar("r.Streaming.LimitPoolSizeToVRAM"));            // not named
    dm_ue_cvar_tick(); assert(vals[0] == 1000 && vals[1] == 1000 && writes == 2);
    dm_ue_cvar_tick(); assert(writes == 2);                            // already raised
    vals[0] = vals[1] = 200; dm_ue_cvar_tick(); assert(vals[0] == 1000 && writes == 4);   // the game set its device profile again
    vals[0] = 2000; vals[1] = -1; dm_ue_cvar_tick(); assert(vals[0] == 2000 && vals[1] == -1 && writes == 4);   // a larger pool and no pool size stay
    munmap(base, SIZE);
}

enum { RENDER_N = sizeof g_ue_render / sizeof *g_ue_render };
static uint32_t float_bits(float f) { uint32_t bits; memcpy(&bits, &f, sizeof bits); return bits; }
static void clear_env(void) {
    unsetenv("DM_UE_TEXTURE_POOL"); unsetenv("DM_UE_TEXTURE_POOL_MAX");
    for (size_t i = 0; i < RENDER_N; i++) unsetenv(g_ue_render[i].env);
}
// mode: 0 unset, 1 default, 2 override, 3 invalid, 4 missing fixup, 5 late construction, 6 bad offset, 7 texture-pool coexistence.
static void render_check(int mode, size_t setting, const char *value) {
    clear_env();
    setenv("DM_UE_TEXTURE_POOL", mode == 7 ? "1000" : "0", 1);
    uint8_t *base = mmap(NULL, SIZE, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0); assert(base != MAP_FAILED);
    g_nmod = 1; strcpy(g_mod[0].name, "main"); g_mod[0].base = base; g_mod[0].size = SIZE;
    uint32_t vals[RENDER_N][2], orig[RENDER_N];
    for (size_t i = 0; i < RENDER_N; i++) {
        uint64_t off = 0x20000 + i * 0x40;
        orig[i] = g_ue_render[i].integer ? 4 : float_bits(1.25f);
        vals[i][0] = vals[i][1] = orig[i];
        if (mode != 4 || i != setting) cvar(g_ue_render[i].name, mode == 6 && i == setting ? SIZE - 8 : off);
        *(uintptr_t *)(base + off + 0x10) = mode == 5 && i == setting ? 0 : (uintptr_t)vals[i];
        if (mode == 1) setenv(g_ue_render[i].env, "default", 1);
    }
    if (mode >= 2) setenv(g_ue_render[setting].env, value, 1);
    int32_t pool[2] = {200, 200};
    if (mode == 7) { cvar("r.Streaming.PoolSize", 0x21000); *(uintptr_t *)(base + 0x21010) = (uintptr_t)pool; }
    dm_ue_cvar_tick();
    if (mode == 5) {   // retry the pointer, not the once-only environment parsing
        assert(writes == 0);
        *(uintptr_t *)(base + 0x20010 + setting * 0x40) = (uintptr_t)vals[setting];
        dm_ue_cvar_tick();
    }
    int active = mode == 2 || mode == 5 || mode == 7;
    uint32_t expected = g_ue_render[setting].integer ? (uint32_t)strtol(value ? value : "0", NULL, 10) : float_bits(value ? strtof(value, NULL) : 0);
    for (size_t i = 0; i < RENDER_N; i++) {
        uint32_t want = active && i == setting ? expected : orig[i];
        assert(vals[i][0] == want && vals[i][1] == want);
    }
    assert(writes == (active ? 2 : 0) + (mode == 7 ? 2 : 0));
    if (mode == 7) assert(pool[0] == 1000 && pool[1] == 1000);
    int was = writes; dm_ue_cvar_tick(); assert(writes == was);   // no redundant writes
    if (active) {
        vals[setting][0] = vals[setting][1] = orig[setting];
        dm_ue_cvar_tick(); assert(writes == was + 2);   // game settings cannot silently undo an explicit override
        assert(vals[setting][0] == expected && vals[setting][1] == expected);
    }
    munmap(base, SIZE);
}
static void wait_child(pid_t p) {
    int status; assert(waitpid(p, &status, 0) == p); assert(WIFEXITED(status) && WEXITSTATUS(status) == 0);
}
static void run_render(int mode, size_t setting, const char *value) {
    pid_t p = fork(); assert(p >= 0);
    if (!p) { render_check(mode, setting, value); _exit(0); }
    wait_child(p);
}
int main(void) {
    // Each process starts the one-time lookup with fresh state, independent of the launching environment.
    clear_env();
    for (int i = 0; i < 4; i++) {
        pid_t p = fork(); assert(p >= 0);
        if (!p) { check(i); _exit(0); }
        wait_child(p);
    }
    run_render(0, 0, NULL); run_render(1, 0, NULL);
    for (size_t i = 0; i < RENDER_N; i++) {
        const char *v = g_ue_render[i].integer ? "2" : "0.5";
        run_render(2, i, v); run_render(4, i, v); run_render(5, i, v); run_render(6, i, v);
        run_render(3, i, "-1"); run_render(3, i, "100");
        char lo[32], hi[32];
        snprintf(lo, sizeof lo, "%g", g_ue_render[i].min); snprintf(hi, sizeof hi, "%g", g_ue_render[i].max);
        run_render(2, i, lo); run_render(2, i, hi);
    }
    for (size_t i = 0; i < RENDER_N; i++) {
        const char *bad[] = {"", "junk", "0.5junk", "nan", "inf", "1e999", "1e-999"};
        for (size_t j = 0; j < sizeof bad / sizeof *bad; j++) run_render(3, i, bad[j]);
        if (g_ue_render[i].integer) run_render(3, i, "2.5");
    }
    run_render(2, 0, " 0.5 "); run_render(7, 0, "0.5");
    puts("Unreal CVars: texture pool; rendering defaults, float/int overrides, bounds, invalid inputs, missing fixups, late construction and reapplication passed");
}
