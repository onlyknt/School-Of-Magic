// Hash table unit tests: layout invariants, hash equivalence, static-init / accessor / shrink / clear behavior, and random insert / overwrite / delete / clear checked against a naive array model across key lengths (including 8, 16, 20, and 56-byte alias_key).
#include "../nvn/nvn_hmap.h"
#include <stdio.h>

#define KS 3000
static uint64_t rng = 88172645463325252ull;
static uint64_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17; return rng; }

static int g_rel_calls;
static void count_rel(void *v) { (void)v; g_rel_calls++; }

static int run_random(uint32_t klen, int ops) {
    static void *ref[KS]; memset(ref, 0, sizeof ref);
    uint32_t space = klen == 1 ? 256 : KS;
    nvn_hmap m; nvn_hm_init(&m, klen);
    uint8_t k[64]; int bad = 0, live = 0;
    for (int t = 0; t < ops && !bad; t++) {
        uint32_t x = (uint32_t)(rnd() % space); memset(k, 0xab, sizeof k); memcpy(k, &x, 4);
        if (klen >= 16) { uint64_t hi = (uint64_t)x * 0x9e3779b97f4a7c15ull; memcpy(k + 8, &hi, 8); }
        int op = (int)(rnd() % 10);
        if (op < 5) { void *v = (void *)(uintptr_t)(t + 1), *old = nvn_hm_put(&m, k, v); bad |= old != ref[x]; live += !ref[x]; ref[x] = v; }
        else if (op < 8) { void *old = nvn_hm_del(&m, k); bad |= old != ref[x]; live -= !!ref[x]; ref[x] = NULL; }
        else bad |= nvn_hm_get(&m, k) != ref[x];
        if (t % 50000 == 49999) { nvn_hm_clear(&m, NULL); memset(ref, 0, sizeof ref); live = 0; }
        bad |= (int)m.n != live;
    }
    for (uint32_t x = 0; x < space && !bad; x++) {
        memset(k, 0xab, sizeof k); memcpy(k, &x, 4);
        if (klen >= 16) { uint64_t hi = (uint64_t)x * 0x9e3779b97f4a7c15ull; memcpy(k + 8, &hi, 8); }
        bad |= nvn_hm_get(&m, k) != ref[x];
    }
    printf("key length %2u: %d random operations + full comparison of %u keys at the end, expected identical → got %s (%u entries at the end, capacity %u)\n", klen, ops, space, bad ? "different ✗" : "identical ✓", m.n, m.cap);
    nvn_hm_free(&m);
    return bad;
}

static int check_layout_and_hashes(void) {
    int bad = 0;
    bad |= sizeof(nvn_hm_slot8) != 16;
    bad |= nvn_hm_stride(8) != 16;
    bad |= nvn_hm_stride(16) != 24;
    bad |= nvn_hm_stride(20) != 32;
    bad |= nvn_hm_stride(56) != 64;
    for (int i = 0; i < 4096 && !bad; i++) {
        uint64_t k[2] = { rnd(), rnd() };
        bad |= nvn_hm_hash8(k[0]) != nvn_hm_hash(&k[0], 8);
        bad |= nvn_hm_hash16(k[0], k[1]) != nvn_hm_hash(k, 16);
    }
    printf("layout & hash equivalence: expected 16/24/32/64 strides and identical hash8/hash16 → got %s\n", bad ? "mismatch ✗" : "ok ✓");
    return bad;
}

static int check_static_init_and_helpers(void) {
    int bad = 0;
    nvn_hmap m8 = {.klen = 8}, m16 = {.klen = 16};
    uint64_t k8 = 0x1122334455667788ull;
    uint64_t k16[2] = {0xaabbccddeeff0011ull, 0x9988776655443322ull};

    bad |= nvn_hm_get(&m8, &k8) != NULL || nvn_hm_del(&m8, &k8) != NULL;
    bad |= nvn_hm_get(&m16, k16) != NULL || nvn_hm_del(&m16, k16) != NULL;
    bad |= nvn_hm_put(&m8, &k8, (void *)0x100) != NULL || nvn_hm_get(&m8, &k8) != (void *)0x100;
    bad |= nvn_hm_put(&m16, k16, (void *)0x200) != NULL || nvn_hm_get(&m16, k16) != (void *)0x200;

    // In-place value replacement via nvn_hm_valp + key inspection via nvn_hm_key
    int found8 = 0;
    for (uint32_t i = 0; i < m8.cap; i++) {
        void **vp = nvn_hm_valp(&m8, i);
        if (*vp) {
            uint64_t got_k; memcpy(&got_k, nvn_hm_key(&m8, i), 8);
            bad |= got_k != k8 || *vp != (void *)0x100;
            *vp = (void *)0x101;
            found8++;
        }
    }
    bad |= found8 != 1 || nvn_hm_get(&m8, &k8) != (void *)0x101;

    // Release callback + shrink/compaction via nvn_hm_alloc_cap + free/reuse
    g_rel_calls = 0;
    nvn_hm_clear(&m8, count_rel);
    bad |= g_rel_calls != 1 || m8.n != 0 || nvn_hm_get(&m8, &k8) != NULL;
    for (uint64_t i = 1; i <= 200; i++) nvn_hm_put(&m8, &i, (void *)(uintptr_t)(i * 10));
    bad |= m8.n != 200 || m8.cap < 256;
    for (uint64_t i = 10; i <= 200; i++) nvn_hm_del(&m8, &i);
    nvn_hmap old = m8;
    bad |= !nvn_hm_alloc_cap(&m8, 64);
    for (uint32_t i = 0; i < old.cap; i++) {
        void *v = nvn_hm_val(&old, i);
        if (v) nvn_hm_put(&m8, nvn_hm_key(&old, i), v);
    }
    free(old.slots);
    bad |= m8.cap != 64 || m8.n != 9;
    for (uint64_t i = 1; i <= 9; i++) bad |= nvn_hm_get(&m8, &i) != (void *)(uintptr_t)(i * 10);

    nvn_hm_free(&m8);
    bad |= m8.slots != NULL || m8.cap != 0 || m8.n != 0;
    bad |= nvn_hm_put(&m8, &k8, (void *)0x300) != NULL || nvn_hm_get(&m8, &k8) != (void *)0x300;
    nvn_hm_free(&m8);
    nvn_hm_free(&m16);

    printf("static-init & helper invariants: expected pass → got %s\n", bad ? "failed ✗" : "ok ✓");
    return bad;
}

int main(void) {
    uint32_t klens[] = {1, 7, 8, 16, 20, 24, 56};
    int fail = check_layout_and_hashes() + check_static_init_and_helpers();
    for (size_t i = 0; i < sizeof klens / sizeof klens[0]; i++) fail += run_random(klens[i], 190000);
    printf("== %zu checks, %d failed ==\n", 2 + sizeof klens / sizeof klens[0], fail);
    return fail != 0;
}
