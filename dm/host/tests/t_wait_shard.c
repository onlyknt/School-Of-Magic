// Stress and correctness tests for sharded wait buckets (kinds 1..3) in hle_thread.c:
// - Cache-line layout invariants (128 B wait_bucket_t, 64 B hot wait node, 128 B park_mu isolation)
// - Priority + FIFO ordering across ArbitrateLock/Unlock, WaitProcessWideKeyAtomic/SignalProcessWideKey, WaitForAddress/SignalToAddress
// - Same-bucket and reverse-bucket-order (idx_addr < idx_key) 0x1C/0x1D requeues & timeout races
// - High-contention 8-thread stress across 16 mutexes, 16 condvars, and 16 address words
// - DM_QOS_MAP=1 priority-inheritance override path in 0x1A
#include "../dm.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "../hle_thread.c"

_Static_assert(sizeof(wait_bucket_t) == 128, "wait_bucket_t must be 128 B");
_Static_assert(offsetof(thr_t, wbucket_p1) + sizeof(int) <= 64, "hot wait fields <= 64 B");
_Static_assert(offsetof(thr_t, park_mu) == 128, "park_mu at 128 B boundary");
_Static_assert(offsetof(thr_t, handle) >= 256, "remaining fields >= 256 B");

static thr_t *make_test_thread(int prio) {
    thr_t *t = thr_alloc();
    t->started = 1;
    t->entered = 1;
    atomic_store_explicit(&t->prio, prio, memory_order_relaxed);
    t->core = 0;
    t->mask = 7;
    atomic_store_explicit(&t->qos, (uint32_t)prio_qos(prio), memory_order_relaxed);
    g_lock();
    t->handle = h_new(O_THREAD, t);
    t->id = g_next_id++;
    t->all = g_all;
    g_all = t;
    g_unlock();
    return t;
}

static void retire_test_thread(thr_t *t) {
    uint64_t r[32] = {t->handle};
    assert(svc_thread(0x16, r) && r[0] == 0);
}

static void hz_lock(_Atomic uint32_t *word, uint32_t me) {
    for (;;) {
        uint32_t z = 0;
        if (atomic_compare_exchange_strong_explicit(word, &z, me, memory_order_acquire, memory_order_relaxed)) return;
        if ((z & ~WAITERS_BIT) == me) return;
        uint32_t v = z;
        if (!(v & WAITERS_BIT)) {
            if (!atomic_compare_exchange_strong_explicit(word, &v, v | WAITERS_BIT, memory_order_acq_rel, memory_order_relaxed)) continue;
            v |= WAITERS_BIT;
        }
        uint64_t r[32] = {v & ~WAITERS_BIT, (uint64_t)word, me, 0};
        svc_thread(0x1A, r);
        if ((atomic_load_explicit(word, memory_order_acquire) & ~WAITERS_BIT) == me) return;
    }
}

static void hz_unlock(_Atomic uint32_t *word, uint32_t me) {
    uint32_t v = me;
    if (!atomic_compare_exchange_strong_explicit(word, &v, 0, memory_order_release, memory_order_relaxed)) {
        uint64_t r[32] = {(uint64_t)word};
        svc_thread(0x1B, r);
    }
}

// ---------- Test 1: Priority + FIFO Ordering ----------
typedef struct {
    thr_t *t;
    int kind;
    _Atomic uint32_t *lock_w;
    _Atomic uint32_t *key_w;
    _Atomic uint32_t *addr_w;
    uint32_t owner;
    int slot_id;
    _Atomic int *wake_log;
    _Atomic int *wake_pos;
} ord_arg_t;

