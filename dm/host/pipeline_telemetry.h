// Opt-in profiling only. No IO, parsing, pipeline, or presentation behavior changes.
#pragma once
#include <stdint.h>

// Weak imports let standalone host/graphics tests run without telemetry.m.
#ifndef DM_PIPELINE_IMPLEMENTATION
#define DM_PIPELINE_API __attribute__((weak_import))
#else
#define DM_PIPELINE_API
#endif

enum { DM_PIPELINE_IO = 0, DM_PIPELINE_PARSE, DM_PIPELINE_PSO, DM_PIPELINE_WORLD };
uint64_t dm_pipeline_begin_impl(int kind, const char *detail, uint64_t requested) DM_PIPELINE_API;
void dm_pipeline_end_impl(uint64_t identifier, int kind, int64_t value, const char *status) DM_PIPELINE_API;
#ifdef DM_PIPELINE_METAL_IMPLEMENTATION
void dm_pipeline_pso_snapshot(uint64_t values[4]);
#else
void dm_pipeline_pso_snapshot(uint64_t values[4]) DM_PIPELINE_API;
#endif // create ok/fail, archive-attempt hit/miss
int dm_pipeline_enabled(void) DM_PIPELINE_API;
int dm_pipeline_transition_action(int action) DM_PIPELINE_API; // 0 start (manual), 1 visible/ready (manual), 2 cancel
uint64_t dm_pipeline_present_token(void) DM_PIPELINE_API;
void dm_pipeline_presented(uint64_t token, uint64_t frame, double presented_time) DM_PIPELINE_API;

typedef struct {
    uint64_t identifier;
    int kind;
    int64_t value;
    const char *status;
} dm_pipeline_scope;

static inline dm_pipeline_scope dm_pipeline_scope_begin(int kind, const char *detail, uint64_t requested) {
    dm_pipeline_scope s = {0, kind, -1, "early-return-or-failure"};
#ifdef DM_PIPELINE_IMPLEMENTATION
    s.identifier = dm_pipeline_begin_impl(kind, detail, requested);
#else
    if (dm_pipeline_begin_impl) s.identifier = dm_pipeline_begin_impl(kind, detail, requested);
#endif
    return s;
}
static inline void dm_pipeline_scope_end(dm_pipeline_scope *s) {
    if (!s->identifier) return;
#ifdef DM_PIPELINE_IMPLEMENTATION
    dm_pipeline_end_impl(s->identifier, s->kind, s->value, s->status);
#else
    if (dm_pipeline_end_impl) dm_pipeline_end_impl(s->identifier, s->kind, s->value, s->status);
#endif
    s->identifier = 0;
}
#define DM_PIPELINE_SCOPE(var, kind, detail, requested) \
    dm_pipeline_scope var __attribute__((cleanup(dm_pipeline_scope_end))) = dm_pipeline_scope_begin(kind, detail, requested)
