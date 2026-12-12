// The NVN resource owner: nvn_owner.h says what it holds, what a lookup returns and the lock order. Moved from nvn_mtl.m (the serial tables, the sharing table, the change
// generation, retirement's eligibility).
#import <Metal/Metal.h>
#include "nvn_owner.h"
#include "nvn_tex.h"
#include "../../host/dm.h"
#include <mach/mach.h>
#include <os/lock.h>

#define ODIE(...) do { dm_log("[dm] [nvn-mtl] FATAL " __VA_ARGS__); abort(); } while (0)

pthread_mutex_t g_smu = PTHREAD_MUTEX_INITIALIZER;

// The change generation of what serials resolve to: +1 when an entry is added, replaced or removed, a shared texture goes or is renamed, or the replay layer changes what a serial's
// object stands for (a packaged texture's upload replaced, own_note / own_epoch). Downstream caches (texture views, programs, pool tables) record it at fetch time and use what they
// fetched while it is unchanged. Which serial each change was about is recorded by generation in g_ser_log[SER_LOG] (own_note_at) for both the texture ID cache (ser_sync) and the
// pool tables (pool_walk, img_pool_gpu): a change with no note (own_epoch: an upgrade, a pool's shared textures dropped, an upload lost) or one the ring has overwritten leaves its
// generation absent, sending every texture ID down the slow path or rebuilding the pool table whole. Under g_snote_lk (taken under g_smu or alone, never the other way)
_Atomic uint64_t g_ser_gen = 1;
_Atomic uint64_t g_ser_live_gen = 1;   // Wave 13N: only live-resolution changes (see nvn_owner.h); own_note_live/own_epoch bump it
static os_unfair_lock g_snote_lk = OS_UNFAIR_LOCK_INIT;
typedef struct { uint64_t gen, serial; } ser_lnote;
static ser_lnote g_ser_log[SER_LOG];
void own_note(uint64_t serial) {
    os_unfair_lock_lock(&g_snote_lk);
    uint64_t g = atomic_fetch_add(&g_ser_gen, 1) + 1; g_ser_log[g % SER_LOG] = (ser_lnote){g, serial};
    os_unfair_lock_unlock(&g_snote_lk);
}
_Atomic uint64_t g_live_ser_why[7];   // Wave 13O: own_note_live/own_epoch firings by site (see nvn_owner.h)
static void own_note_live_w(uint64_t serial, int why) {
    os_unfair_lock_lock(&g_snote_lk);
    uint64_t g = atomic_fetch_add(&g_ser_gen, 1) + 1; g_ser_log[g % SER_LOG] = (ser_lnote){g, serial};
    atomic_fetch_add_explicit(&g_ser_live_gen, 1, memory_order_relaxed);
    atomic_fetch_add_explicit(&g_live_ser_why[why], 1, memory_order_relaxed);
    os_unfair_lock_unlock(&g_snote_lk);
}
void own_note_live(uint64_t serial) { own_note_live_w(serial, 2); }   // Wave 13O: external callers (bucket 2: epoch/other)
void own_epoch(void) { atomic_fetch_add(&g_ser_gen, 1); atomic_fetch_add_explicit(&g_ser_live_gen, 1, memory_order_relaxed); atomic_fetch_add_explicit(&g_live_ser_why[2], 1, memory_order_relaxed); }   // Wave 13N: an unnamed change may rename a live resolution; Wave 13O: bucket 2
int own_note_at(uint64_t gen, uint64_t *serial) {
    os_unfair_lock_lock(&g_snote_lk); const ser_lnote *sn = &g_ser_log[gen % SER_LOG]; int known = sn->gen == gen; if (known) *serial = sn->serial; os_unfair_lock_unlock(&g_snote_lk);
    return known;
}
static nvn_hmap g_by_serial = {.klen = 8};     // Serial → MTLTexture / NvPkg / NvProg
// How many entries of g_by_serial hold each object (key: its address; a view's parents too, count_add), kept by every writer of g_by_serial (serial_put, serial_del, tex_put, the upgrade's in-place
// replacement), so alias_take_over asks whether a live texture object still resolves to a shared texture in one lookup. It walked the serial table's whole capacity for
// each candidate instead: in Ocarina of Time's cutscenes, with about 7,500 serials and thousands of shared textures, that walk was the submit thread's hottest function and
// frames took up to a second. An entry holds its object (CFBridgingRetain), so a counted address cannot be reused while counted. Under g_smu
static nvn_hmap g_by_serial_held = {.klen = sizeof(uintptr_t)};
// The same count for the ghost table (g_ghost, finalized serials a replayed record still resolves; tex_put and the upgrade's in-place replacement write it)
static nvn_hmap g_ghost_held = {.klen = sizeof(uintptr_t)};
// Texture serials owned by a live NVN texture object (TextureInitialize until Finalize or re-initialization, hle_nvn.c). Command records and texture pool registrations snapshot the
// texture object (tex_snap in hle_nvn.c, mtl_reg_tex), so replay can resolve a texture the game has already finalized: Breath of the Wild records each frame's transient render targets
// (the HUD captures, the 640x360 half-resolution buffers) and finalizes their objects before it submits. Those serials went back into g_by_serial and stayed there for good, as no second
// Finalize comes: about 10 a frame, 200,000 after an hour in the first shrine. A dead serial resolves through g_ghost instead, so a record replayed again soon still finds its texture.
// So does a registered ID whose texture the game finalized (a retired registration): its view goes at the end of each submission (treg_finish_submission in nvn_mtl.m) and the next
// one resolves it again. The table was a ring of NGHOST (512) whose oldest entry went when a new one came, whatever its use: while Ocarina of Time streams an area in, or rides into
// Hyrule Field, its pools name thousands of finalized textures at once, so each resolution evicted one the next would need, whose note sent its ID to be resolved again, and the ring
// never settled (3.7 million puts in 300 frames at an area transition, frames of 100-490 ms on the submit thread; up to 43 million in a window and 10-25 fps for minutes in
// GitHub issue #2213). The table is now kept by use: each entry's last lookup or put (frame and submission) in a list from least to most recently used, and past NGHOST entries
// the least recently used goes only once it is idle (GHOST_IDLE frames or GHOST_IDLE_SUBS submissions without a use: ghost_trim), so a working set larger than NGHOST stays while
// it is used and the table is back at NGHOST once it idles. Frames, not submissions alone: that game makes about 25 submissions a frame, and a window of 16 submissions left
// 99.6 % of the evictions coming back within a frame (PR #2389)
static nvn_hmap g_tex_live = {.klen = 8};   // serial → the texture object it was initialized in (mtl_tex_release), under g_smu
// The live texture serials of each memory pool, from TextureInitialize to the Finalize that ends the texture (own_tex_live_put_locked, own_tex_end_locked): a pool's Finalize ends
// the entries of exactly the textures made on its storage (own_pool_finalize_locked). The pool is recorded at initialization, so nothing here reads the game's texture object later
// (the game may have freed it). Under g_smu
static nvn_hmap g_tex_pool = {.klen = 8};                   // serial → its pool
static nvn_hmap g_pool_tex = {.klen = sizeof(uintptr_t)};   // pool → CFMutableSetRef of its live serials (as pointer-sized values; a serial is never 0)
static void pool_tex_del(uint64_t serial) {
    void *p = nvn_hm_del(&g_tex_pool, &serial); if (!p) return;
    uintptr_t pk = (uintptr_t)p; CFMutableSetRef set = nvn_hm_get(&g_pool_tex, &pk); if (!set) return;
    CFSetRemoveValue(set, (const void *)(uintptr_t)serial);
    if (!CFSetGetCount(set)) { nvn_hm_del(&g_pool_tex, &pk); CFRelease(set); }
}
static nvn_hmap g_ghost = {.klen = 8}; static uint64_t g_ghost_puts;
typedef struct ghost_use { struct ghost_use *prev, *next; uint64_t serial, frame, sub; } ghost_use;   // a ghost entry's last use
static nvn_hmap g_ghost_use = {.klen = 8};    // serial → its ghost_use: the same serials as g_ghost
static ghost_use *g_ghost_lru, *g_ghost_mru;  // the list, least recently used first
// Deferred command descriptors and persistent bindings retain a texture serial independently of the guest descriptor and the bounded recently-finalized cache
typedef struct { unsigned refs; void *object; } tex_pin;
static nvn_hmap g_tex_pins = {.klen = 8}, g_tex_pin_objects = {.klen = sizeof(uintptr_t)};

int serial_table_holds(const void *o) { uintptr_t k = (uintptr_t)o; return nvn_hm_get(&g_by_serial_held, &k) != NULL; }
int entry_holds(const void *o) { uintptr_t k = (uintptr_t)o; return serial_table_holds(o) || (g_ghost_held.n && nvn_hm_get(&g_ghost_held, &k)); }
int tex_object_pinned(id o) { uintptr_t key = (uintptr_t)(__bridge void *)o; return o && nvn_hm_get(&g_tex_pin_objects, &key) != NULL; }
int own_object_free(id o) { pthread_mutex_lock(&g_smu); int r = !entry_holds((__bridge void *)o); pthread_mutex_unlock(&g_smu); return r; }
static CFMutableSetRef g_alias_set;   // the sharing table's textures (below)
// By address alone (no message to the object: gone_note may ask after the last reference went)
int own_holds_locked(const void *o) { uintptr_t k = (uintptr_t)o; return o && (entry_holds(o) || nvn_hm_get(&g_tex_pin_objects, &k) || (g_alias_set && CFSetContainsValue(g_alias_set, o))); }
// The objects that left their last holder, for the replay layer's view cache (own_gone_take_locked): noted where a count reaches zero (count_one) and where an object leaves the
// sharing table (alias_del, own_rename_locked). Past GONE_MAX the list stops and says so, and the taker checks everything it keeps. Under g_smu
enum { GONE_MAX = 65536 };
static const void **g_gone; static unsigned g_gone_n, g_gone_cap; static int g_gone_over;
static void gone_note(const void *o) {
    if (!o || g_gone_over || own_holds_locked(o)) return;
    if (g_gone_n == GONE_MAX) { g_gone_over = 1; return; }
    if (g_gone_n == g_gone_cap) {
        unsigned cap = g_gone_cap ? 2 * g_gone_cap : 256; const void **p = realloc(g_gone, cap * sizeof *p);
        if (!p) ODIE("the owner's released-object list");
        g_gone = p; g_gone_cap = cap;
    }
    g_gone[g_gone_n++] = o;
}
int own_gone_take_locked(const void *const **list, unsigned *n) {
    int over = g_gone_over; *list = g_gone; *n = g_gone_n; g_gone_n = 0; g_gone_over = 0;
    return over;
}