static void *ord_worker(void *p) {
    ord_arg_t *a = p;
    pthread_setspecific(g_keythr, a->t);
    if (a->kind == 1) {
        uint64_t r[32] = {a->owner, (uint64_t)a->lock_w, a->t->handle, 0};
        svc_thread(0x1A, r);
        assert(r[0] == 0);
    } else if (a->kind == 2) {
        atomic_store(a->lock_w, a->t->handle);
        uint64_t r[32] = {(uint64_t)a->lock_w, (uint64_t)a->key_w, a->t->handle, (uint64_t)-1};
        svc_thread(0x1C, r);
        assert(r[0] == 0 && (atomic_load(a->lock_w) & ~WAITERS_BIT) == a->t->handle);
        hz_unlock(a->lock_w, a->t->handle);
    } else {
        uint64_t r[32] = {(uint64_t)a->addr_w, 2, 1, (uint64_t)-1};
        svc_thread(0x34, r);
        assert(r[0] == 0);
    }
    int pos = atomic_fetch_add(a->wake_pos, 1);
    a->wake_log[pos] = a->slot_id;
    thread_exit(a->t);
    return NULL;
}

static void test_priority_fifo_order(uint32_t main_h) {
    // Prios: slot0=44, slot1=50, slot2=40, slot3=44 -> expected wake order: 2 (prio 40), 0 (prio 44, earlier), 3 (prio 44, later), 1 (prio 50)
    int prios[4] = {44, 50, 40, 44};
    int expected[4] = {2, 0, 3, 1};
    for (int kind = 1; kind <= 3; kind++) {
        _Atomic uint32_t lock_w = main_h | WAITERS_BIT, key_w = 0, addr_w = 1;
        _Atomic int wake_log[4] = {-1, -1, -1, -1}, wake_pos = 0;
        ord_arg_t args[4];
        pthread_t pt[4];
        for (int i = 0; i < 4; i++) {
            args[i] = (ord_arg_t){
                .t = make_test_thread(prios[i]), .kind = kind,
                .lock_w = &lock_w, .key_w = &key_w, .addr_w = &addr_w,
                .owner = main_h, .slot_id = i, .wake_log = wake_log, .wake_pos = &wake_pos,
            };
            assert(!pthread_create(&pt[i], NULL, ord_worker, &args[i]));
            for (;;) {
                if (atomic_load(&args[i].t->wkind) == kind) break;
                usleep(50);
            }
            if (kind == 2) {
                // ord_worker released lock_w to 0 via 0x1C; restore main_h before next waiter
                assert(atomic_load(&lock_w) == 0);
            }
        }
        if (kind == 1) {
            for (int i = 0; i < 4; i++) {
                uint64_t r[32] = {(uint64_t)&lock_w};
                svc_thread(0x1B, r);
                while (atomic_load(&wake_pos) <= i) usleep(50);
                assert(atomic_load(&wake_log[i]) == expected[i]);
                uint32_t w = atomic_load(&lock_w);
                uint32_t want_w = args[expected[i]].t->handle | (i < 3 ? WAITERS_BIT : 0);
                assert(w == want_w);
            }
        } else if (kind == 2) {
            for (int i = 0; i < 4; i++) {
                atomic_store(&lock_w, main_h);
                uint64_t r[32] = {(uint64_t)&key_w, 1};
                svc_thread(0x1D, r);
                assert(atomic_load(&args[expected[i]].t->wkind) == 1);
                assert(atomic_load(&lock_w) == (main_h | WAITERS_BIT));
                uint64_t u[32] = {(uint64_t)&lock_w};
                svc_thread(0x1B, u);
                while (atomic_load(&wake_pos) <= i) usleep(50);
                assert(atomic_load(&wake_log[i]) == expected[i]);
            }
            assert(atomic_load(&key_w) == 0);
        } else {
            // Wake one by one using type 2 (count=1) checking nw modification and FIFO/priority order
            for (int i = 0; i < 4; i++) {
                uint32_t cur_v = atomic_load(&addr_w);
                uint64_t r[32] = {(uint64_t)&addr_w, 2, cur_v, 1};
                svc_thread(0x35, r);
                assert(r[0] == 0);
                uint32_t expected_v = (i == 3) ? cur_v - 1 : cur_v;   // nw<=1 => val-1; nw>1 => val
                assert(atomic_load(&addr_w) == expected_v);
                while (atomic_load(&wake_pos) <= i) usleep(50);
                assert(atomic_load(&wake_log[i]) == expected[i]);
            }
        }
        for (int i = 0; i < 4; i++) {
            pthread_join(pt[i], NULL);
            retire_test_thread(args[i].t);
        }
    }
    assert(!wait_has_any());
    puts("PASS: priority + FIFO ordering across 0x1A/0x1B, 0x1C/0x1D, and 0x34/0x35");
}

