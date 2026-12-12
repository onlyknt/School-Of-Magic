// Unreal console variables found by their registered names: opt-in rendering overrides and the texture streaming pool the profile's ue_texture_pool raises.
// The rewriter finds each TAutoConsoleVariable the host may write in main (dm/tools/ue_cvar.py: its static constructor's registration, in any Unreal 4 / 5 build) and names it in main's
// fixups (UE_CVAR:<name>); the object holds at +0x10 the pointer to the variable's value, the game thread's copy, then the render thread's. Called on every present (hle_nvn.c)
#include "hle.h"
#include <mach/mach.h>
#include <TargetConditionals.h>
#include <ctype.h>
#include <math.h>

static int rd(uint64_t a, void *out, size_t n) { vm_size_t got = 0; return a >= 0x1000 && vm_read_overwrite(mach_task_self(), (vm_address_t)a, n, (vm_address_t)out, &got) == KERN_SUCCESS && got == n; }

// main's offset of the TAutoConsoleVariable registered under `name`, 0 if the rewriter found none (not an Unreal main, not one of ue_cvar.py's NAMES, or registered at two objects)
uint64_t dm_ue_cvar(const char *name) {
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main"))
        for (int k = 0; k < g_mod[i].n_ue_cvar; k++) if (!strcmp(g_mod[i].ue_cvar[k].name, name)) return g_mod[i].ue_cvar[k].off;
    return 0;
}

