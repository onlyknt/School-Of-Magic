// Milestone M7 white-box host tests:
// 1. Consecutive spin-pass cap (SPIN_PASS_YIELD=256 / SPIN_PASS_SLEEP=1024) & run resets.
// 2. 1 Hz cached dm_thermal_now() tightening (100 us spin poll / 250 us backoff start) + recovery.
// 3. Explicit DM_SPIN_POLL / DM_YIELD_BACKOFF overrides preserved under thermal >= 1.
// 4. thr_t alignment invariant (alignof(thr_t) <= 16).
#include "../dm.h"
#include <assert.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <time.h>
#include <unistd.h>

static _Atomic uint64_t test_clock = 10000000000ull;
static _Atomic int test_thermal = 0;
static _Atomic unsigned test_yields, test_sleeps, test_thermal_calls;
static _Atomic uint64_t test_last_sleep_ns;

static uint64_t test_now_ns(void) { return atomic_load(&test_clock); }
static int test_nanosleep(const struct timespec *ts, struct timespec *rem) {
    (void)rem;
    assert(ts->tv_sec >= 0 && ts->tv_nsec >= 0 && ts->tv_nsec < 1000000000);
    uint64_t ns = (uint64_t)ts->tv_sec * 1000000000ull + (uint64_t)ts->tv_nsec;
    atomic_store(&test_last_sleep_ns, ns);
    atomic_fetch_add(&test_sleeps, 1);
    return 0;
}
static int test_sched_yield(void) {
    atomic_fetch_add(&test_yields, 1);
    return 0;
}
static int test_dm_thermal_now(void) {
    atomic_fetch_add(&test_thermal_calls, 1);
    return atomic_load(&test_thermal);
}

#define now_ns test_now_ns
#define nanosleep test_nanosleep
#define sched_yield test_sched_yield
#define dm_thermal_now test_dm_thermal_now
#include "../hle_thread.c"
#undef dm_thermal_now
#undef sched_yield
#undef nanosleep
#undef now_ns

_Static_assert(_Alignof(thr_t) <= 16, "thr_t alignment must stay <= 16 for calloc tests");

