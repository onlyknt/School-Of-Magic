// Open-addressing hash table from fixed-length byte keys -> pointers (linear probing + backward shift on deletion, no tombstones).
// The replay hot path uses it instead of NSDictionary: keys are not boxed, no allocation, a lookup does only one hash + key compare.
// Interleaved slot layout ({ void *val; uint8_t key[]; }, 8-byte aligned stride) keeps val and key in the same 64 B L1D cache line (16 B = 4 slots/line for 8 B keys).
// No locking: callers protect it with their own locks. Ownership of values belongs to the caller (put / del return the replaced / deleted old value). Unit test tests/t_hmap.c.
#pragma once
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

typedef struct { void *val; uint64_t key; } nvn_hm_slot8;   // 16 B: 4 interleaved slots per 64 B L1D cache line
typedef struct { uint8_t *slots; uint32_t klen, stride, cap, n; } nvn_hmap;   // slot val == NULL means an empty slot

static inline uint32_t nvn_hm_stride(uint32_t klen) { return (uint32_t)((sizeof(void *) + (size_t)klen + 7u) & ~(size_t)7u); }
static inline uint8_t *nvn_hm_slot(const nvn_hmap *m, uint32_t i) { return m->slots + (size_t)i * m->stride; }
static inline void **nvn_hm_valp(const nvn_hmap *m, uint32_t i) { return (void **)(void *)nvn_hm_slot(m, i); }
static inline void *nvn_hm_val(const nvn_hmap *m, uint32_t i) { return *nvn_hm_valp(m, i); }
static inline uint8_t *nvn_hm_key(const nvn_hmap *m, uint32_t i) { return nvn_hm_slot(m, i) + sizeof(void *); }

static inline int nvn_hm_alloc_cap(nvn_hmap *m, uint32_t cap) {
    uint32_t stride = m->stride ? m->stride : nvn_hm_stride(m->klen);
    uint8_t *slots = cap ? calloc(cap, stride) : NULL;
    if (cap && !slots) return 0;
    m->slots = slots; m->stride = stride; m->cap = cap; m->n = 0;
    return 1;
}
static inline void nvn_hm_free(nvn_hmap *m) { free(m->slots); m->slots = NULL; m->cap = 0; m->n = 0; }

static inline uint64_t nvn_hm_hash(const void *k, uint32_t len) {
    const uint8_t *p = k; uint64_t h = 0x9e3779b97f4a7c15ull ^ len;
    for (; len >= 8; p += 8, len -= 8) { uint64_t w; memcpy(&w, p, 8); h = (h ^ w) * 0xff51afd7ed558ccdull; h ^= h >> 32; }
    if (len) { uint64_t w = 0; memcpy(&w, p, len); h = (h ^ w) * 0xff51afd7ed558ccdull; }
    h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ull; h ^= h >> 33;
    return h;
}
static inline uint64_t nvn_hm_hash8(uint64_t w) {
    uint64_t h = (0x9e3779b97f4a7c15ull ^ 8ull ^ w) * 0xff51afd7ed558ccdull;
    h ^= h >> 32;
    h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ull; h ^= h >> 33;
    return h;
}
static inline uint64_t nvn_hm_hash16(uint64_t k0, uint64_t k1) {
    uint64_t h = (0x9e3779b97f4a7c15ull ^ 16ull ^ k0) * 0xff51afd7ed558ccdull;
    h ^= h >> 32;
    h = (h ^ k1) * 0xff51afd7ed558ccdull;
    h ^= h >> 32;
    h ^= h >> 33; h *= 0xc4ceb9fe1a85ec53ull; h ^= h >> 33;
    return h;
}

static inline void nvn_hm_init(nvn_hmap *m, uint32_t klen) { memset(m, 0, sizeof *m); m->klen = klen; m->stride = nvn_hm_stride(klen); }

static inline void *nvn_hm_get(const nvn_hmap *m, const void *k) {
    if (!m->n) return NULL;
    uint32_t mask = m->cap - 1;
    if (m->klen == 8) {   // 8-byte keys (serials, pointers): one 16 B slot read per probe instead of separate vals[]/keys[] L1D fills + memcmp
        uint64_t kk; memcpy(&kk, k, 8);
        const nvn_hm_slot8 *s = (const nvn_hm_slot8 *)(const void *)m->slots;
        for (uint32_t i = (uint32_t)nvn_hm_hash8(kk) & mask;; i = (i + 1) & mask) {
            void *v = s[i].val;
            if (!v) return NULL;
            if (s[i].key == kk) return v;
        }
    }
    if (m->klen == 16) {
        uint64_t k0, k1; memcpy(&k0, k, 8); memcpy(&k1, (const uint8_t *)k + 8, 8);
        for (uint32_t i = (uint32_t)nvn_hm_hash16(k0, k1) & mask;; i = (i + 1) & mask) {
            const uint8_t *slot = m->slots + (size_t)i * 24u;
            void *v = *(void *const *)(const void *)slot;
            if (!v) return NULL;
            uint64_t s0, s1; memcpy(&s0, slot + sizeof(void *), 8); memcpy(&s1, slot + sizeof(void *) + 8, 8);
            if (s0 == k0 && s1 == k1) return v;
        }
    }
    uint32_t stride = m->stride, klen = m->klen;
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, klen) & mask;; i = (i + 1) & mask) {
        const uint8_t *slot = m->slots + (size_t)i * stride;
        void *v = *(void *const *)(const void *)slot;
        if (!v) return NULL;
        if (!memcmp(slot + sizeof(void *), k, klen)) return v;
    }
}

