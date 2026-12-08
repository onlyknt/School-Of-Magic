// Milestone M7 P-core conservation & nq_cost tests:
// 1. mtl_pcore_conserve() moves g_feedback_q & res_commit_q() to QOS_CLASS_UTILITY when DM_QOS_MAP=1,
//    while keeping g_present_feedback_q at QOS_CLASS_USER_INTERACTIVE.
// 2. nq_cost_begin() / nq_cost_end() caches thread_info Mach traps once per frame per thread,
//    batches TLS updates into 128 B isolated g_cum_sub_* counters, and flushes cleanly.
#include <mach/mach.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

static _Atomic unsigned test_thread_info_calls;
static kern_return_t test_thread_info(thread_inspect_t target_act, thread_flavor_t flavor,
                                      thread_info_t thread_info_out, mach_msg_type_number_t *thread_info_outCnt) {
    atomic_fetch_add(&test_thread_info_calls, 1);
    return thread_info(target_act, flavor, thread_info_out, thread_info_outCnt);
}

#define nvn_game_fps nvn_game_fps_mtl_default
#include "../nvn/nvn_mtl.m"
#undef nvn_game_fps
#define g_ft g_ft_hle
#define thread_info test_thread_info
#include "../nvn/hle_nvn.c"
#undef thread_info
#undef g_ft

void *front_metal_layer(void) { return NULL; }
module_t *module_of(const void *p) { (void)p; return NULL; }
module_t *g_mod; int g_nmod;
void svc_thread_dump(void) {}
uint64_t now_ns(void) { return bp_now(); }

static int checks, failed;
#define CHECK(c, label) do { checks++; if (!(c)) { failed++; fprintf(stderr, "FAIL (line %d): %s\n", __LINE__, label); } } while (0)

int main(void) { @autoreleasepool {
    alarm(30);
    setenv("DM_QOS_MAP", "1", 1);
    setenv("DM_PRESENT_QUEUE", "1", 1);
    mtl_init();

    CHECK(mtl_pcore_conserve() == 1, "mtl_pcore_conserve() enabled under DM_QOS_MAP=1");
    if (g_feedback_q) {
        CHECK(dispatch_queue_get_qos_class(g_feedback_q, NULL) == QOS_CLASS_UTILITY,
              "dm.nvn.mtl4-feedback uses QOS_CLASS_UTILITY when conserving P-cores");
    }
    CHECK(dispatch_queue_get_qos_class(res_commit_q(), NULL) == QOS_CLASS_UTILITY,
          "dm.nvn.res-commit uses QOS_CLASS_UTILITY when conserving P-cores");
    if (g_present_feedback_q) {
        CHECK(dispatch_queue_get_qos_class(g_present_feedback_q, NULL) == QOS_CLASS_USER_INTERACTIVE,
              "dm.nvn.mtl4-present-feedback stays QOS_CLASS_USER_INTERACTIVE");
    }

    // 128 B coherency isolation of g_nvn_ns vs g_cum_sub_*
    uintptr_t a_nvn = (uintptr_t)&g_nvn_ns, a_cum = (uintptr_t)&g_cum_sub_wall_ns;
    CHECK((a_nvn & 127) == 0, "g_nvn_ns is 128 B aligned");
    CHECK((a_cum & 127) == 0, "g_cum_sub_wall_ns is 128 B aligned");
    CHECK((a_nvn > a_cum ? a_nvn - a_cum : a_cum - a_nvn) >= 128, "per-frame and cumulative cost lines are >= 128 B apart");

    // nq_cost batching + once-per-frame thr_sys_ns sampling
    atomic_store(&g_nvn_ns, 0);
    atomic_store(&g_cum_sub_wall_ns, 0);
    atomic_store(&g_cum_sub_cpu_ns, 0);
    atomic_store(&g_cum_sub_instr, 0);
    atomic_store(&g_cum_sub_cyc, 0);
    atomic_store(&g_cum_sub_sys_ns, 0);
    atomic_store(&test_thread_info_calls, 0);
    g_nq_cost_tls = (nq_cost_tls_t){0};

    // 15 calls in frame 1 (no flush_now): TLS batches, g_nvn_ns updates immediately, thread_info called once
    for (int i = 0; i < 15; i++) {
        nq_cost c = nq_cost_begin();
        for (volatile int k = 0; k < 200; k++) {}
        nq_cost_end(c, 1, 0);
    }
    CHECK(atomic_load(&test_thread_info_calls) == 1, "15 frame-1 submits call thread_info only once");
    CHECK(atomic_load(&g_nvn_ns) > 0, "g_nvn_ns updates immediately on submit");
    CHECK(atomic_load(&g_cum_sub_wall_ns) == 0, "15 submits remain batched in TLS before batch size 16");

    // 16th call triggers TLS flush
    {
        nq_cost c = nq_cost_begin();
        for (volatile int k = 0; k < 200; k++) {}
        nq_cost_end(c, 1, 0);
    }
    CHECK(atomic_load(&test_thread_info_calls) == 1, "16th frame-1 submit still uses 1 thread_info call");
    uint64_t w16 = atomic_load(&g_cum_sub_wall_ns);
    CHECK(w16 > 0, "16th submit flushes TLS batch into g_cum_sub_wall_ns");

    // 3 more in frame 1 + 1 in frame 2 with flush_now=1: flushes remainder and takes 2nd thread_info sample
    for (int i = 0; i < 3; i++) {
        nq_cost c = nq_cost_begin();
        for (volatile int k = 0; k < 200; k++) {}
        nq_cost_end(c, 1, 0);
    }
    CHECK(atomic_load(&g_cum_sub_wall_ns) == w16, "next 3 frame-1 submits stay batched until frame change");
    {
        nq_cost c = nq_cost_begin();
        for (volatile int k = 0; k < 200; k++) {}
        nq_cost_end(c, 2, 1);
    }
    CHECK(atomic_load(&test_thread_info_calls) == 2, "frame 2 triggers exactly 1 additional thread_info call (2 total for 20 ops)");
    CHECK(atomic_load(&g_cum_sub_wall_ns) > w16, "frame 2 flush_now commits both frame-1 remainder and frame-2 op");
    CHECK(dm_nvn_sub_cpu_ns() == atomic_load(&g_cum_sub_cpu_ns), "dm_nvn_sub_cpu_ns matches flushed CPU ns");

    printf("t_m7_pcore_cost: %d checks, %d failed\n", checks, failed);
    return failed != 0;
}}