// Retirement eligibility. The replay layer retires a resource through its deferred-release queue (own_hook_drop(o, 0): out of the residency set once the submissions encoded up to
// then have completed), and asks here, once that completion has come, whether it may really leave (own_retire_locked): GPU completion says the work encoded before the retirement is
// done, not that no serial resolves to the object any more. Several entries can hold one texture that no table owns: at the GPU's first write over storage a packaged texture was
// taken from (cpu_unc_drop), every serial of the package gets the package's texture itself, live serials and finalized ones in the ghost table. The package's release and each
// holder's retired it, taking it out of the residency set while the others still drew with it: GPU address faults 15-45 minutes into Ocarina of Time, on 260x260 terrain tiles
// (GitHub issue #1326). So an object an entry (live, ghost or pin, or a view's parent) still holds waits here, retained, and the queue drops only its own reference; the last count
// of it going hands it back to the queue (retire_resume: own_hook_drop(o, 0), behind the submission then in flight, as the entries' last encodings may be in it), unless it is
// pinned or shared meanwhile (the sharing table retires its own). Who releases what: the queue entry's reference goes with the queue entry (the replay layer's drain, after the
// residency set's commit); the reference held here goes when the object is handed back; at quit nothing is drained (the process exits with both). Under g_smu
static nvn_hmap g_retire_wait = {.klen = sizeof(uintptr_t)};   // address → the retired object (retained) waiting for its last entry
static void retire_resume(const void *o) {
    uintptr_t k = (uintptr_t)o;
    if (!g_retire_wait.n || entry_holds(o)) return;
    void *v = nvn_hm_del(&g_retire_wait, &k); if (!v) return;
    id obj = CFBridgingRelease(v);
    if (!own_keeps_locked(obj)) own_hook_drop(obj, 0);
}
int own_retire_locked(id o) {
    if (!entry_holds((__bridge void *)o)) return 1;
    uintptr_t k = (uintptr_t)(__bridge void *)o;
    if (!nvn_hm_get(&g_retire_wait, &k)) nvn_hm_put(&g_retire_wait, &k, (void *)CFBridgingRetain(o));
    return 0;
}
static void count_one(nvn_hmap *m, const void *o, int d) {
    if (!o) return;
    uintptr_t k = (uintptr_t)o, n = (uintptr_t)nvn_hm_get(m, &k);
    if (d > 0) nvn_hm_put(m, &k, (void *)(n + 1));
    else if (n > 1) nvn_hm_put(m, &k, (void *)(n - 1));
    else if (n) { nvn_hm_del(m, &k); retire_resume(o); gone_note(o); }   // a slot written past these helpers (a test's table) was never counted: nothing to take away
}
// An entry that holds a view holds the textures the view is of and any backing pool buffer as well, and they are counted with it: an sRGB / linear twin's serial holds a view of the
// shared texture (tex_mtl_), and a buffer or linear texture holds its pool's buffer, so neither can leave the residency set while an entry still names it. Counted alone, a view left
// its parent looking unheld (GitHub issue #2125), and a buffer-backed texture left its replaced sparse-pool run buffer looking unheld (GitHub issue #3229). A texture's parent chain
// and backing buffer never change, so what an entry adds it takes away
static void count_add(nvn_hmap *m, const void *o, int d) {
    count_one(m, o, d);
    id t = (__bridge id)o;
    if (t && [t respondsToSelector:@selector(parentTexture)]) {
        id<MTLTexture> root = (id<MTLTexture>)t;
        for (id<MTLTexture> p = root.parentTexture; p; p = p.parentTexture) { root = p; count_one(m, (__bridge void *)p, d); }
        if ([root respondsToSelector:@selector(buffer)] && root.buffer) count_one(m, (__bridge void *)root.buffer, d);
    }
}
static void held_add(const void *o, int d) { count_add(&g_by_serial_held, o, d); }
static void ghost_held_add(const void *o, int d) { count_add(&g_ghost_held, o, d); }

// The sharing table. Textures shared by storage (non-packaged): key = memory pool + offset + texture description. An NVN texture object is only a descriptor; an object rebuilt over the
// same storage with the same description is the same texture; SMBW rebuilds its transient render targets on new objects every frame and never Finalizes them, so building one per serial
// leaked about 13 MB of GPU memory per frame. Textures here are kept resident by the sharing table, and when the serial table replaces / deletes them it only drops its reference
// (own_hook_drop keeping it resident), never removing them from the residency set. Entries go when their pool is finalized (own_pool_finalize_locked) or another texture takes over
// their storage (alias_take_over). Under g_smu
static nvn_hmap g_alias = {.klen = sizeof(alias_key)};
// The shared textures by where their storage lies, for alias_take_over and the image families' owner lookup (own_alias_at_locked): {pool, 64 KB cell of the pool} → the entries whose
// bytes reach into that cell, each with its end. It walked g_alias's whole capacity for every texture made instead: Mario Golf: Super Rush's All-Star Summit registers 134,400 textures
// and makes about 90,000 of them as the course loads, each walk 131,072 slots with a layout and a lookup per entry of the pool, and the load had not finished after 12 minutes on one
// core. An entry lies in every cell its bytes reach, so one of 8 MB is in 128 of them. Kept by alias_put and alias_del, the only writers of g_alias's keys (an upgrade replaces a value in place)
typedef struct { alias_key k; int64_t end; } alias_ent;
typedef struct { uint32_t n, cap; alias_ent e[]; } alias_cell;
static nvn_hmap g_alias_cells = {.klen = 16};
static void alias_index(const alias_key *k, int add) {
    nvn_texlayout L; nvn_tex_layout(&k->d, &L);
    int64_t end = k->off + (int64_t)L.size, c1 = (end > k->off ? end - 1 : k->off) >> ALIAS_CELL;
    for (int64_t c = k->off >> ALIAS_CELL; c <= c1; c++) {
        uint64_t ck[2] = {k->pool, (uint64_t)c}; alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
        uint32_t i = 0; if (v) for (; i < v->n; i++) if (!memcmp(&v->e[i].k, k, sizeof *k)) break;
        if (add) {
            if (v && i < v->n) continue;
            if (!v || v->n == v->cap) {
                uint32_t cap = v ? v->cap * 2 : 4; alias_cell *nv = realloc(v, sizeof *nv + cap * sizeof nv->e[0]); if (!nv) ODIE("no memory for the texture sharing cells (%zu bytes)", sizeof *nv + cap * sizeof nv->e[0]);
                if (!v) nv->n = 0; nv->cap = cap; v = nv; nvn_hm_put(&g_alias_cells, ck, v);
            }
            v->e[v->n].k = *k; v->e[v->n++].end = end;
        } else if (v && i < v->n) {
            v->e[i] = v->e[--v->n];
            if (!v->n) { nvn_hm_del(&g_alias_cells, ck); free(v); }
        }
    }
}
static nvn_hmap g_alias_seen = {.klen = sizeof(alias_key)};   // key → the submission of its last lookup or creation (own_hook_submission; alias_take_over spares entries looked up lately)
static CFMutableSetRef g_alias_set;                           // the textures in the sharing table (non-owning; "is this shared")
static uint64_t g_alias_evicted, g_alias_taken, g_alias_pool_entries, g_alias_looks;   // shared textures evicted on pool Finalize / when another texture took over their storage, serial entries that went with their pool, and entries takeovers looked at, in total (the memory report)
static _Atomic uint64_t g_alias_takeover_gen;
uint64_t own_alias_takeover_gen(void) { return atomic_load_explicit(&g_alias_takeover_gen, memory_order_acquire); }
// Wave 13F: upper bound of the private (non-buffer-backed) texture bytes the sharing table holds -
// the sum over ENTRIES of the estimator own_alias_evict_idle_locked_impl uses (the same texture
// under two keys counts twice: an overestimate, the safe direction for the guardrail skip below).
// alias_put/alias_del are g_alias's only writers (under g_smu), so updates need no lock of their
// own; readers load relaxed and never take g_smu.
static _Atomic uint64_t g_alias_priv_est;
static uint64_t alias_priv_est(id o) {
    return o && [o respondsToSelector:@selector(allocatedSize)] && !([o respondsToSelector:@selector(buffer)] && ((id<MTLTexture>)o).buffer)
        ? ((id<MTLResource>)o).allocatedSize : 0;
}
static void alias_priv_add(id o, int d) {
    uint64_t sz = alias_priv_est(o); if (!sz) return;
    if (d > 0) atomic_fetch_add_explicit(&g_alias_priv_est, sz, memory_order_relaxed);
    else { uint64_t cur = atomic_load_explicit(&g_alias_priv_est, memory_order_relaxed); atomic_store_explicit(&g_alias_priv_est, cur > sz ? cur - sz : 0, memory_order_relaxed); }
}
size_t own_alias_private_est_bytes(void) { return (size_t)atomic_load_explicit(&g_alias_priv_est, memory_order_relaxed); }
int own_shared_locked(id o) { return g_alias_set && o && CFSetContainsValue(g_alias_set, (__bridge const void *)o); }
int own_keeps_locked(id o) { return tex_object_pinned(o) || own_shared_locked(o); }
static void obj_drop(id o) { own_hook_drop(o, own_keeps_locked(o)); }   // caller holds g_smu
static void alias_seen(const alias_key *k, uint64_t now) { nvn_hm_put(&g_alias_seen, k, (void *)(uintptr_t)now); }
// The sharing table's two writers: an entry goes in and out with its cells (alias_index), its place in g_alias_set and its last lookup (g_alias_seen), so none of them can be left out.
// A removed texture is retired (deferred release, own_hook_drop). Caller holds g_smu
static int alias_del(const alias_key *k) {
    void *old = nvn_hm_del(&g_alias, k);
    if (!old) return 0;
    alias_index(k, 0); nvn_hm_del(&g_alias_seen, k);
    alias_priv_add((__bridge id)old, -1);   // before the release hands the object away
    id o = CFBridgingRelease(old);
    if (g_alias_set) CFSetRemoveValue(g_alias_set, (__bridge const void *)o);
    gone_note((__bridge const void *)o);
    own_hook_drop(o, 0);
    return 1;
}
static void alias_put(const alias_key *k, id o, uint64_t seen) {   // an entry k had is retired first: replaced in the map alone, it stayed in g_alias_set and was released at once
    if (nvn_hm_get(&g_alias, k)) alias_del(k);
    if (!g_alias_set) g_alias_set = CFSetCreateMutable(NULL, 0, NULL);
    hm_put_id(&g_alias, k, o); alias_priv_add(o, 1); alias_index(k, 1); CFSetAddValue(g_alias_set, (__bridge const void *)o); if (seen) alias_seen(k, seen);
}
id own_alias_get_locked(const alias_key *k) { return hm_get_id(&g_alias, k); }
id own_alias_peek(const alias_key *k) { pthread_mutex_lock(&g_smu); id o = hm_get_id(&g_alias, k); pthread_mutex_unlock(&g_smu); return o; }
int own_alias_has_any(const alias_key *k, const uint8_t *twins) {
    if (!k || !k->pool) return 0;
    pthread_mutex_lock(&g_smu);
    int ok = nvn_hm_get(&g_alias, k) != NULL;
    if (!ok && twins) {
        alias_key tk; memcpy(&tk, k, sizeof tk);
        for (int j = 0; j < 4 && twins[j] && !ok; j++) {
            tk.d.format = twins[j];
            ok = nvn_hm_get(&g_alias, &tk) != NULL;
        }
    }
    pthread_mutex_unlock(&g_smu);
    return ok;
}
int own_alias_overlaps(const alias_key *nk) {
    if (!nk || !nk->pool || nk->off < 0) return 0;
    nvn_texlayout L; nvn_tex_layout(&nk->d, &L);
    if (!L.size) return 0;
    int64_t lo = nk->off, hi = nk->off + (int64_t)L.size;
    if (hi <= lo) return 0;
    pthread_mutex_lock(&g_smu);
    int hit = 0;
    for (int64_t c = lo >> ALIAS_CELL; c <= (hi - 1) >> ALIAS_CELL && !hit; c++) {
        uint64_t ck[2] = {nk->pool, (uint64_t)c};
        const alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
        for (uint32_t i = 0; v && i < v->n; i++) {
            const alias_key *k = &v->e[i].k;
            if (k->off >= hi || v->e[i].end <= lo) continue;
            if (c != (k->off > lo ? k->off : lo) >> ALIAS_CELL) continue;
            if (!memcmp(k, nk, sizeof *k)) continue;
            if (nvn_hm_get(&g_alias, k)) { hit = 1; break; }
        }
    }
    pthread_mutex_unlock(&g_smu);
    return hit;
}
void own_alias_put_locked(const alias_key *k, id o, uint64_t seen) { alias_put(k, o, seen); }
int own_alias_del_locked(const alias_key *k) { return alias_del(k); }
// A new shared texture takes over storage: entries of the same pool whose storage overlaps the new texture's under another description go, unless a live texture object still resolves
// to them (an object rebuilt over the same storage with the same description must keep finding it: SMBW's transient render targets) or a lookup found them in the last ALIAS_IDLE submissions
// (Breath of the Wild finalizes its transient render targets before it submits and makes them again the next frame: targets sharing storage would evict each other every frame). On NVN
// the memory now belongs to the new texture; the old private Metal texture only held a copy nothing can name again. STEINS;GATE RE:BOOT decodes every image it shows into one scratch
// region of a pool that lives for good and finalizes the texture before the next one: each image added an entry, 468 of them and 1.58 GB of GPU memory 24,000 frames into a new game.
// The texture is retired (deferred until the submissions that used it complete); one a finalized object still resolves through the ghost table stays resident until that table lets it go
// (own_retire_locked). The change reports no serial (own_note(0)), as it changes no serial's texture: an entry a live serial holds is not evicted
// (serial_table_holds), and one a finalized serial holds through the ghost table keeps its texture. A live sRGB / linear twin's serial holds a view of the shared texture, which counts as
// holding the texture (count_add), so a twin keeps its parent as a texture of the parent's own format would; with the view alone counted the parent went, and no note sent the twin's
// texture IDs to tex_mtl_'s stale-view check (GitHub issue #2125). A retired ID's view goes at the submission's end (nvn_mtl.m's treg_finish_submission), and the pool tables take
// those IDs again at the next one (pool_snap.trans). With no note, every takeover (about 8,400 in six minutes walking through Ocarina of Time's Kokiri Forest) sent every
// texture ID down the slow path and made the next pool walk build the 33,025-entry table whole. Caller holds g_smu
static uint32_t alias_take_over(const alias_key *nk, uint64_t now) {
    nvn_texlayout L; nvn_tex_layout(&nk->d, &L);
    if (!L.size) return 0;
    int64_t lo = nk->off, hi = nk->off + (int64_t)L.size;
    uint32_t n = 0, cap = 16; alias_key stack_ks[16], *ks = stack_ks;
    for (int64_t c = lo >> ALIAS_CELL; c <= (hi - 1) >> ALIAS_CELL; c++) {   // the entries whose storage reaches into this one's cells (alias_index)
        uint64_t ck[2] = {nk->pool, (uint64_t)c}; const alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
        for (uint32_t i = 0; v && i < v->n; i++) {
            const alias_key *k = &v->e[i].k;
            if (k->off >= hi || v->e[i].end <= lo) continue;
            // An entry is indexed in every cell its storage reaches, so it is met in each cell of the overlap: it is looked at in the first one alone. Looked at in each, an entry
            // spared (looked up lately, or held) cost a key compare and two hash lookups per 64 KB cell: a 16 MB render target made again over storage that others share
            // repeated that hundreds of times per new texture (Ocarina of Time, iPhone 17 and Mac: alias_take_over 6% of the submit thread's busy time)
            if (c != (k->off > lo ? k->off : lo) >> ALIAS_CELL) continue;
            if (!memcmp(k, nk, sizeof *k)) continue;
            g_alias_looks++;
            void *val = nvn_hm_get(&g_alias, k); if (!val) continue;
            uint64_t seen = (uint64_t)(uintptr_t)nvn_hm_get(&g_alias_seen, k);
            if ((seen && now - seen < ALIAS_IDLE) || serial_table_holds(val)) continue;
            if (n == cap) {
                uint32_t ncap = cap * 2;
                alias_key *nks = (ks == stack_ks) ? malloc(ncap * sizeof *nks) : realloc(ks, ncap * sizeof *nks);
                if (!nks) ODIE("no memory for alias takeover keys");
                if (ks == stack_ks) memcpy(nks, stack_ks, n * sizeof *nks);
                ks = nks; cap = ncap;
            }
            ks[n++] = *k;
        }
    }
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    if (ks != stack_ks) free(ks);
    if (n) { atomic_fetch_add_explicit(&g_alias_takeover_gen, 1, memory_order_release); own_note_live_w(0, 4); g_alias_taken += n; }   // Wave 13N: evicted entries may be what a live/ghost resolution named; Wave 13O: bucket takeover
    return n;
}
uint32_t own_alias_take_over_locked(const alias_key *k) { return alias_take_over(k, own_hook_submission()); }
void own_alias_at_locked(const void *pool, int64_t off, void (^fn)(const alias_key *k, id o)) {
    uint64_t ck[2] = {(uint64_t)(uintptr_t)pool, (uint64_t)(off >> ALIAS_CELL)}; const alias_cell *cell = nvn_hm_get(&g_alias_cells, ck);   // every entry at this offset lies in its cell
    for (uint32_t i = 0; cell && i < cell->n; i++) {
        const alias_key *k = &cell->e[i].k; if (k->off != off) continue;
        id o = hm_get_id(&g_alias, k); if (o) fn(k, o);
    }
}
void own_alias_each_locked(void (^fn)(const alias_key *k, id o)) {
    for (uint32_t i = 0; i < g_alias.cap; i++) { void *v = nvn_hm_val(&g_alias, i); if (v) fn((const alias_key *)(const void *)nvn_hm_key(&g_alias, i), (__bridge id)v); }
}
own_alias_stats own_alias_stats_locked(void) { return (own_alias_stats){.n = g_alias.n, .cap = g_alias.cap, .cells = g_alias_cells.n, .evicted = g_alias_evicted, .taken = g_alias_taken, .pool_entries = g_alias_pool_entries, .looks = g_alias_looks}; }