int main(void) {
    alarm(20);
    unsetenv("DM_SPIN");
    unsetenv("DM_SPIN_POLL");
    unsetenv("DM_YIELD_BACKOFF");
    unsetenv("DM_YIELD_CLOCK");
    atomic_store(&test_thermal, 0);

    uint32_t me_handle = svc_thread_main_init();
    thr_t *me = pthread_getspecific(g_keythr);
    assert(me && me_handle != 0);

    // 1. Consecutive spin-pass cap: 255 passes < SPIN_PASS_YIELD do not yield;
    //    256..1023 yield; >= 1024 force backoff_sleep even before bo_start.
    for (int i = 0; i < 255; i++) {
        atomic_fetch_add(&test_clock, 100);
        dm_spin_wait(0, 0x1000);
    }
    assert(me->nspin == 255 && me->nyield == 0);
    assert(atomic_load(&test_yields) == 0 && atomic_load(&test_sleeps) == 0);

    atomic_fetch_add(&test_clock, 100);
    dm_spin_wait(0, 0x1000);   // 256th pass
    assert(me->nspin == 256 && me->nyield == 1);
    assert(atomic_load(&test_yields) == 1 && atomic_load(&test_sleeps) == 0);

    for (int i = 256; i < 1023; i++) {
        atomic_fetch_add(&test_clock, 100);
        dm_spin_wait(0, 0x1000);
    }
    assert(me->srun_passes == 1023);
    assert(atomic_load(&test_sleeps) == 0);

    atomic_fetch_add(&test_clock, 100);
    dm_spin_wait(0, 0x1000);   // 1024th pass -> backoff_sleep(10 us)
    assert(me->srun_passes == 1024 && atomic_load(&test_sleeps) == 1);
    assert(atomic_load(&test_last_sleep_ns) == 10000);
    puts("PASS: consecutive spin-pass cap yields at 256 and sleeps at 1024");

    // 2. Gap > SPIN_GAP_NS and intervening SVC reset srun_passes.
    atomic_fetch_add(&test_clock, SPIN_GAP_NS + 1);
    dm_spin_wait(0, 0x1000);
    assert(me->srun_passes == 1 && atomic_load(&test_sleeps) == 1);
    for (int i = 1; i < 255; i++) {
        atomic_fetch_add(&test_clock, 100);
        dm_spin_wait(0, 0x1000);
    }
    assert(me->srun_passes == 255);
    uint64_t r[32] = {0, me_handle};
    svc_thread(0x0C, r);
    assert(r[0] == 0);
    atomic_fetch_add(&test_clock, 100);
    dm_spin_wait(0, 0x1000);
    assert(me->srun_passes == 1);
    puts("PASS: SPIN_GAP_NS gap and intervening SVC reset srun_passes");

    // 3. Thermal tightening (thermal >= 1) and 1 Hz caching + recovery at thermal == 0.
    atomic_store(&test_thermal, 1);
    atomic_fetch_add(&test_clock, 1500000000ull);
    unsigned tcalls0 = atomic_load(&test_thermal_calls);
    unsigned y0 = atomic_load(&test_yields);
    unsigned s0 = atomic_load(&test_sleeps);
    dm_spin_wait(0, 0x2000);   // start new run + sample thermal=1
    assert(atomic_load(&test_thermal_calls) == tcalls0 + 1);
    // Step 10 x 10 us = 100 us (< 256 passes, < SPIN_GAP_NS per step): hits SPIN_THERMAL_POLL_NS (100 us)
    for (int i = 0; i < 9; i++) {
        atomic_fetch_add(&test_clock, 10000);
        dm_spin_wait(0, 0x2000);
    }
    assert(atomic_load(&test_yields) == y0 && atomic_load(&test_sleeps) == s0);
    atomic_fetch_add(&test_clock, 10000);
    dm_spin_wait(0, 0x2000);   // 100 us reached -> sched_yield
    assert(atomic_load(&test_yields) == y0 + 1 && atomic_load(&test_sleeps) == s0);
    assert(atomic_load(&test_thermal_calls) == tcalls0 + 1);   // cached within 1 s
    // Step 15 x 10 us more -> total 250 us == SPIN_THERMAL_BO_START_NS -> backoff_sleep
    for (int i = 0; i < 14; i++) {
        atomic_fetch_add(&test_clock, 10000);
        dm_spin_wait(0, 0x2000);
    }
    assert(atomic_load(&test_sleeps) == s0);
    atomic_fetch_add(&test_clock, 10000);
    dm_spin_wait(0, 0x2000);   // 250 us -> backoff_sleep
    assert(atomic_load(&test_sleeps) == s0 + 1);

    // Cool down to thermal == 0 and advance > 1 s: restores normal threshold
    atomic_store(&test_thermal, 0);
    atomic_fetch_add(&test_clock, 1500000000ull);
    y0 = atomic_load(&test_yields);
    s0 = atomic_load(&test_sleeps);
    dm_spin_wait(0, 0x3000);
    for (int i = 0; i < 15; i++) {   // 150 us (< 2000 us Mac default)
        atomic_fetch_add(&test_clock, 10000);
        dm_spin_wait(0, 0x3000);
    }
#if TARGET_OS_IPHONE
    assert(atomic_load(&test_yields) > y0);
#else
    assert(atomic_load(&test_yields) == y0 && atomic_load(&test_sleeps) == s0);
#endif
    puts("PASS: 1 Hz thermal tightening and cool-down recovery");

    // 4. Explicit DM_SPIN_POLL / DM_YIELD_BACKOFF overrides are respected under thermal >= 1.
    setenv("DM_SPIN_POLL", "500", 1);
    setenv("DM_YIELD_BACKOFF", "250:1000", 1);
    yield_spin_init();
    atomic_store(&test_thermal, 2);
    atomic_fetch_add(&test_clock, 1500000000ull);
    y0 = atomic_load(&test_yields);
    s0 = atomic_load(&test_sleeps);
    dm_spin_wait(0, 0x4000);
    for (int i = 0; i < 49; i++) {   // 490 us < custom 500 us
        atomic_fetch_add(&test_clock, 10000);
        dm_spin_wait(0, 0x4000);
    }
    assert(atomic_load(&test_yields) == y0 && atomic_load(&test_sleeps) == s0);
    atomic_fetch_add(&test_clock, 10000);
    dm_spin_wait(0, 0x4000);   // 500 us -> sched_yield (since custom bo_start=1000 us)
    assert(atomic_load(&test_yields) == y0 + 1 && atomic_load(&test_sleeps) == s0);
    for (int i = 0; i < 49; i++) {
        atomic_fetch_add(&test_clock, 10000);
        dm_spin_wait(0, 0x4000);
    }
    assert(atomic_load(&test_sleeps) == s0);
    atomic_fetch_add(&test_clock, 10000);
    dm_spin_wait(0, 0x4000);   // 1000 us -> backoff_sleep
    assert(atomic_load(&test_sleeps) == s0 + 1);
    puts("PASS: explicit DM_SPIN_POLL and DM_YIELD_BACKOFF overrides hold under thermal >= 1");

    return 0;
}