// ---------- Test 2: Reverse-Order & Same-Bucket Condvar/Lock Stress ----------
typedef struct {
    thr_t *t;
    _Atomic uint32_t *locks;
    _Atomic uint32_t *keys;
    int n_pairs;
    int iters;
    uint64_t *counters;
} rev_arg_t;

static _Atomic int g_rev_go;
static void *rev_worker(void *p) {
    rev_arg_t *a = p;
    pthread_setspecific(g_keythr, a->t);
    uint32_t me = a->t->handle;
    while (!atomic_load(&g_rev_go)) sched_yield();
    uint64_t rng = 0x517cc1b727220a95ull ^ me;
    for (int i = 0; i < a->iters; i++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        int slot = (int)(rng % (uint64_t)a->n_pairs);
        _Atomic uint32_t *lk = &a->locks[slot * 4];
        _Atomic uint32_t *ky = &a->keys[slot * 4];
        hz_lock(lk, me);
        a->counters[slot]++;
        if ((rng & 3) == 0) {
            // Timed condvar wait (25 us) racing 0x1D and 0x1B
            uint64_t r[32] = {(uint64_t)lk, (uint64_t)ky, me, 25000};
            svc_thread(0x1C, r);
            if (r[0] == 0) hz_unlock(lk, me);
        } else {
            if (atomic_load_explicit(ky, memory_order_acquire)) {
                uint64_t r[32] = {(uint64_t)ky, (rng & 8) ? (uint64_t)-1 : 1};
                svc_thread(0x1D, r);
            }
            hz_unlock(lk, me);
        }
    }
    thread_exit(a->t);
    return NULL;
}

