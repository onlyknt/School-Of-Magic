// Included by telemetry.m so existing Mac/iOS build graphs need no new source target.
// Interval names must be literals for os_signpost. IDs survive asynchronous completion.
static os_log_t g_pipeline_log;
static int g_pipeline_enabled;
static os_unfair_lock g_pipeline_world_lock = OS_UNFAIR_LOCK_INIT;
static uint64_t g_pipeline_world_id;
static int g_pipeline_world_ready;

int dm_pipeline_enabled(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *e = getenv("DM_PIPELINE_INTERVALS");
        g_pipeline_enabled = e ? atoi(e) != 0 : [[NSBundle.mainBundle objectForInfoDictionaryKey:@"DMPipelineIntervals"] boolValue];
        if (g_pipeline_enabled) g_pipeline_log = os_log_create("com.schoolofmagic.fastio", OS_LOG_CATEGORY_POINTS_OF_INTEREST);
    });
    return g_pipeline_enabled;
}

uint64_t dm_pipeline_begin_impl(int kind, const char *detail, uint64_t requested) {
    if (!dm_pipeline_enabled() || !os_signpost_enabled(g_pipeline_log)) return 0;
    os_signpost_id_t identifier = os_signpost_id_generate(g_pipeline_log);
    if (identifier == OS_SIGNPOST_ID_NULL || identifier == OS_SIGNPOST_ID_INVALID) return 0;
    const char *d = detail ? detail : "unspecified";
#define PIPELINE_BEGIN(label) os_signpost_interval_begin(g_pipeline_log, identifier, label, "scope=%{public}s requested=%llu", d, (unsigned long long)requested)
    switch (kind) {
        case DM_PIPELINE_IO: PIPELINE_BEGIN("IOBatch"); break;
        case DM_PIPELINE_PARSE: PIPELINE_BEGIN("CPUParsing"); break;
        case DM_PIPELINE_PSO: PIPELINE_BEGIN("PSOCompile"); break;
        case DM_PIPELINE_WORLD: PIPELINE_BEGIN("WorldTransitionTotal"); break;
        default: return 0;
    }
#undef PIPELINE_BEGIN
    return identifier;
}

void dm_pipeline_end_impl(uint64_t identifier, int kind, int64_t value, const char *status) {
    if (!identifier || !dm_pipeline_enabled()) return;
    const char *s = status ? status : "unspecified";
#define PIPELINE_END(label) os_signpost_interval_end(g_pipeline_log, identifier, label, "status=%{public}s value=%lld", s, (long long)value)
    switch (kind) {
        case DM_PIPELINE_IO: PIPELINE_END("IOBatch"); break;
        case DM_PIPELINE_PARSE: PIPELINE_END("CPUParsing"); break;
        case DM_PIPELINE_PSO: PIPELINE_END("PSOCompile"); break;
        case DM_PIPELINE_WORLD: PIPELINE_END("WorldTransitionTotal"); break;
    }
#undef PIPELINE_END
}

int dm_pipeline_transition_action(int action) {
    if (!dm_pipeline_enabled()) return 0;
    os_unfair_lock_lock(&g_pipeline_world_lock);
    int ok = 0;
    if (action == 0 && !g_pipeline_world_id) {
        g_pipeline_world_id = dm_pipeline_begin_impl(DM_PIPELINE_WORLD, "manual-start-to-manual-visible-plus-present-callback", 0);
        g_pipeline_world_ready = 0;
        ok = g_pipeline_world_id != 0;
    } else if (action == 1 && g_pipeline_world_id && !g_pipeline_world_ready) {
        g_pipeline_world_ready = 1;
        ok = 1;
    } else if (action == 2 && g_pipeline_world_id) {
        dm_pipeline_end_impl(g_pipeline_world_id, DM_PIPELINE_WORLD, -1, "manual-cancelled");
        g_pipeline_world_id = 0;
        g_pipeline_world_ready = 0;
        ok = 1;
    }
    os_unfair_lock_unlock(&g_pipeline_world_lock);
    return ok;
}

uint64_t dm_pipeline_present_token(void) {
    if (!dm_pipeline_enabled()) return 0;
    os_unfair_lock_lock(&g_pipeline_world_lock);
    uint64_t token = g_pipeline_world_ready ? g_pipeline_world_id : 0;
    os_unfair_lock_unlock(&g_pipeline_world_lock);
    return token;
}

void dm_pipeline_presented(uint64_t token, uint64_t frame, double presented_time) {
    if (!token || !(presented_time > 0)) return; // skipped/dropped drawable is not completion
    os_unfair_lock_lock(&g_pipeline_world_lock);
    if (token == g_pipeline_world_id && g_pipeline_world_ready) {
        // This is a manual observation, NOT a verified guest-world transition boundary.
        os_signpost_interval_end(g_pipeline_log, token, "WorldTransitionTotal",
            "status=manual-observed-visible frame=%llu presented_time_s=%.9f boundary=present-callback",
            (unsigned long long)frame, presented_time);
        g_pipeline_world_id = 0;
        g_pipeline_world_ready = 0;
    }
    os_unfair_lock_unlock(&g_pipeline_world_lock);
}