// These are value overrides, not scalability-group commands: no console callbacks or sinks are invoked.
// In particular, density changes may need a new scene / foliage rebuild, and only density-scalable foliage participates.
// Unset or "default" leaves the game's value untouched; zero is a real override where allowed. Read once at the first present.
// Values have two 32-bit copies, like the texture pool below. Float variables must be written as IEEE float bits, not integers.
typedef struct {
    const char *env, *name;
    double min, max;
    int integer, enabled, nlog;
    uint64_t off;
    uint32_t bits;
} ue_render_override;
static ue_render_override g_ue_render[] = {
    {.env = "DM_UE_VIEW_DISTANCE_SCALE", .name = "r.ViewDistanceScale", .min = 0, .max = 10},
    {.env = "DM_UE_FOLIAGE_DENSITY_SCALE", .name = "foliage.DensityScale", .min = 0, .max = 1},
    {.env = "DM_UE_FOLIAGE_LOD_DISTANCE_SCALE", .name = "foliage.LODDistanceScale", .min = 0.01, .max = 10},
    {.env = "DM_UE_STATIC_MESH_LOD_DISTANCE_SCALE", .name = "r.StaticMeshLODDistanceScale", .min = 0.01, .max = 10},
    {.env = "DM_UE_SHADOW_QUALITY", .name = "r.ShadowQuality", .min = 0, .max = 5, .integer = 1},
    {.env = "DM_UE_SHADOW_DISTANCE_SCALE", .name = "r.Shadow.DistanceScale", .min = 0, .max = 10},
    // the launcher Dev tab's per-group headline variables (values from the game's DefaultScalability.ini)
    {.env = "DM_UE_POPULATION_DENSITY_SCALE", .name = "pm.PopulationDensityScale", .min = 0, .max = 4},
    {.env = "DM_UE_STATION_WALKERS", .name = "SplineTraffic.MaxStationWalkers", .min = 0, .max = 500, .integer = 1},
    {.env = "DM_UE_STATION_WALKER_DISTANCE", .name = "SplineTraffic.MaxStationDistance", .min = 0, .max = 500},   // float in the game (30.0), unlike MaxStationWalkers
    {.env = "DM_UE_SEAT_FILLER_T3_SCALE", .name = "SeatFiller.PerTickerT3Scale", .min = 0, .max = 4},
    {.env = "DM_UE_SEAT_FILLER_T4_SCALE", .name = "SeatFiller.PerTickerT4Scale", .min = 0, .max = 4},
    {.env = "DM_UE_AA_QUALITY", .name = "r.PostProcessAAQuality", .min = 0, .max = 6, .integer = 1},
    {.env = "DM_UE_BLOOM_QUALITY", .name = "r.BloomQuality", .min = 0, .max = 5, .integer = 1},
    {.env = "DM_UE_EMITTER_SPAWN_SCALE", .name = "r.EmitterSpawnRateScale", .min = 0, .max = 4},
    {.env = "DM_UE_MATERIAL_QUALITY", .name = "r.MaterialQualityLevel", .min = 0, .max = 3, .integer = 1},
    {.env = "DM_UE_CLOUD_QUALITY", .name = "r.AvaVolumetricClouds.Quality", .min = 0, .max = 5, .integer = 1},
    {.env = "DM_UE_SHADOW_MAX_RESOLUTION", .name = "r.Shadow.MaxResolution", .min = 0, .max = 8192, .integer = 1},
};
// UE4 EMaterialQualityLevel::Type is NON-MONOTONIC: 0=Low, 1=High, 2=Medium, 3=Epic. The Switch 2
// cook contains only 0 (Handheld Low) and 2 (Docked Medium) permutations - confirmed on device by
// forcing DM_UE_MATERIAL_QUALITY=0 with full color intact - while 1 and 3 were stripped and fall
// back to WorldGridMaterial grey checkerboard. Clamp anything but 0/2 back to the stock Medium (2),
// so a manual env.txt value can never inject an uncooked tier.
static int sanitize_ue_material_quality(int req) {
    if (req == 0 || req == 2) return req;
    LOG("main: clamping DM_UE_MATERIAL_QUALITY %d -> 2 (Switch cook only has 0/Low and 2/Medium)", req);
    return 2;
}
static void ue_render_tick(void) {
    static int initialized, active;
    if (!initialized) {
        initialized = 1;
        for (size_t i = 0; i < sizeof g_ue_render / sizeof *g_ue_render; i++) {
            ue_render_override *o = &g_ue_render[i];
            const char *e = getenv(o->env);
            if (!e || !strcmp(e, "default")) continue;
            char *end;
            errno = 0;
            double v = strtod(e, &end);
            int empty = end == e;
            while (isspace((unsigned char)*end)) end++;
            if (empty || *end || errno || !isfinite(v) || v < o->min || v > o->max || (o->integer && v != (int32_t)v)) {
                LOG("[RED] %s: expected %s in [%g, %g] or default; override ignored", o->env, o->integer ? "an integer" : "a finite number", o->min, o->max);
                continue;
            }
            o->off = dm_ue_cvar(o->name);
            if (!o->off) {
                LOG("[RED] %s: Unreal %s not found in main's fixups; rewrite main with the updated ue_cvar.py; override ignored", o->env, o->name);
                continue;
            }
            if (o->integer && !strcmp(o->name, "r.MaterialQualityLevel")) v = sanitize_ue_material_quality((int32_t)v);
            if (o->integer) o->bits = (uint32_t)(int32_t)v;
            else { float f = (float)v; memcpy(&o->bits, &f, sizeof f); }
            o->enabled = 1; active = 1;
            LOG("main: Unreal %s at main+%#llx, override %g (%s)", o->name, (unsigned long long)o->off, v, o->env);
        }
    }
    if (!active) return;
    module_t *m = NULL;
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) { m = &g_mod[i]; break; }
    if (!m || !m->base) return;
    for (size_t i = 0; i < sizeof g_ue_render / sizeof *g_ue_render; i++) {
        ue_render_override *o = &g_ue_render[i];
        uint64_t val;
        if (!o->enabled) continue;
        // Refuse a malformed fixup before reading the object's value pointer. The object may not be constructed yet.
        if (o->off > m->size || m->size - o->off < 0x10 + sizeof val ||
            !rd((uint64_t)(uintptr_t)(m->base + o->off + 0x10), &val, sizeof val) || !val ||
            val % sizeof(uint32_t) || val > UINT64_MAX - 2 * sizeof(uint32_t)) continue;
        for (int c = 0; c < 2; c++) {
            uint32_t cur, *p = (uint32_t *)(uintptr_t)(val + c * sizeof(uint32_t));
            if (!rd((uint64_t)(uintptr_t)p, &cur, sizeof cur) || cur == o->bits) continue;
            dm_guest_write_prepare(p, sizeof *p); __atomic_store_n(p, o->bits, __ATOMIC_RELAXED);
            if (o->nlog < 4) {
                double before, after;
                if (o->integer) { before = (int32_t)cur; after = (int32_t)o->bits; }
                else { float a, b; memcpy(&a, &cur, sizeof a); memcpy(&b, &o->bits, sizeof b); before = a; after = b; }
                o->nlog++;
                LOG("main: Unreal %s (%s thread) %g → %g (%s)", o->name, c ? "render" : "game", before, after, o->env);
            }
        }
    }
}