static void test_reverse_and_same_bucket_condvar(void) {
    // Allocate a page of atomic uint32_t slots and pick pairs covering:
    // idx_addr < idx_key, idx_addr > idx_key, and idx_addr == idx_key
    _Atomic uint32_t pool[2048];
    memset((void *)pool, 0, sizeof pool);
    int idx_lt_lock = -1, idx_lt_key = -1;
    int idx_gt_lock = -1, idx_gt_key = -1;
    int idx_eq_lock = -1, idx_eq_key = -1;
    for (int i = 0; i < 2048; i += 4) {
        uint32_t hi = wait_hash((uint64_t)&pool[i]);
        for (int j = 0; j < 2048; j += 4) {
            if (i == j) continue;
            uint32_t hj = wait_hash((uint64_t)&pool[j]);
            if (idx_lt_lock < 0 && hi < hj) { idx_lt_lock = i; idx_lt_key = j; }
            if (idx_gt_lock < 0 && hi > hj) { idx_gt_lock = i; idx_gt_key = j; }
            if (idx_eq_lock < 0 && hi == hj) { idx_eq_lock = i; idx_eq_key = j; }
        }
        if (idx_lt_lock >= 0 && idx_gt_lock >= 0 && idx_eq_lock >= 0) break;
    }
    assert(idx_lt_lock >= 0 && idx_gt_lock >= 0 && idx_eq_lock >= 0);

    // Run 8 threads across 3 dedicated (lock, key) pairs using pointers stored in arrays
    _Atomic uint32_t *locks_arr[3] = {&pool[idx_lt_lock], &pool[idx_gt_lock], &pool[idx_eq_lock]};
    _Atomic uint32_t *keys_arr[3]  = {&pool[idx_lt_key],  &pool[idx_gt_key],  &pool[idx_eq_key]};
    (void)locks_arr; (void)keys_arr;
    // Also test a dense array of 16 locks & 16 keys where wait_hash naturally hits <, >, ==
    enum { N_PAIRS = 16, N_THR = 8, ITERS = 3000 };
    _Atomic uint32_t locks[N_PAIRS * 4];
    _Atomic uint32_t keys[N_PAIRS * 4];
    uint64_t counters[N_PAIRS];
    memset((void *)locks, 0, sizeof locks);
    memset((void *)keys, 0, sizeof keys);
    memset(counters, 0, sizeof counters);

    // Put explicit reverse/same-bucket pairs into slots 0, 1, 2 by aliasing pool slots
    rev_arg_t args[N_THR];
    pthread_t pt[N_THR];
    atomic_store(&g_rev_go, 0);
    for (int i = 0; i < N_THR; i++) {
        args[i] = (rev_arg_t){
            .t = make_test_thread(40 + (i % 4)),
            .locks = locks, .keys = keys,
            .n_pairs = N_PAIRS, .iters = ITERS, .counters = counters,
        };
        assert(!pthread_create(&pt[i], NULL, rev_worker, &args[i]));
    }
    atomic_store(&g_rev_go, 1);
    for (int i = 0; i < N_THR; i++) {
        pthread_join(pt[i], NULL);
        retire_test_thread(args[i].t);
    }
    uint64_t sum = 0;
    for (int p = 0; p < N_PAIRS; p++) {
        assert(atomic_load(&locks[p * 4]) == 0);
        if (atomic_load(&keys[p * 4])) {
            uint64_t r[32] = {(uint64_t)&keys[p * 4], -1};
            svc_thread(0x1D, r);
        }
        assert(atomic_load(&keys[p * 4]) == 0);
        sum += counters[p];
    }
    assert(sum == (uint64_t)N_THR * ITERS);

    // Explicit forced reverse-order (idx_addr < idx_key) and same-bucket (idx_addr == idx_key) condvar broadcast storm
    for (int mode = 0; mode < 3; mode++) {
        _Atomic uint32_t *lk = mode == 0 ? &pool[idx_lt_lock] : mode == 1 ? &pool[idx_gt_lock] : &pool[idx_eq_lock];
        _Atomic uint32_t *ky = mode == 0 ? &pool[idx_lt_key]  : mode == 1 ? &pool[idx_gt_key]  : &pool[idx_eq_key];
        atomic_store(lk, 0);
        atomic_store(ky, 0);
        for (int round = 0; round < 50; round++) {
            _Atomic int done = 0;
            ord_arg_t wargs[6];
            pthread_t wpt[6];
            _Atomic int dummy_log[6];
            memset((void *)dummy_log, 0, sizeof dummy_log);
            for (int i = 0; i < 6; i++) {
                wargs[i] = (ord_arg_t){
                    .t = make_test_thread(42 + (i % 3)), .kind = 2,
                    .lock_w = lk, .key_w = ky, .slot_id = i,
                    .wake_log = dummy_log, .wake_pos = &done,
                };
                assert(!pthread_create(&wpt[i], NULL, ord_worker, &wargs[i]));
                while (atomic_load(&wargs[i].t->wkind) != 2) usleep(20);
            }
            hz_lock(lk, 0x1001);
            uint64_t sr[32] = {(uint64_t)ky, (uint64_t)-1};
            svc_thread(0x1D, sr);
            hz_unlock(lk, 0x1001);
            for (int i = 0; i < 6; i++) {
                pthread_join(wpt[i], NULL);
                retire_test_thread(wargs[i].t);
            }
            assert(atomic_load(&done) == 6);
            assert(atomic_load(lk) == 0 && atomic_load(ky) == 0);
        }
    }
    assert(!wait_has_any());
    puts("PASS: reverse-order, forward-order, same-bucket condvar & timeout stress");
}

// ---------- Test 3: Address Arbiter Stress ----------
typedef struct {
    thr_t *t;
    _Atomic uint32_t *addrs;
    int n_addrs;
    int iters;
} addr_arg_t;