static void prog_retired_clear_unpinned(uint64_t serial);
const void *own_live_ref_locked(uint64_t k) { return nvn_hm_get(&g_by_serial, &k); }
const void *own_live_ref(uint64_t k) { pthread_mutex_lock(&g_smu); const void *o = nvn_hm_get(&g_by_serial, &k); pthread_mutex_unlock(&g_smu); return o; }
void serial_put(uint64_t k, id o) {
    pthread_mutex_lock(&g_smu); id old = hm_get_id(&g_by_serial, &k); if (old) { held_add((__bridge void *)old, -1); obj_drop(old); } hm_put_id(&g_by_serial, &k, o); held_add((__bridge void *)o, 1); if (old) own_note_live_w(k, 0); else own_note(k); pthread_mutex_unlock(&g_smu);   // Wave 13N: a brand-new serial's first publication stales no live block; Wave 13O: bucket put
    prog_retired_clear_unpinned(k);
}
static void live_del_locked_opt(uint64_t k, int quiet) { id old = hm_get_id(&g_by_serial, &k); if (old) { held_add((__bridge void *)old, -1); obj_drop(old); hm_del_id(&g_by_serial, &k);
        if (quiet) return;   // Wave 13S: program serials (serial_del_prog) - no ring note, no live bump (see nvn_owner.h)
        // Wave 13S: if the ghost table or a pin already holds the IDENTICAL object, own_resolve_ref(k) returns the same pointer (same RID) after the delete - no live resolution changed, plain note only (finalize paths that ghost-put first were double-bumping del+texput)
        id g = hm_get_id(&g_ghost, &k); tex_pin *pin = nvn_hm_get(&g_tex_pins, &k);
        if (g == old || (pin && (__bridge id)pin->object == old)) own_note(k); else own_note_live_w(k, 1); } }   // nothing to drop: the texture (Wave 13N: a live resolution went; Wave 13O: bucket del)
static void live_del_locked(uint64_t k) { live_del_locked_opt(k, 0); }
void serial_del(uint64_t k) { pthread_mutex_lock(&g_smu); live_del_locked(k); pthread_mutex_unlock(&g_smu); }
void serial_del_prog(uint64_t k) { pthread_mutex_lock(&g_smu); live_del_locked_opt(k, 1); pthread_mutex_unlock(&g_smu); }   // Wave 13S
id own_ext_take(uint64_t k) {   // not retired through the deferred-release queue, which only NVN submissions drain: the present path retires it (mtl_ext_tex_release)
    pthread_mutex_lock(&g_smu);
    void *v = nvn_hm_del(&g_by_serial, &k); id o = v ? CFBridgingRelease(v) : nil;
    if (o) { held_add((__bridge void *)o, -1); own_note_live_w(k, 6); }   // Wave 13N: a live resolution went; Wave 13O: bucket ext
    pthread_mutex_unlock(&g_smu);
    return o;
}

void own_tex_live_put_locked(const tex_t *t) {
    nvn_hm_put(&g_tex_live, &t->serial, (void *)t);
    pool_tex_del(t->serial);
    if (!t->pool) return;
    uintptr_t pk = (uintptr_t)t->pool; CFMutableSetRef set = nvn_hm_get(&g_pool_tex, &pk);
    if (!set) { set = CFSetCreateMutable(NULL, 0, NULL); if (!set) ODIE("the pool's texture index"); nvn_hm_put(&g_pool_tex, &pk, (void *)set); }
    // NOLINTNEXTLINE(clang-analyzer-osx.cocoa.RetainCount): g_pool_tex owns set until pool_tex_del or own_pool_finalize_locked releases it.
    CFSetAddValue(set, (const void *)(uintptr_t)t->serial); nvn_hm_put(&g_tex_pool, &t->serial, (void *)t->pool);
}
int own_tex_live_locked(uint64_t serial) { return nvn_hm_get(&g_tex_live, &serial) != NULL; }
int own_tex_live(uint64_t serial) { pthread_mutex_lock(&g_smu); int r = own_tex_live_locked(serial); pthread_mutex_unlock(&g_smu); return r; }
int own_tex_end_locked(tex_t *t) {
    // NVNtexture is plain data, and engines finalize copies of it (Breath of the Wild about 100 a frame, Ocarina of Time every few frames, for textures whose own object lives on). A copy's Finalize ends
    // only the copy. Taken for the texture's end, it deleted the host texture, which the next read made and uploaded again: with a pool walk touching every ID (pool_gpu), 5,500 uploads and 500 MB to 1 GB
    // a frame in Ocarina of Time's Kokiri Forest, the batches' memory held until they retired. If the object the texture was initialized in no longer holds it (the game moved it), this was the last one
    const tex_t *own = nvn_hm_get(&g_tex_live, &t->serial);
    if (own && own != t) {   // read through the kernel: the game may have freed and unmapped that object
        tex_t seen; vm_size_t got = 0;
        if (vm_read_overwrite(mach_task_self(), (vm_address_t)(uintptr_t)own, sizeof seen, (vm_address_t)(uintptr_t)&seen, &got) == KERN_SUCCESS && got == sizeof seen && seen.magic == MAGIC('T', 'E', 'X', 0) && seen.serial == t->serial) return -1;
    }
    pool_tex_del(t->serial);
    return nvn_hm_del(&g_tex_live, &t->serial) != NULL;
}