// ue_texture_pool: r.Streaming.PoolSize, the megabytes Unreal's texture streamer keeps resident; past it the streamer drops the top mips of the textures in view. The game's
// device profile sets it (DRAGON QUEST VII Reimagined: 200 on the Switch, 1000 on Windows) and the streaming manager reads it again whenever it changes. The host raises a smaller
// value the game sets to the target, whenever the game sets it back; a larger one, or -1 (no pool size: the engine sizes its pool otherwise), stays. The profile key applies on the
// Mac; on iOS only DM_UE_TEXTURE_POOL turns it on (Documents/env.txt), until an iPhone run shows the memory fits. DM_UE_TEXTURE_POOL=0 leaves the game's value.
// DM_UE_TEXTURE_POOL_MAX caps r.Streaming.PoolSize from above (clamping larger or -1 values down to the cap) to keep Unreal's streaming pool within tight device memory limits.
void dm_ue_cvar_tick(void) {
    ue_render_tick();
    static int state = -1, target, cap, nlog; static uint64_t obj_off; static const char *src, *csrc;
    if (!state) return;
    if (state < 0) {
        state = 0;
        const char *e = getenv("DM_UE_TEXTURE_POOL");
        const char *ecap = getenv("DM_UE_TEXTURE_POOL_MAX");
        target = e ? atoi(e) : TARGET_OS_IPHONE ? 0 : DM_GAME_UE_TEXTURE_POOL; src = e ? "DM_UE_TEXTURE_POOL" : "game profile ue_texture_pool";
        cap = ecap ? atoi(ecap) : 0; csrc = "DM_UE_TEXTURE_POOL_MAX";
        if (cap > 0 && target > cap) target = cap;
        if (target <= 0 && cap <= 0) { if (DM_GAME_UE_TEXTURE_POOL) LOG("main: Unreal r.Streaming.PoolSize left as the game sets it (%s)", e ? src : "iOS without DM_UE_TEXTURE_POOL"); return; }
        obj_off = dm_ue_cvar("r.Streaming.PoolSize");
        if (!obj_off) { LOG("[RED] main: Unreal r.Streaming.PoolSize not found in main by the rewriter (ue_cvar.py; %s %d MB not applied)", target > 0 ? src : csrc, target > 0 ? target : cap); return; }
        if (target > 0 && cap > 0) LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, clamped to [%d, %d] MB (%s / %s)", (unsigned long long)obj_off, target, cap, src, csrc);
        else if (cap > 0) LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, capped at %d MB (%s)", (unsigned long long)obj_off, cap, csrc);
        else LOG("main: Unreal r.Streaming.PoolSize at main+%#llx, raised to %d MB (%s)", (unsigned long long)obj_off, target, src);
        state = 1;
    }
    uint8_t *base = NULL;
    for (int i = 0; i < g_nmod; i++) if (!strcmp(g_mod[i].name, "main")) base = g_mod[i].base;
    uint64_t val;
    if (!base || !rd((uint64_t)(uintptr_t)(base + obj_off + 0x10), &val, sizeof val) || !val) return;   // not created yet
    for (int c = 0; c < 2; c++) {
        int32_t cur, *p = (int32_t *)(uintptr_t)(val + 4 * (uint64_t)c);
        if (!rd((uint64_t)(uintptr_t)p, &cur, sizeof cur)) continue;
        if (cap > 0 && (cur > cap || cur < 0)) {
            dm_guest_write_prepare(p, sizeof *p); __atomic_store_n(p, cap, __ATOMIC_RELAXED);
            if (nlog < 8) { nlog++; LOG("main: Unreal r.Streaming.PoolSize (%s thread) %d → %d MB (%s)", c ? "render" : "game", cur, cap, csrc); }
        } else if (target > 0 && cur > 0 && cur < target) {
            dm_guest_write_prepare(p, sizeof *p); __atomic_store_n(p, target, __ATOMIC_RELAXED);
            if (nlog < 8) { nlog++; LOG("main: Unreal r.Streaming.PoolSize (%s thread) %d → %d MB (%s)", c ? "render" : "game", cur, target, src); }
        }
    }
}