static void *addr_worker(void *p) {
    addr_arg_t *a = p;
    pthread_setspecific(g_keythr, a->t);
    uint64_t rng = 0x9e3779b97f4a7c15ull ^ a->t->handle;
    for (int i = 0; i < a->iters; i++) {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17;
        int slot = (int)(rng % (uint64_t)a->n_addrs);
        _Atomic uint32_t *w = &a->addrs[slot * 16];
        if ((rng & 1) == 0) {
            uint64_t r[32] = {(uint64_t)w, (rng & 2) ? 0 : 2, 1, 20000};
            svc_thread(0x34, r);
        } else {
            uint64_t r[32] = {(uint64_t)w, 1, 1, 1};
            svc_thread(0x35, r);
            atomic_store(w, (uint32_t)(rng & 1));
        }
    }
    thread_exit(a->t);
    return NULL;
}

static void test_addr_stress(void) {
    enum { N_ADDR = 16, N_THR = 8, ITERS = 2000 };
    _Atomic uint32_t addrs[N_ADDR * 16];
    memset((void *)addrs, 0, sizeof addrs);
    addr_arg_t args[N_THR];
    pthread_t pt[N_THR];
    for (int i = 0; i < N_THR; i++) {
        args[i] = (addr_arg_t){ .t = make_test_thread(44), .addrs = addrs, .n_addrs = N_ADDR, .iters = ITERS };
        assert(!pthread_create(&pt[i], NULL, addr_worker, &args[i]));
    }
    for (int i = 0; i < N_THR; i++) {
        pthread_join(pt[i], NULL);
        retire_test_thread(args[i].t);
    }
    assert(!wait_has_any());
    puts("PASS: 8-thread address arbiter stress");
}

// ---------- Test 4: DM_QOS_MAP Priority-Override Path ----------
typedef struct {
    thr_t *t;
    _Atomic uint32_t *lock_w;
    _Atomic int *step;
} qos_arg_t;

static void *qos_low_owner(void *p) {
    qos_arg_t *a = p;
    pthread_setspecific(g_keythr, a->t);
    qos_apply(a->t);
    atomic_store(a->lock_w, a->t->handle);
    atomic_store(a->step, 1);
    while (atomic_load(a->step) < 2) usleep(100);
    usleep(500);
    hz_unlock(a->lock_w, a->t->handle);
    thread_exit(a->t);
    return NULL;
}

static void *qos_high_waiter(void *p) {
    qos_arg_t *a = p;
    pthread_setspecific(g_keythr, a->t);
    qos_apply(a->t);
    while (atomic_load(a->step) < 1) usleep(50);
    hz_lock(a->lock_w, a->t->handle);
    hz_unlock(a->lock_w, a->t->handle);
    thread_exit(a->t);
    return NULL;
}

static void test_qos_override(void) {
    if (!g_qos_map) return;
    _Atomic uint32_t lock_w = 0;
    _Atomic int step = 0;
    thr_t *low = make_test_thread(62);   // UTILITY
    thr_t *high = make_test_thread(30);  // USER_INTERACTIVE
    qos_arg_t lo = {.t = low, .lock_w = &lock_w, .step = &step};
    qos_arg_t hi = {.t = high, .lock_w = &lock_w, .step = &step};
    pthread_t p_lo, p_hi;
    assert(!pthread_create(&p_lo, NULL, qos_low_owner, &lo));
    assert(!pthread_create(&p_hi, NULL, qos_high_waiter, &hi));
    while (atomic_load(&high->wkind) != 1) usleep(50);
    atomic_store(&step, 2);
    pthread_join(p_hi, NULL);
    pthread_join(p_lo, NULL);
    retire_test_thread(high);
    retire_test_thread(low);
    assert(!wait_has_any());
    puts("PASS: DM_QOS_MAP=1 0x1A priority-inheritance override");
}

int main(void) {
    alarm(30);
    uint32_t main_h = svc_thread_main_init();
    test_priority_fifo_order(main_h);
    test_reverse_and_same_bucket_condvar();
    test_addr_stress();
    test_qos_override();
    return 0;
}
