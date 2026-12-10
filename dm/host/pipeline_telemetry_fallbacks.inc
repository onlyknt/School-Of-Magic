// Weak no-op providers for standalone FS/graphics tests that do not link telemetry.m.
// The application's strong telemetry.m implementation overrides these at link time.
__attribute__((weak)) uint64_t dm_pipeline_begin_impl(int kind, const char *detail, uint64_t requested) { (void)kind; (void)detail; (void)requested; return 0; }
__attribute__((weak)) void dm_pipeline_end_impl(uint64_t identifier, int kind, int64_t value, const char *status) { (void)identifier; (void)kind; (void)value; (void)status; }
__attribute__((weak)) int dm_pipeline_enabled(void) { return 0; }
__attribute__((weak)) int dm_pipeline_transition_action(int action) { (void)action; return 0; }
__attribute__((weak)) uint64_t dm_pipeline_present_token(void) { return 0; }
__attribute__((weak)) void dm_pipeline_presented(uint64_t token, uint64_t frame, double time) { (void)token; (void)frame; (void)time; }