static void tex_pin_set(tex_pin *pin, id object) {   // g_smu held
    id old = (__bridge id)pin->object; if (old == object) return;
    if (old) {
        uintptr_t key = (uintptr_t)pin->object, count = (uintptr_t)nvn_hm_get(&g_tex_pin_objects, &key);
        if (count > 1) nvn_hm_put(&g_tex_pin_objects, &key, (void *)(count - 1)); else nvn_hm_del(&g_tex_pin_objects, &key);
        held_add(pin->object, -1); own_hook_drop(old, own_keeps_locked(old) || serial_table_holds((__bridge void *)old)); CFRelease(pin->object); pin->object = NULL;
    }
    if (object) {
        pin->object = (void *)CFBridgingRetain(object); uintptr_t key = (uintptr_t)pin->object;
        uintptr_t count = (uintptr_t)nvn_hm_get(&g_tex_pin_objects, &key);
        nvn_hm_put(&g_tex_pin_objects, &key, (void *)(count + 1)); held_add(pin->object, 1);
    }
}
void mtl_tex_pin(uint64_t serial) {
    if (!serial) return; pthread_mutex_lock(&g_smu);
    tex_pin *pin = nvn_hm_get(&g_tex_pins, &serial);
    if (!pin) { pin = calloc(1, sizeof *pin); if (!pin) ODIE("texture retention allocation failed"); nvn_hm_put(&g_tex_pins, &serial, pin); }
    pin->refs++;
    if (!pin->object) { id o = hm_get_id(&g_by_serial, &serial); if (!o) o = hm_get_id(&g_ghost, &serial); tex_pin_set(pin, o); }
    pthread_mutex_unlock(&g_smu);
}
void mtl_tex_unpin(uint64_t serial) {
    if (!serial) return; pthread_mutex_lock(&g_smu); tex_pin *pin = nvn_hm_get(&g_tex_pins, &serial);
    if (pin && !--pin->refs) { nvn_hm_del(&g_tex_pins, &serial); tex_pin_set(pin, nil); free(pin); }
    pthread_mutex_unlock(&g_smu);
}
// The ghost table's order of use. Caller holds g_smu
static void use_unlink(ghost_use *u) {
    if (u->prev) u->prev->next = u->next; else g_ghost_lru = u->next;
    if (u->next) u->next->prev = u->prev; else g_ghost_mru = u->prev;
    u->prev = u->next = NULL;
}
static void ghost_used(uint64_t k) {   // a lookup or a put of k's ghost entry: stamped, and the most recently used
    ghost_use *u = nvn_hm_get(&g_ghost_use, &k);
    if (!u) { u = calloc(1, sizeof *u); if (!u) ODIE("ghost table allocation failed"); u->serial = k; nvn_hm_put(&g_ghost_use, &k, u); }
    else if (u != g_ghost_mru) use_unlink(u);
    u->frame = own_hook_frame(); u->sub = own_hook_submission();
    if (u != g_ghost_mru) { u->prev = g_ghost_mru; if (g_ghost_mru) g_ghost_mru->next = u; else g_ghost_lru = u; g_ghost_mru = u; }
}
static void ghost_del_locked(uint64_t k) {   // k's ghost entry goes with its place in the list; the serial resolves anew (a note)
    ghost_use *u = nvn_hm_del(&g_ghost_use, &k); if (u) { use_unlink(u); free(u); }
    id old = hm_get_id(&g_ghost, &k); if (!old) return;
    ghost_held_add((__bridge void *)old, -1); obj_drop(old); hm_del_id(&g_ghost, &k); own_note(k);   // Wave 13N: plain note, no live bump - the callers are the idle ghost trim (entries idle past the threshold cannot be in this submission's blocks) and renames/drops whose live side notes live itself
}
// Idle entries past NGHOST go, least recently used first, at most `budget` of them; the first entry in use ends the walk (every one after it was used later).
// Past 1,536 entries (a transition spike: 7,000+ ghosts in Hogwarts Legacy, locking at the cap every
// 300 frames in long runs) the idle thresholds halve -
// entries touched within the full window are a working set being rebound, entries past half of it are
// stale bindless slots whose next bind rebuilds them - so the backlog drains instead of ratcheting.
static void ghost_trim_n(unsigned budget, uint64_t frame_idle, uint64_t sub_idle) {
    uint64_t frame = own_hook_frame(), sub = own_hook_submission();
    for (; budget && g_ghost.n > NGHOST && g_ghost_lru; budget--) {
        const ghost_use *u = g_ghost_lru;
        if (frame - u->frame < frame_idle && sub - u->sub < sub_idle) break;
        ghost_del_locked(u->serial);
    }
}
static void ghost_trim(unsigned budget) {
    if (g_ghost.n > 1536) ghost_trim_n(budget, GHOST_IDLE / 2, GHOST_IDLE_SUBS / 2);
    else ghost_trim_n(budget, GHOST_IDLE, GHOST_IDLE_SUBS);
}
void own_ghost_trim(void) { pthread_mutex_lock(&g_smu); ghost_trim(g_ghost.n > 1536 ? GHOST_TRIM * 2 : GHOST_TRIM); pthread_mutex_unlock(&g_smu); }
const void *own_ghost_ref_locked(uint64_t k) { return g_ghost.n ? nvn_hm_get(&g_ghost, &k) : NULL; }
void own_ghost_each_locked(void (^fn)(uint64_t serial, id o)) {
    if (!g_ghost.n) return;
    for (uint32_t i = 0; i < g_ghost.cap; i++) {
        void *v = nvn_hm_val(&g_ghost, i);
        if (!v) continue;
        uint64_t k; memcpy(&k, nvn_hm_key(&g_ghost, i), 8); fn(k, (__bridge id)v);
    }
}
static const void *resolve_ref_common(uint64_t k, int stamp_use) {
    pthread_mutex_lock(&g_smu); const void *o = nvn_hm_get(&g_by_serial, &k);
    if (!o && g_ghost.n && (o = nvn_hm_get(&g_ghost, &k)) && stamp_use) ghost_used(k);
    if (!o) { tex_pin *pin = nvn_hm_get(&g_tex_pins, &k); if (pin) o = pin->object; }
    pthread_mutex_unlock(&g_smu); return o;
}
const void *own_resolve_ref(uint64_t k) { return resolve_ref_common(k, 1); }
const void *own_resolve_ref_peek(uint64_t k) { return resolve_ref_common(k, 0); }
static void tex_put_locked(uint64_t k, id o) {   // serials from 2^62 up are external textures (mtl_ext_tex), never initialized by the game
    nvn_hmap *m = k >= (1ull << 62) || nvn_hm_get(&g_tex_live, &k) ? &g_by_serial : &g_ghost;
    id old = hm_get_id(m, &k);
    if (old) count_add(m == &g_by_serial ? &g_by_serial_held : &g_ghost_held, (__bridge void *)old, -1);
    if (old) obj_drop(old);
    else if (m == &g_ghost) g_ghost_puts++;
    // Wave 13N: live only when this publication replaces a resolution something may hold - an entry in the
    // table written, an entry in the other table (a ghost becoming live or the reverse), or a pin whose
    // object the tex_pin_set below swaps. A brand-new serial's first put (Hogwarts Legacy creates ~380 a
    // frame) cannot be named by any encoded block and keeps g_ser_live_gen still.
    tex_pin *pin = nvn_hm_get(&g_tex_pins, &k);
    int livechg = old != nil || (pin && pin->object) || nvn_hm_get(m == &g_by_serial ? &g_ghost : &g_by_serial, &k) != NULL;
    hm_put_id(m, &k, o); if (pin) tex_pin_set(pin, o); if (livechg) own_note_live_w(k, 3); else own_note(k);   // Wave 13O: bucket texput
    count_add(m == &g_by_serial ? &g_by_serial_held : &g_ghost_held, (__bridge void *)o, 1);
    if (m == &g_ghost) { ghost_used(k); ghost_trim(g_ghost.n > 2048 ? 32 : 2); }   // two per put normally; a transition/outdoor spike (225 puts/frame, 4,886 ghosts) drains 32 per put so the backlog clears in seconds, not minutes (Wave 11)
}
void tex_put(uint64_t k, id o) { pthread_mutex_lock(&g_smu); tex_put_locked(k, o); pthread_mutex_unlock(&g_smu); }

// A serial's shared texture is found and published in one hold: a pool's Finalize on the game's thread between the two (as when tex_mtl_ looked up, let g_smu go and then called
// tex_put) gave the serial a texture already evicted and retired
id own_alias_take(uint64_t serial, const alias_key *k) {
    pthread_mutex_lock(&g_smu);
    id o = hm_get_id(&g_alias, k); if (o) { alias_seen(k, own_hook_submission()); tex_put_locked(serial, o); }
    pthread_mutex_unlock(&g_smu); return o;
}
// The takeover, the entry and the serial's publication in one hold. A texture another thread registered under the key since the caller's lookup missed is the one the storage's
// serials share: the serial takes it, and the caller retires its own (replacing it instead, as the table did, left the first serial a texture no longer shared)
id own_alias_publish(uint64_t serial, const alias_key *k, id o) {
    pthread_mutex_lock(&g_smu);
    uint64_t now = own_hook_submission(); id cur = hm_get_id(&g_alias, k);
    if (cur) { alias_seen(k, now); o = cur; }
    else { alias_take_over(k, now); alias_put(k, o, now); }
    tex_put_locked(serial, o);
    pthread_mutex_unlock(&g_smu); return o;
}

// sRGB / linear views (tex_mtl_'s twin of a shared texture). A view shares its parent's bytes only while the parent is in the sharing table: a parent that left it (evicted with its
// pool, taken over, upgraded) no longer holds the storage's bytes, and neither does the view. The parent's place there is checked in the same hold of g_smu as the view's entry
// changes, so no entry names a view whose parent had already gone. Publishing first and taking the entry back with serial_del when the parent turned out gone (as tex_mtl_ did)
// let another thread resolve the view in between, and for a finalized serial left it in the ghost table for good: serial_del ends a live entry only, which is what a finalize wants.
static id view_parent(id o) { return [o respondsToSelector:@selector(parentTexture)] ? ((id<MTLTexture>)o).parentTexture : nil; }
static int view_kept(id o) { return own_keeps_locked(o); }   // a pinned or shared object keeps its view valid
int own_view_put(uint64_t k, const alias_key *pk, id<MTLTexture> view) {
    pthread_mutex_lock(&g_smu);
    id p = view_parent(view); int ok = p && hm_get_id(&g_alias, pk) == p;
    if (ok) { alias_seen(pk, own_hook_submission()); tex_put_locked(k, view); }
    pthread_mutex_unlock(&g_smu); return ok;
}
int own_view_drop_stale(uint64_t k, id view) {
    pthread_mutex_lock(&g_smu);
    id p = view_parent(view); int stale = p && !view_kept(view) && !view_kept(p);
    if (stale) {
        id live = hm_get_id(&g_by_serial, &k);
        if (live == view) live_del_locked(k);
        else if (!live && hm_get_id(&g_ghost, &k) == view) ghost_del_locked(k);   // an entry another thread changed meanwhile is not this view's: it stays
    }
    pthread_mutex_unlock(&g_smu); return stale;
}