static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v);
static inline void nvn_hm_grow(nvn_hmap *m) {
    nvn_hmap o = *m;
    if (!nvn_hm_alloc_cap(m, o.cap ? o.cap * 2 : 64)) abort();
    if (o.klen == 8) {
        const nvn_hm_slot8 *os = (const nvn_hm_slot8 *)(const void *)o.slots;
        for (uint32_t i = 0; i < o.cap; i++) if (os[i].val) nvn_hm_put(m, &os[i].key, os[i].val);
    } else {
        for (uint32_t i = 0; i < o.cap; i++) {
            void *v = nvn_hm_val(&o, i);
            if (v) nvn_hm_put(m, nvn_hm_key(&o, i), v);
        }
    }
    free(o.slots);
}
// v must not be NULL; returns the old value for the same key (NULL if none)
static inline void *nvn_hm_put(nvn_hmap *m, const void *k, void *v) {
    if ((uint64_t)(m->n + 1) * 2 > (uint64_t)m->cap) nvn_hm_grow(m);   // Wave 13R: load factor <= 1/2 (was 3/4 - nvn_hm_get is the #1/#2 replay leaf hotspot; shorter probe chains, tables are small)
    uint32_t mask = m->cap - 1;
    if (m->klen == 8) {
        uint64_t kk; memcpy(&kk, k, 8);
        nvn_hm_slot8 *s = (nvn_hm_slot8 *)(void *)m->slots;
        for (uint32_t i = (uint32_t)nvn_hm_hash8(kk) & mask;; i = (i + 1) & mask) {
            void *old = s[i].val;
            if (!old) { s[i].val = v; s[i].key = kk; m->n++; return NULL; }
            if (s[i].key == kk) { s[i].val = v; return old; }
        }
    }
    uint32_t stride = m->stride, klen = m->klen;
    for (uint32_t i = (uint32_t)nvn_hm_hash(k, klen) & mask;; i = (i + 1) & mask) {
        uint8_t *slot = m->slots + (size_t)i * stride;
        void **vp = (void **)(void *)slot;
        void *old = *vp;
        if (!old) { memcpy(slot + sizeof(void *), k, klen); *vp = v; m->n++; return NULL; }
        if (!memcmp(slot + sizeof(void *), k, klen)) { *vp = v; return old; }
    }
}
// After deletion, shift back later entries on the same probe chain to fill the hole, so that a lookup can stop at the first empty slot
static inline void *nvn_hm_del(nvn_hmap *m, const void *k) {
    if (!m->n) return NULL;
    uint32_t mask = m->cap - 1;
    if (m->klen == 8) {
        uint64_t kk; memcpy(&kk, k, 8);
        nvn_hm_slot8 *s = (nvn_hm_slot8 *)(void *)m->slots;
        uint32_t i = (uint32_t)nvn_hm_hash8(kk) & mask;
        for (;; i = (i + 1) & mask) {
            if (!s[i].val) return NULL;
            if (s[i].key == kk) break;
        }
        void *old = s[i].val;
        for (uint32_t j = i;;) {
            s[i].val = NULL;
            for (;;) {
                j = (j + 1) & mask;
                if (!s[j].val) { m->n--; return old; }
                uint32_t h = (uint32_t)nvn_hm_hash8(s[j].key) & mask;
                if (i <= j ? (i < h && h <= j) : (i < h || h <= j)) continue;   // Ideal position is within (i, j]: cannot move forward
                break;
            }
            s[i] = s[j];
            i = j;
        }
    }
    uint32_t stride = m->stride, klen = m->klen, i = (uint32_t)nvn_hm_hash(k, klen) & mask;
    for (;; i = (i + 1) & mask) {
        uint8_t *si = m->slots + (size_t)i * stride;
        if (!*(void **)(void *)si) return NULL;
        if (!memcmp(si + sizeof(void *), k, klen)) break;
    }
    uint8_t *si = m->slots + (size_t)i * stride;
    void *old = *(void **)(void *)si;
    for (uint32_t j = i;;) {
        *(void **)(void *)si = NULL;
        uint8_t *sj;
        for (;;) {
            j = (j + 1) & mask;
            sj = m->slots + (size_t)j * stride;
            if (!*(void **)(void *)sj) { m->n--; return old; }
            uint32_t h = (uint32_t)nvn_hm_hash(sj + sizeof(void *), klen) & mask;
            if (i <= j ? (i < h && h <= j) : (i < h || h <= j)) continue;   // Ideal position is within (i, j]: cannot move forward
            break;
        }
        memcpy(si, sj, sizeof(void *) + klen);
        i = j;
        si = sj;
    }
}
// Clear; when rel is non-null, call it once for each value (releasing ownership)
static inline void nvn_hm_clear(nvn_hmap *m, void (*rel)(void *)) {
    for (uint32_t i = 0; i < m->cap; i++) {
        void **vp = nvn_hm_valp(m, i);
        if (*vp) { if (rel) rel(*vp); *vp = NULL; }
    }
    m->n = 0;
}
