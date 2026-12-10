// Phone-only perceptual translation, not a Switch waveform decoder. No device or title-specific EQ.
// Four independent bands survive until Core Haptics mixes them onto the phone's one actuator.
#pragma once
#include "hle_haptics.h"
#include <math.h>
#include <string.h>

#define DM_PHONE_LEAD_NS 8000000ull       // bounded scheduling lead; device latency still needs measurement
#define DM_PHONE_TRANSIENT_GAP_NS 20000000ull
#define DM_PHONE_STALE_NS 50000000ull     // do not replay old impacts after a queue/startup stall

typedef struct {
    float amplitude[4];
    uint64_t last_ns, transient_ns;
} dm_phone_mapper;
typedef struct {
    dm_haptic_level band[4];              // L low, L high, R low, R high
    dm_haptic_level transient;
} dm_phone_detail;

static inline float dm_phone_unit(float x) { return isfinite(x) ? fmaxf(0, fminf(1, x)) : 0; }
static inline float dm_phone_sharpness(float hz, float fallback) {
    hz = isfinite(hz) && hz > 0 ? fmaxf(40, fminf(1250, hz)) : fallback;
    // Log pitch is only a perceptual dull-to-crisp proxy. Sharpness is NOT a frequency in Hz.
    return dm_phone_unit(logf(hz / 40) / logf(1250.0f / 40));
}
static inline dm_phone_detail dm_phone_map(dm_phone_mapper *m, const dm_vibration v[2], float gain, uint64_t ns) {
    dm_phone_detail out = {0};
    if (!isfinite(gain) || gain < 0) gain = 0;
    float sum = 0, rise_power = 0, rise_sharpness = 0;
    int close = !m->last_ns || (ns >= m->last_ns && ns - m->last_ns <= DM_PHONE_TRANSIENT_GAP_NS);
    for (int i = 0; i < 4; i++) {
        const dm_vibration *side = &v[i / 2];
        float a = dm_phone_unit(dm_phone_unit(i & 1 ? side->amplitude_high : side->amplitude_low) * gain);
        float sharp = dm_phone_sharpness(i & 1 ? side->frequency_high : side->frequency_low, i & 1 ? 320 : 160);
        out.band[i] = (dm_haptic_level){a, sharp}; sum += a;
        float rise = fmaxf(0, a - m->amplitude[i]);
        // An onset from silence, or a large fast rise, not every parameter update. Frequency changes alone never click.
        if (rise >= 0.08f && (m->amplitude[i] <= 0.02f || (close && rise >= 0.5f * a))) {
            rise_power += rise * rise; rise_sharpness += rise * rise * sharp;
        }
        m->amplitude[i] = a;
    }
    // Conservative initial phone calibration: bound the sum of continuous controls to 0.85,
    // leaving at most 0.15 for a transient. This is not a measured actuator transfer function.
    float scale = sum > 0.85f ? 0.85f / sum : 1;
    for (int i = 0; i < 4; i++) out.band[i].intensity *= scale;
    if (rise_power > 0 && (!m->transient_ns || (ns >= m->transient_ns && ns - m->transient_ns >= DM_PHONE_TRANSIENT_GAP_NS))) {
        out.transient = (dm_haptic_level){0.15f * fminf(1, sqrtf(rise_power)), rise_sharpness / rise_power};
        m->transient_ns = ns;
    }
    m->last_ns = ns;
    return out;
}
static inline double dm_phone_schedule_time(uint64_t stamp, uint64_t now, double engine_time, double last) {
    // Both clocks advance monotonically, but their origins differ. Never schedule farther than the lead,
    // in the past, or before a control already submitted to this engine.
    double lead = stamp <= now ? fmax(0, (double)DM_PHONE_LEAD_NS - (double)(now - stamp)) / 1e9 : 0;
    return fmax(last, engine_time + lead);
}