int own_rename_locked(id from, id to, uint64_t serial) {
    nvn_hmap *tables[] = {&g_by_serial, &g_ghost}; int named = 0;
    for (unsigned j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        void **vp = nvn_hm_valp(tables[j], i);
        if (*vp != (__bridge void *)from) continue;
        uint64_t k; memcpy(&k, nvn_hm_key(tables[j], i), sizeof k);
        void *old = *vp; *vp = (void *)CFBridgingRetain(to);
        nvn_hmap *cnt = j == 0 ? &g_by_serial_held : &g_ghost_held; count_add(cnt, old, -1); count_add(cnt, (__bridge void *)to, 1);   // the count moves with the name
        CFRelease(old); named |= k == serial;
    }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) { tex_pin *pin = nvn_hm_val(&g_tex_pins, i); if (pin && pin->object == (__bridge void *)from) tex_pin_set(pin, to); }
    int shared = 0;   // the sharing table: values replaced in place (its keys, cells and last lookups stay)
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        void **vp = nvn_hm_valp(&g_alias, i);
        if (*vp != (__bridge void *)from) continue;
        void *old = *vp; *vp = (void *)CFBridgingRetain(to); CFRelease(old); shared = 1;
    }
    if (shared) { CFSetRemoveValue(g_alias_set, (__bridge const void *)from); CFSetAddValue(g_alias_set, (__bridge const void *)to); }
    gone_note((__bridge const void *)from);   // its counts went to `to` above while it was still shared
    return named;
}
// The rename and the asking serial's new object in one hold: published after g_smu was let go (as the upgrade did), a reader in between found the serial's old view, of a parent no
// longer shared
int own_upgrade(id from, id to, uint64_t serial, id put) {
    pthread_mutex_lock(&g_smu);
    int named = own_rename_locked(from, to, serial);
    own_epoch();   // every serial that named `from` resolves to `to` now: no one note
    if (put && !(named && put == to)) tex_put_locked(serial, put);
    pthread_mutex_unlock(&g_smu); return named;
}

// Shared textures another one drew over. On NVN a texture object only describes memory: once the GPU writes another texture over the same bytes, they belong to that one, and what the
// first held is gone on the console too, whether or not its object lives on. The takeover (alias_take_over) applies that only when a new texture is made, and spares an entry a live
// object still resolves to, as an object rebuilt over the same storage must keep finding it (SMBW's transient render targets). An entry a live object holds stayed for as long as the
// object lived, then: Ocarina of Time keeps about 900 texture objects over its 304 MB render-target pool and uses about 70 of them at a time, each of the rest a Metal copy of bytes
// newer targets have drawn over. They held 2.7 of the pool's 2.9 GB in Kakariko Village on the Mac (a census of the test host: unused for 20 s or more, overlapped by a texture used
// since), and iOS ended the game for memory at an area load (about 6.1 GB). So an entry the replay layer covers goes once it has been unused for `idle` while another covered entry of
// its pool wrote its bytes after that use: the content is dead on the console as well. The idle time keeps a texture whose bytes lie in a part of a larger one that the larger one's
// writes leave alone (a smaller resolution's target in a dynamic-resolution buffer, PR #1453): it is read every frame. Its serial entries go with it, live and ghost, and the next use
// makes it again (tex_mtl_), as after a finalize; a pin (a queued descriptor or a saved binding) keeps it. Caller holds g_smu
// The serial entries that name an object of `gone` or a view of one (an sRGB / linear twin) go, each a note: live ones when `live`, finalized ones (ghost) when `ghost`; collected
// first, as a removal shifts the table's entries. The held counts say how many entries name them (count_add counts a view's parents too), so a table none of them is held in is not
// walked, and a walk ends once it has found them all (a pin counts there too and is no entry: then the walk goes to the end). *serials (malloc'ed, the caller frees it; NULL when none)
// lists them, *nserials of them. A pin keeps its object. Caller holds g_smu
typedef struct { nvn_hmap *m; uintptr_t n; } held_sum_ctx;
static void held_sum_one(const void *v, void *c) { held_sum_ctx *x = c; uintptr_t k = (uintptr_t)v; x->n += (uintptr_t)nvn_hm_get(x->m, &k); }
static uintptr_t held_sum(nvn_hmap *m, CFSetRef set) { held_sum_ctx c = {m, 0}; if (m->n) CFSetApplyFunction(set, held_sum_one, &c); return c.n; }
static void drop_entries_naming_locked(CFSetRef gone, int live, int ghost, uint64_t **serials, uint32_t *nserials) {
    nvn_hmap *tables[] = {&g_by_serial, &g_ghost}, *held[] = {&g_by_serial_held, &g_ghost_held}; int want[] = {live, ghost};
    uint64_t *ks = NULL; uint32_t nk = 0, kcap = 0, nlive = 0;
    for (unsigned t = 0; t < 2; t++) {
        uintptr_t named = want[t] && tables[t]->n ? held_sum(held[t], gone) : 0, found = 0;
        for (uint32_t i = 0; named && found < named && i < tables[t]->cap; i++) {
            void *o = nvn_hm_val(tables[t], i); if (!o) continue;
            int hit = 0; for (id x = (__bridge id)o; x && !hit; x = view_parent(x)) hit = CFSetContainsValue(gone, (__bridge const void *)x);
            if (!hit) continue;
            for (id x = (__bridge id)o; x; x = view_parent(x)) found += CFSetContainsValue(gone, (__bridge const void *)x);   // as the held counts count it
            if (nk == kcap) { kcap = kcap ? kcap * 2 : 64; uint64_t *n = realloc(ks, kcap * sizeof *ks); if (!n) ODIE("the released textures' serials"); ks = n; }
            memcpy(&ks[nk++], nvn_hm_key(tables[t], i), sizeof *ks);
        }
        if (!t) nlive = nk;
    }
    for (uint32_t i = 0; i < nk; i++) { if (i < nlive) live_del_locked(ks[i]); else ghost_del_locked(ks[i]); }   // each a note
    *serials = ks; *nserials = nk;
}
// The pool buffer a texture (or a view of one) is backed by, as a raw address: NULL for
// non-buffer-backed storage. Address only: the caller compares it against a retired chunk's
// address, which may name a buffer defer_drain has already freed.
static const void *tex_backing_buf_ptr(id o) {
    if (!o || ![o respondsToSelector:@selector(parentTexture)]) return NULL;
    id<MTLTexture> root = (id<MTLTexture>)o;
    while (root.parentTexture) root = root.parentTexture;
    if (![root respondsToSelector:@selector(buffer)]) return NULL;
    return (__bridge const void *)root.buffer;
}
// Drop the sharing-table, live-serial and ghost entries whose texture wraps the buffer at `bp`
// (a retired pool chunk from nvn_mtl.m's big_retire_locked): count_add counted the buffer under
// every such entry, so own_retire kept the chunk in g_retire_wait (wired) until the game finalized
// each serial that ever touched it - 16-20 pools / 192-224 MB stuck "freed but alive" under
// Hogwarts Legacy. Each dropped entry is a note (live_del_locked/ghost_del_locked), so the next
// bind re-resolves onto the replacement buffer and the chunk's counts reach zero at fence pace.
// Pinned textures stay. The held counts (count_add counted `bp` once per entry wrapping it, pins
// included) bound each table walk, as in drop_entries_naming_locked.
// `bp` is compared by address alone and never retained or messaged: prun notes carry it as a raw
// pointer and defer_drain (mtl_sub_begin, or defer_kick off the submit thread) may free a chunk
// with no entry holding it before treg_sparse_notes consumes the note - Wave 5 crashed on ARC's
// objc_retain of the freed buffer at this function's prologue (log 5/6, f813/f1218). Entries
// still naming `bp` keep it alive themselves (the tables retain their textures, which retain
// their backing buffer), so a walk that finds nothing wraps a dead address harmlessly.
// Takes g_smu itself: callers hold g_rmu at most, never g_smu or g_mu. -> entries dropped.
uint32_t own_drop_backing_buf(const void *bp) {
    if (!bp) return 0;
    uint32_t dropped = 0;
    pthread_mutex_lock(&g_smu);
    if (g_alias.n) {
        alias_key *aks = NULL; uint32_t na = 0, acap = 0;
        for (uint32_t i = 0; i < g_alias.cap; i++) {
            void *v = nvn_hm_val(&g_alias, i);
            if (!v || tex_backing_buf_ptr((__bridge id)v) != bp) continue;
            if (na == acap) { acap = acap ? acap * 2 : 32; aks = realloc(aks, acap * sizeof *aks); if (!aks) ODIE("alias buf drop"); }
            memcpy(&aks[na++], nvn_hm_key(&g_alias, i), sizeof *aks);
        }
        for (uint32_t j = 0; j < na; j++) { alias_del(&aks[j]); dropped++; }
        free(aks);
    }
    if (entry_holds(bp)) {
        nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
        nvn_hmap *held[] = {&g_by_serial_held, &g_ghost_held};
        for (unsigned t = 0; t < 2; t++) {
            uintptr_t bk = (uintptr_t)bp;
            uintptr_t want = tables[t]->n ? (uintptr_t)nvn_hm_get(held[t], &bk) : 0;
            if (!want) continue;
            uint64_t *ks = NULL; uint32_t nk = 0, kcap = 0;
            for (uint32_t i = 0; i < tables[t]->cap && nk < want; i++) {
                void *v = nvn_hm_val(tables[t], i);
                if (!v || tex_backing_buf_ptr((__bridge id)v) != bp || tex_object_pinned((__bridge id)v)) continue;
                if (nk == kcap) { kcap = kcap ? kcap * 2 : 64; ks = realloc(ks, kcap * sizeof *ks); if (!ks) ODIE("serial buf drop"); }
                memcpy(&ks[nk++], nvn_hm_key(tables[t], i), sizeof *ks);
            }
            for (uint32_t j = 0; j < nk; j++) { if (t == 0) live_del_locked(ks[j]); else ghost_del_locked(ks[j]); dropped++; }
            free(ks);
        }
    }
    pthread_mutex_unlock(&g_smu);
    return dropped;
}
// A memory pool's Finalize. On NVN it ends the pool's memory, and with it every texture made on that storage, whether or not the game has finalized the texture objects yet.
// - The pool's textures leave the sharing table (the keys collected first, then deleted: deletion shifts entries back). The sharing table used not to evict: Mario's pools stay for
//   good, so entries are bounded; Engage frees pools on scene changes and rebuilds on new ones, so the old pools' render targets and other private textures stayed in the table
//   forever (about 0.8 GB more GPU memory over 850 s of the title demo), and linear textures built directly on a pool also kept the whole pool buffer alive. Also, when a pool
//   object's address is reused, old entries would hand a texture on the old storage to the new pool's texture at the same offset and description.
// - The entries of the pool's live texture objects go (g_pool_tex), whatever they hold: a shared texture, a view of one, a packaged texture, its texture taken over by the GPU. Kept
//   until the object's own Finalize, an entry held the Metal texture and its memory: Ocarina of Time finalizes its 12288x12288 Depth16 shadow target's 288 MB pool at the load into
//   Hyrule Field and the texture object only at the load back into Kakariko Village, after it has made the target again, so the old 300 MB heap stayed resident through the whole
//   field and beside the new one at the village load (docs/reference/memory.md, A texture object finalized after its pool kept the pool's memory). The objects keep their place in
//   g_tex_live: their own Finalize comes later and finds nothing to end.
// - The finalized serials' entries (ghost) that name one of those objects go too: a ghost entry is kept by use, and one under NGHOST is never trimmed. So does any other entry that
//   still names one (drop_entries_naming_locked, which the held counts usually let skip its walk).
// `also` (may be NULL): objects of the pool the replay layer knows of besides these (its packaged textures, which finalized serials may hold); own_hook_parts adds the textures each
// object stands for (a package's texture, which the GPU's first write over its storage hands to its serials). The work encoded before the Finalize still has them: the release waits
// for the submission in flight (own_hook_drop), and a pin (a queued descriptor, a saved binding) still holds them. A later lookup of such a serial finds no host texture (nvn_mtl.m's
// tex_mtl_: a texture of a pool that is gone makes nothing). → how many sharing-table entries went. Caller holds g_smu
static void gone_add(CFMutableSetRef gone, id o) { if (!o) return; CFSetAddValue(gone, (__bridge const void *)o); own_hook_parts(o, ^(id part) { if (part) CFSetAddValue(gone, (__bridge const void *)part); }); }
uint32_t own_pool_finalize_locked(const void *pool, CFSetRef also) {
    uint32_t n = 0; alias_key *ks = NULL;
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        if (!nvn_hm_val(&g_alias, i)) continue;
        alias_key k; memcpy(&k, nvn_hm_key(&g_alias, i), sizeof k);
        if (k.pool != (uint64_t)(uintptr_t)pool) continue;
        alias_key *nk = realloc(ks, (n + 1) * sizeof *ks); if (!nk) ODIE("the finalized pool's shared textures"); ks = nk; ks[n++] = k;
    }
    CFMutableSetRef gone = CFSetCreateMutable(NULL, 0, NULL); if (!gone) ODIE("the finalized pool's textures");
    for (uint32_t j = 0; j < n; j++) gone_add(gone, hm_get_id(&g_alias, &ks[j]));
    if (also) { CFIndex na = CFSetGetCount(also); const void **vs = malloc((size_t)(na ? na : 1) * sizeof *vs); if (!vs) ODIE("the finalized pool's textures");
        CFSetGetValues(also, vs); for (CFIndex j = 0; j < na; j++) gone_add(gone, (__bridge id)vs[j]); free(vs); }
    uintptr_t pk = (uintptr_t)pool; CFMutableSetRef mine = nvn_hm_del(&g_pool_tex, &pk);   // the pool's live texture objects: their serials leave the index with it
    CFIndex nm = mine ? CFSetGetCount(mine) : 0; const void **ms = NULL;
    if (nm) { ms = malloc((size_t)nm * sizeof *ms); if (!ms) ODIE("the finalized pool's textures"); CFSetGetValues(mine, ms); }
    uint64_t dropped = 0;
    for (CFIndex j = 0; j < nm; j++) {
        uint64_t serial = (uint64_t)(uintptr_t)ms[j]; nvn_hm_del(&g_tex_pool, &serial);
        id o = hm_get_id(&g_by_serial, &serial); if (!o) continue;
        gone_add(gone, o); live_del_locked(serial); dropped++;
    }
    free(ms); if (mine) CFRelease(mine);
    if (CFSetGetCount(gone)) { uint64_t *sers = NULL; uint32_t nsers = 0; drop_entries_naming_locked(gone, 1, 1, &sers, &nsers); free(sers); dropped += nsers; }
    CFRelease(gone);
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    free(ks); g_alias_evicted += n; g_alias_pool_entries += dropped;
    if (n) own_epoch();   // no note for the sharing table: the IDs of the pool's textures are many, and its finalize marks them gone besides (each serial entry that went has its note)
    return n;
}
static uint32_t own_alias_evict_idle_locked_impl(uint64_t sub, uint64_t idle_subs, own_alias_pred_fn pred, uint32_t max, uint64_t *bytes_out) {
    // Wave 13B: one g_alias sweep instead of two own_alias_unheld_locked walks (before/after)
    // around the eviction. bytes_out is the same number: the private-texture bytes of the
    // evicted candidates (unique pointers, buffer-backed excluded as in
    // own_alias_unheld_locked) that no remaining key still names afterwards.
    if (!g_alias.n) { if (bytes_out) *bytes_out = 0; return 0; }
    alias_key stack_ks[64], *ks = stack_ks;
    typedef struct { const void *ptr; uint64_t sz; } ev_priv;
    ev_priv stack_pv[64], *pv = stack_pv; uint32_t npv = 0, pv_cap = 64;
    CFMutableSetRef pv_seen = NULL;
    uint32_t n = 0, cap = 64, limit = max ? max : UINT32_MAX;
    for (uint32_t i = 0; i < g_alias.cap && n < limit; i++) {
        void *v = nvn_hm_val(&g_alias, i);
        if (!v) continue;
        id o = (__bridge id)v;
        if (entry_holds(v) || tex_object_pinned(o)) continue;
        if (pred && !pred(o)) continue;
        const alias_key *k = (const alias_key *)(const void *)nvn_hm_key(&g_alias, i);
        uint64_t seen = (uint64_t)(uintptr_t)nvn_hm_get(&g_alias_seen, k);
        if (seen && (sub < seen || sub - seen < idle_subs)) continue;
        if (n == cap) {
            uint32_t ncap = cap * 2;
            alias_key *nks = (ks == stack_ks) ? malloc(ncap * sizeof *nks) : realloc(ks, ncap * sizeof *nks);
            if (!nks) ODIE("no memory for idle alias eviction keys");
            if (ks == stack_ks) memcpy(nks, stack_ks, n * sizeof *nks);
            ks = nks; cap = ncap;
        }
        ks[n++] = *k;
        if (bytes_out) {
            if (!pv_seen) pv_seen = CFSetCreateMutable(NULL, 0, NULL);
            if (!CFSetContainsValue(pv_seen, v) && [o respondsToSelector:@selector(allocatedSize)] &&
                !([o respondsToSelector:@selector(buffer)] && ((id<MTLTexture>)o).buffer)) {
                CFSetAddValue(pv_seen, v);
                if (npv == pv_cap) {
                    uint32_t ncap = pv_cap * 2;
                    ev_priv *np = (pv == stack_pv) ? malloc(ncap * sizeof *np) : realloc(pv, ncap * sizeof *np);
                    if (!np) ODIE("no memory for idle alias private bytes");
                    if (pv == stack_pv) memcpy(np, stack_pv, npv * sizeof *np);
                    pv = np; pv_cap = ncap;
                }
                pv[npv++] = (ev_priv){v, ((id<MTLResource>)o).allocatedSize};
            }
        }
    }
    if (!n) { if (pv_seen) CFRelease(pv_seen); if (pv != stack_pv) free(pv); if (bytes_out) *bytes_out = 0; return 0; }
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    if (ks != stack_ks) free(ks);
    atomic_fetch_add_explicit(&g_alias_takeover_gen, 1, memory_order_release); own_note_live_w(0, 5); g_alias_evicted += n;   // Wave 13N: evicted entries may be what a live/ghost resolution named; Wave 13O: bucket evict
    if (bytes_out) {
        uint64_t freed = 0;
        if (npv) {
            // Subtract any candidate still named by another remaining key (pointer-only scan:
            // the evicted objects may already be freed, so nothing is messaged after alias_del).
            for (uint32_t i = 0; i < g_alias.cap && CFSetGetCount(pv_seen); i++) {
                void *v = nvn_hm_val(&g_alias, i);
                if (v) CFSetRemoveValue(pv_seen, v);
            }
            for (uint32_t k = 0; k < npv; k++) if (CFSetContainsValue(pv_seen, pv[k].ptr)) freed += pv[k].sz;
        }
        *bytes_out = freed;
    }
    if (pv_seen) CFRelease(pv_seen);
    if (pv != stack_pv) free(pv);
    return n;
}
uint32_t own_alias_evict_idle_locked(uint64_t sub, uint64_t idle_subs, own_alias_pred_fn pred, uint32_t max) {
    return own_alias_evict_idle_locked_impl(sub, idle_subs, pred, max, NULL);
}
uint32_t own_alias_evict_idle_locked_bytes(uint64_t sub, uint64_t idle_subs, own_alias_pred_fn pred, uint32_t max, uint64_t *bytes_out) {
    return own_alias_evict_idle_locked_impl(sub, idle_subs, pred, max, bytes_out);
}
uint32_t own_alias_count(void) { pthread_mutex_lock(&g_smu); uint32_t n = (uint32_t)g_alias.n; pthread_mutex_unlock(&g_smu); return n; }
own_dead_stats own_alias_dead_locked(uint32_t now, uint32_t idle, own_use_fn use_of, uint32_t max, uint64_t **serials, uint32_t *nserials) {
    own_dead_stats st = {0}; *serials = NULL; *nserials = 0;
    if (!g_alias.n) return st;
    uint64_t sub = own_hook_submission();
    CFMutableSetRef pinned = CFSetCreateMutable(NULL, 0, NULL), dead = CFSetCreateMutable(NULL, 0, NULL);   // a pin holds a view's parents too (held_add)
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) { tex_pin *pin = nvn_hm_val(&g_tex_pins, i); if (!pin || !pin->object) continue;
        for (id o = (__bridge id)pin->object; o; o = view_parent(o)) CFSetAddValue(pinned, (__bridge const void *)o); }
    alias_key *vk = NULL; uint32_t nv = 0, cap = 0;
    for (uint32_t i = 0; i < g_alias.cap; i++) {   // every entry is asked (the replay layer keeps the stamps of those it is asked about)
        void *val = nvn_hm_val(&g_alias, i); if (!val) continue;
        const alias_key *k = (const alias_key *)(const void *)nvn_hm_key(&g_alias, i);
        own_use u; if (!use_of((__bridge id)val, &u) || nv >= max || !u.use || now - u.use < idle) continue;
        uint64_t seen = (uint64_t)(uintptr_t)nvn_hm_get(&g_alias_seen, k); if (seen && sub - seen < ALIAS_IDLE) continue;
        nvn_texlayout L; nvn_tex_layout(&k->d, &L); if (!L.size) continue;
        int64_t lo = k->off, hi = k->off + (int64_t)L.size; int over = 0;
        for (int64_t c = lo >> ALIAS_CELL; c <= (hi - 1) >> ALIAS_CELL && !over; c++) {   // the entries whose bytes reach into its cells (alias_index)
            uint64_t ck[2] = {k->pool, (uint64_t)c}; const alias_cell *v = nvn_hm_get(&g_alias_cells, ck);
            for (uint32_t j = 0; v && j < v->n && !over; j++) {
                if (!memcmp(&v->e[j].k, k, sizeof *k) || v->e[j].k.off >= hi || v->e[j].end <= lo) continue;
                void *x = nvn_hm_get(&g_alias, &v->e[j].k); own_use xu;
                over = x && x != val && use_of((__bridge id)x, &xu) && xu.wr > u.use;
            }
        }
        if (!over) continue;
        if (CFSetContainsValue(pinned, val)) { st.pinned++; continue; }
        if (nv == cap) { cap = cap ? cap * 2 : 64; alias_key *n = realloc(vk, cap * sizeof *vk); if (!n) ODIE("the released shared textures"); vk = n; }
        vk[nv++] = *k; CFSetAddValue(dead, val);
    }
    CFRelease(pinned);
    if (nv) {
        uint64_t *ks = NULL; uint32_t nk = 0; drop_entries_naming_locked(dead, 1, 1, &ks, &nk);
        for (uint32_t j = 0; j < nv; j++) {
            id o = hm_get_id(&g_alias, &vk[j]);
            if ([o respondsToSelector:@selector(allocatedSize)]) st.bytes += ((id<MTLTexture>)o).allocatedSize;
            alias_del(&vk[j]);
        }
        st.n = nv; st.serials = nk; *serials = ks; *nserials = nk;
    }
    free(vk); CFRelease(dead);
    return st;
}

// Immutable host program descriptors: NVN reads an NVNprogram at BindProgram, so the game may finalize, reuse or unmap its guest storage before submitting the command buffer
// (Xenoblade Chronicles 2 Switch 2 Edition, Torna). Keeping one never-freed host prog_t per initialization serial lets OP_BIND_PROGRAM carry immutable program identity in its
// existing 24-byte record: submit never rereads guest memory and address reuse never aliases a newer program onto an older recording.
// The read cache holds only pointers to initialized, never-freed slab entries, so a single acquire load on the recording hot path is lock-free and race-free.
enum { PROG_SLAB_N = 256, PROG_CACHE_N = 4096 };
typedef struct prog_slab { prog_t items[PROG_SLAB_N]; struct prog_slab *next; } prog_slab;
static prog_slab *g_prog_slabs;
static unsigned g_prog_slab_used = PROG_SLAB_N;
static nvn_hmap g_prog_desc = {.klen = 8};
static _Atomic uintptr_t g_prog_desc_cache[PROG_CACHE_N];
static os_unfair_lock g_prog_desc_lk = OS_UNFAIR_LOCK_INIT;
static const prog_t k_prog_empty = {.magic = MAGIC('P', 'R', 'O', 'G')};
static const prog_t k_prog_zero;
static inline unsigned prog_desc_slot(uint64_t serial) { return (unsigned)((serial * 0x9E3779B97F4A7C15ull) >> 52); }
static int prog_desc_equal(const prog_t *a, const prog_t *b) {
    if (a->magic != b->magic || a->nstage != b->nstage || a->depth != b->depth || a->serial != b->serial) return 0;
    for (size_t i = 0; i < sizeof a->sd / sizeof a->sd[0]; i++) {
        if (a->sd[i].data != b->sd[i].data || a->sd[i].control != b->sd[i].control) return 0;
    }
    return 1;
}
static prog_t *prog_slab_alloc_locked(const prog_t *src) {
    if (g_prog_slab_used >= PROG_SLAB_N) {
        prog_slab *s = calloc(1, sizeof *s);
        if (!s) ODIE("program descriptor slab allocation failed");
        s->next = g_prog_slabs; g_prog_slabs = s; g_prog_slab_used = 0;
    }
    prog_t *dst = &g_prog_slabs->items[g_prog_slab_used++];
    *dst = *src;
    return dst;
}
const prog_t *own_prog_record(const prog_t *p) {
    if (!p) return NULL;
    uint64_t ser = p->serial;
    if (!ser) {
        if (prog_desc_equal(p, &k_prog_empty)) return &k_prog_empty;
        if (prog_desc_equal(p, &k_prog_zero)) return &k_prog_zero;
        os_unfair_lock_lock(&g_prog_desc_lk);
        const prog_t *copy = prog_slab_alloc_locked(p);
        os_unfair_lock_unlock(&g_prog_desc_lk);
        return copy;
    }
    unsigned slot = prog_desc_slot(ser);
    const prog_t *cached = (const prog_t *)atomic_load_explicit(&g_prog_desc_cache[slot], memory_order_acquire);
    if (__builtin_expect(cached && cached->serial == ser && cached->nstage == p->nstage && cached->magic == p->magic, 1)) return cached;
    os_unfair_lock_lock(&g_prog_desc_lk);
    const prog_t *have = nvn_hm_get(&g_prog_desc, &ser);
    if (have) {
        if (prog_desc_equal(have, p)) {
            atomic_store_explicit(&g_prog_desc_cache[slot], (uintptr_t)have, memory_order_release);
            os_unfair_lock_unlock(&g_prog_desc_lk);
            return have;
        }
        // A caller mutated fields of a copied descriptor without minting a new serial (unit tests): keep its own immutable snapshot without displacing the canonical entry.
        const prog_t *copy = prog_slab_alloc_locked(p);
        os_unfair_lock_unlock(&g_prog_desc_lk);
        return copy;
    }
    prog_t *copy = prog_slab_alloc_locked(p);
    nvn_hm_put(&g_prog_desc, &ser, copy);
    atomic_store_explicit(&g_prog_desc_cache[slot], (uintptr_t)copy, memory_order_release);
    os_unfair_lock_unlock(&g_prog_desc_lk);
    return copy;
}
const prog_t *own_prog_find(uint64_t serial) {
    if (!serial) return NULL;
    unsigned slot = prog_desc_slot(serial);
    const prog_t *cached = (const prog_t *)atomic_load_explicit(&g_prog_desc_cache[slot], memory_order_acquire);
    if (cached && cached->serial == serial) return cached;
    os_unfair_lock_lock(&g_prog_desc_lk);
    const prog_t *have = nvn_hm_get(&g_prog_desc, &serial);
    os_unfair_lock_unlock(&g_prog_desc_lk);
    return have;
}

// A submitted descriptor and a queue binding hold the compiled program by its immutable initialization serial. Retaining it must not mint serial aliases:
// alias churn invalidates texture tables and changes composite-program keys
typedef struct { unsigned refs, retired; } prog_pin;
// The pins have a lock of their own: a streamed submission pins on the game's thread without the submission lock (nvn_queue.inc). Release and unpin still run under the
// submission lock, which serial_del needs; they decide under the pin lock and drop the serial after it. g_prog_retired remembers finalized serials so a command buffer
// submitted after nvnProgramFinalize still reconstructs the program on demand and drops its rebuilt g_by_serial entry once its last pin goes (with no timer or leak)
static nvn_hmap g_prog_pins = {.klen = 8};
static nvn_hmap g_prog_retired = {.klen = 8};
static _Atomic unsigned g_prog_retired_n;
static os_unfair_lock g_prog_pin_lk = OS_UNFAIR_LOCK_INIT;
static void prog_retired_clear_unpinned(uint64_t serial) {
    if (!atomic_load_explicit(&g_prog_retired_n, memory_order_relaxed)) return;
    os_unfair_lock_lock(&g_prog_pin_lk);
    if (!nvn_hm_get(&g_prog_pins, &serial) && nvn_hm_del(&g_prog_retired, &serial))
        atomic_fetch_sub_explicit(&g_prog_retired_n, 1, memory_order_relaxed);
    os_unfair_lock_unlock(&g_prog_pin_lk);
}
void mtl_prog_release(prog_t *p) {
    if (!p->serial) return;
    os_unfair_lock_lock(&g_prog_pin_lk);
    if (!nvn_hm_get(&g_prog_retired, &p->serial)) {
        nvn_hm_put(&g_prog_retired, &p->serial, (void *)1);
        atomic_fetch_add_explicit(&g_prog_retired_n, 1, memory_order_relaxed);
    }
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &p->serial);
    if (pin) pin->retired = 1;
    os_unfair_lock_unlock(&g_prog_pin_lk);
    if (!pin) serial_del_prog(p->serial);   // Wave 13S: program serial - no ser notes (see serial_del_prog)
}
void mtl_prog_unpin(prog_t *p) {
    os_unfair_lock_lock(&g_prog_pin_lk);
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &p->serial);
    if (!pin || --pin->refs) { os_unfair_lock_unlock(&g_prog_pin_lk); return; }
    nvn_hm_del(&g_prog_pins, &p->serial);
    os_unfair_lock_unlock(&g_prog_pin_lk);
    if (pin->retired) serial_del_prog(p->serial);   // Wave 13S: program serial - no ser notes
    free(pin);
}
void own_prog_pin(uint64_t serial) {
    os_unfair_lock_lock(&g_prog_pin_lk);
    prog_pin *pin = nvn_hm_get(&g_prog_pins, &serial);
    if (!pin) {
        pin = calloc(1, sizeof *pin); if (!pin) ODIE("program retention allocation failed");
        pin->retired = nvn_hm_get(&g_prog_retired, &serial) != NULL;
        nvn_hm_put(&g_prog_pins, &serial, pin);
    }
    pin->refs++;
    os_unfair_lock_unlock(&g_prog_pin_lk);
}

own_alias_unheld own_alias_unheld_locked(void) {
    own_alias_unheld s = {0}; uint64_t now = own_hook_submission();
    CFMutableSetRef sized = CFSetCreateMutable(NULL, 0, NULL);   // the textures counted
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        void *v = nvn_hm_val(&g_alias, i); id o = (__bridge id)v;
        if (!v || entry_holds(v) || tex_object_pinned(o)) continue;
        s.entries++;
        alias_key k; memcpy(&k, nvn_hm_key(&g_alias, i), sizeof k);
        uint64_t seen = (uint64_t)(uintptr_t)nvn_hm_get(&g_alias_seen, &k);
        if (seen && now > seen && now - seen > s.oldest_idle) s.oldest_idle = now - seen;
        if (CFSetContainsValue(sized, v) || ![o respondsToSelector:@selector(allocatedSize)]) continue;
        CFSetAddValue(sized, v);
        if ([o respondsToSelector:@selector(buffer)] && ((id<MTLTexture>)o).buffer) continue;   // pool buffer owns zero-copy bytes; don't report buf.allocatedSize as private texture memory
        uint64_t b = ((id<MTLResource>)o).allocatedSize; s.bytes += b;
        if ([o respondsToSelector:@selector(usage)] && (((id<MTLTexture>)o).usage & (MTLTextureUsageRenderTarget | MTLTextureUsageShaderWrite))) s.writable_bytes += b;
    }
    CFRelease(sized); return s;
}
own_stats own_stats_locked(void) { return (own_stats){.live = g_by_serial.n, .live_cap = g_by_serial.cap, .ghost = g_ghost.n, .retire_wait = g_retire_wait.n, .ghost_puts = g_ghost_puts}; }
void own_each_locked(void (^fn)(uint64_t serial, id o, int ghost)) {
    const nvn_hmap *tables[] = {&g_by_serial, &g_ghost};
    for (int j = 0; j < 2; j++) for (uint32_t i = 0; i < tables[j]->cap; i++) {
        void *v = nvn_hm_val(tables[j], i);
        if (!v) continue;
        uint64_t k; memcpy(&k, nvn_hm_key(tables[j], i), 8); fn(k, (__bridge id)v, j);
    }
}
uint32_t own_drop_where_locked(int (^gone)(id o), void (^each)(uint64_t serial)) {
    uint32_t n = 0;
    for (int j = 0; j < 2; j++) {   // the keys first, then the deletes (a delete moves entries)
        nvn_hmap *t = j ? &g_ghost : &g_by_serial; uint64_t *ks = NULL; uint32_t nk = 0;
        for (uint32_t i = 0; i < t->cap; i++) {
            void *v = nvn_hm_val(t, i);
            if (!v || !gone((__bridge id)v)) continue;
            uint64_t *nks = realloc(ks, (nk + 1) * sizeof *ks); if (!nks) ODIE("the dropped serials"); ks = nks; memcpy(&ks[nk++], nvn_hm_key(t, i), 8);
        }
        for (uint32_t i = 0; i < nk; i++) { if (j) ghost_del_locked(ks[i]); else live_del_locked(ks[i]); if (each) each(ks[i]); }
        n += nk; free(ks);
    }
    return n;
}
void own_drop_object(id obj) {
    if (!obj) return;
    pthread_mutex_lock(&g_smu);
    CFMutableSetRef gone = CFSetCreateMutable(NULL, 0, NULL);
    if (!gone) ODIE("the dropped texture set");
    CFSetAddValue(gone, (__bridge const void *)obj);
    uint64_t *sers = NULL; uint32_t nsers = 0;
    drop_entries_naming_locked(gone, 1, 1, &sers, &nsers);
    free(sers);
    CFRelease(gone);
    uint32_t n = 0; alias_key *ks = NULL;
    for (uint32_t i = 0; i < g_alias.cap; i++) {
        if (nvn_hm_val(&g_alias, i) != (__bridge void *)obj) continue;
        alias_key *nk = realloc(ks, (n + 1) * sizeof *nk); if (!nk) ODIE("the dropped shared keys");
        ks = nk; memcpy(&ks[n++], nvn_hm_key(&g_alias, i), sizeof *ks);
    }
    for (uint32_t j = 0; j < n; j++) alias_del(&ks[j]);
    free(ks);
    pthread_mutex_unlock(&g_smu);
}
static void expect_one(CFMutableDictionaryRef want, id o) {   // o, each texture it is a view of, and any backing buffer, once more
    id last = nil;
    for (; o; o = [o respondsToSelector:@selector(parentTexture)] ? ((id<MTLTexture>)o).parentTexture : nil) {
        last = o;
        CFDictionarySetValue(want, (__bridge const void *)o, (const void *)((uintptr_t)CFDictionaryGetValue(want, (__bridge const void *)o) + 1));
    }
    if (last && [last respondsToSelector:@selector(buffer)]) {
        id buf = ((id<MTLTexture>)last).buffer;
        if (buf) CFDictionarySetValue(want, (__bridge const void *)buf, (const void *)((uintptr_t)CFDictionaryGetValue(want, (__bridge const void *)buf) + 1));
    }
}
static int counts_match(const char *what, CFMutableDictionaryRef want, const nvn_hmap *held, char *why, size_t n) {
    for (uint32_t i = 0; i < held->cap; i++) {
        void *v = nvn_hm_val(held, i);
        if (!v) continue;
        uintptr_t k; memcpy(&k, nvn_hm_key(held, i), sizeof k);
        uintptr_t w = (uintptr_t)CFDictionaryGetValue(want, (const void *)k);
        if (w != (uintptr_t)v) { snprintf(why, n, "%s count of %#lx: %lu, the tables say %lu", what, (unsigned long)k, (unsigned long)(uintptr_t)v, (unsigned long)w); return 0; }
    }
    if ((CFIndex)held->n != CFDictionaryGetCount(want)) { snprintf(why, n, "%s counts: %u objects, the tables hold %ld", what, held->n, (long)CFDictionaryGetCount(want)); return 0; }
    return 1;
}
int own_check_locked(char *why, size_t n) {
    CFMutableDictionaryRef live = CFDictionaryCreateMutable(NULL, 0, NULL, NULL), ghost = CFDictionaryCreateMutable(NULL, 0, NULL, NULL);
    for (uint32_t i = 0; i < g_by_serial.cap; i++) { void *v = nvn_hm_val(&g_by_serial, i); if (v) expect_one(live, (__bridge id)v); }
    for (uint32_t i = 0; i < g_tex_pins.cap; i++) { tex_pin *pin = nvn_hm_val(&g_tex_pins, i); if (pin && pin->object) expect_one(live, (__bridge id)pin->object); }
    for (uint32_t i = 0; i < g_ghost.cap; i++) { void *v = nvn_hm_val(&g_ghost, i); if (v) expect_one(ghost, (__bridge id)v); }
    int ok = counts_match("live", live, &g_by_serial_held, why, n) && counts_match("ghost", ghost, &g_ghost_held, why, n);
    // Each ghost serial has one place in the list of use and each place a ghost serial (a place left behind would evict a later entry of the serial, one missing would keep its
    // entry for good), the list's links agree both ways, and its uses go from oldest to newest (ghost_trim stops at the first entry in use)
    uint32_t places = 0; const ghost_use *prev = NULL;
    for (const ghost_use *u = g_ghost_lru; ok && u; prev = u, u = u->next) {
        if (++places > g_ghost_use.n) { snprintf(why, n, "the ghost list is longer than its %u records (a cycle)", g_ghost_use.n); ok = 0; break; }
        if (u->prev != prev) { snprintf(why, n, "ghost list: serial %llu's back link is wrong", (unsigned long long)u->serial); ok = 0; }
        else if (nvn_hm_get(&g_ghost_use, &u->serial) != u) { snprintf(why, n, "ghost list: serial %llu's record is not the one its table names", (unsigned long long)u->serial); ok = 0; }
        else if (!nvn_hm_get(&g_ghost, &u->serial)) { snprintf(why, n, "ghost list: serial %llu has no ghost entry", (unsigned long long)u->serial); ok = 0; }
        else if (prev && (u->frame < prev->frame || u->sub < prev->sub)) { snprintf(why, n, "ghost list: serial %llu (frame %llu, submission %llu) used before the one ahead of it", (unsigned long long)u->serial, (unsigned long long)u->frame, (unsigned long long)u->sub); ok = 0; }
    }
    if (ok && prev != g_ghost_mru) { snprintf(why, n, "the ghost list does not end at its most recently used entry"); ok = 0; }
    if (ok && (places != g_ghost.n || g_ghost_use.n != g_ghost.n)) { snprintf(why, n, "%u places in the ghost list, %u records, %u ghost serials", places, g_ghost_use.n, g_ghost.n); ok = 0; }
    // The pool index: each indexed serial is a live texture object's and lies in its pool's set, and each set holds only serials indexed under that pool
    uint64_t in_sets = 0;
    for (uint32_t i = 0; ok && i < g_pool_tex.cap; i++) {
        CFSetRef set = nvn_hm_val(&g_pool_tex, i); if (!set) continue;
        uintptr_t pool; memcpy(&pool, nvn_hm_key(&g_pool_tex, i), sizeof pool);
        CFIndex m = CFSetGetCount(set); in_sets += (uint64_t)m;
        if (!m) { snprintf(why, n, "pool %#lx has an empty set of live textures", (unsigned long)pool); ok = 0; break; }
        const void **vs = malloc((size_t)m * sizeof *vs); if (!vs) ODIE("the check's pool index"); CFSetGetValues(set, vs);
        for (CFIndex j = 0; ok && j < m; j++) {
            uint64_t serial = (uint64_t)(uintptr_t)vs[j];
            if ((uintptr_t)nvn_hm_get(&g_tex_pool, &serial) != pool) { snprintf(why, n, "serial %llu is in pool %#lx's set but indexed under another", (unsigned long long)serial, (unsigned long)pool); ok = 0; }
            else if (!nvn_hm_get(&g_tex_live, &serial)) { snprintf(why, n, "serial %llu is in pool %#lx's set but not live", (unsigned long long)serial, (unsigned long)pool); ok = 0; }
        }
        free(vs);
    }
    if (ok && in_sets != g_tex_pool.n) { snprintf(why, n, "%llu serials in the pools' sets, %u indexed", (unsigned long long)in_sets, g_tex_pool.n); ok = 0; }
    // The sharing table: g_alias_set is the set of its textures, each key lies in every cell its bytes reach and in no other, and a last lookup is kept for entries only
    CFMutableSetRef vals = CFSetCreateMutable(NULL, 0, NULL); uint64_t want_ents = 0;
    for (uint32_t i = 0; ok && i < g_alias.cap; i++) {
        void *av = nvn_hm_val(&g_alias, i);
        if (!av) continue;
        const alias_key *k = (const alias_key *)(const void *)nvn_hm_key(&g_alias, i);
        CFSetAddValue(vals, av);
        if (!own_shared_locked((__bridge id)av)) { snprintf(why, n, "shared texture %p (pool %#llx offset %#llx) is not in the set of shared textures", av, (unsigned long long)k->pool, (unsigned long long)k->off); ok = 0; break; }
        nvn_texlayout L; nvn_tex_layout(&k->d, &L);
        int64_t end = k->off + (int64_t)L.size, c1 = (end > k->off ? end - 1 : k->off) >> ALIAS_CELL;
        for (int64_t c = k->off >> ALIAS_CELL; ok && c <= c1; c++) {
            uint64_t ck[2] = {k->pool, (uint64_t)c}; const alias_cell *v = nvn_hm_get(&g_alias_cells, ck); uint32_t j = 0;
            if (v) for (; j < v->n; j++) if (!memcmp(&v->e[j].k, k, sizeof *k)) break;
            if (!v || j == v->n) { snprintf(why, n, "shared entry (pool %#llx offset %#llx) is missing from cell %lld of the index", (unsigned long long)k->pool, (unsigned long long)k->off, (long long)c); ok = 0; }
            want_ents++;
        }
    }
    uint64_t ents = 0;
    for (uint32_t i = 0; ok && i < g_alias_cells.cap; i++) { const alias_cell *c = nvn_hm_val(&g_alias_cells, i); if (c) ents += c->n; }
    if (ok && ents != want_ents) { snprintf(why, n, "%llu index entries for the %llu cells the shared entries reach", (unsigned long long)ents, (unsigned long long)want_ents); ok = 0; }
    CFIndex nset = g_alias_set ? CFSetGetCount(g_alias_set) : 0;
    if (ok && nset != CFSetGetCount(vals)) { snprintf(why, n, "%ld textures in the set of shared textures, %ld in the table", (long)nset, (long)CFSetGetCount(vals)); ok = 0; }
    for (uint32_t i = 0; ok && i < g_alias_seen.cap; i++)
        if (nvn_hm_val(&g_alias_seen, i) && !nvn_hm_get(&g_alias, nvn_hm_key(&g_alias_seen, i))) { snprintf(why, n, "a last lookup kept for a key with no shared entry"); ok = 0; }
    CFRelease(vals);
    // A retired object waits only while an entry holds it: the last count going hands it back (retire_resume)
    for (uint32_t i = 0; ok && i < g_retire_wait.cap; i++) {
        void *w = nvn_hm_val(&g_retire_wait, i);
        if (w && !entry_holds(w)) { snprintf(why, n, "retired object %p waits with no entry holding it", w); ok = 0; }
    }
    CFRelease(live); CFRelease(ghost);
    return ok;
}
