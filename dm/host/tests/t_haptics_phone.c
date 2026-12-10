// Pure phone-detail mapping tests; no Apple framework or actuator needed.
#include "haptics_phone_detail.h"
#include <assert.h>
#include <stdio.h>

static float sum(dm_phone_detail d) {
    float s = d.transient.intensity;
    for (int i = 0; i < 4; i++) {
        assert(isfinite(d.band[i].intensity) && isfinite(d.band[i].sharpness));
        assert(d.band[i].intensity >= 0 && d.band[i].intensity <= 1);
        assert(d.band[i].sharpness >= 0 && d.band[i].sharpness <= 1);
        s += d.band[i].intensity;
    }
    assert(s <= 1.00001f); return s;
}
int main(void) {
    dm_phone_mapper m = {0}; uint64_t t = 1000000000ull;
    dm_vibration v[2] = {{0.02f, 80, 0.03f, 640}, {0.04f, 160, 0.05f, 1000}};
    dm_phone_detail d = dm_phone_map(&m, v, 1, t);
    assert(d.band[0].intensity == 0.02f && d.band[1].intensity == 0.03f && d.band[2].intensity == 0.04f && d.band[3].intensity == 0.05f);
    assert(d.band[0].sharpness < d.band[2].sharpness && d.band[1].sharpness < d.band[3].sharpness);
    assert(d.transient.intensity == 0); sum(d);
    // Changing one band's frequency leaves all the others' envelopes and sharpness alone and does not click.
    dm_phone_detail old = d; v[0].frequency_high = 900;
    d = dm_phone_map(&m, v, 1, t += 5000000ull);
    assert(d.band[1].sharpness > old.band[1].sharpness && d.transient.intensity == 0);
    for (int i = 0; i < 4; i++) if (i != 1) assert(!memcmp(&d.band[i], &old.band[i], sizeof d.band[i]));
    // A 5 ms impact has a rising edge and an exact continuous zero on its falling edge.
    v[1].amplitude_high = 0.5f;
    d = dm_phone_map(&m, v, 1, t += 5000000ull); assert(d.transient.intensity > 0); sum(d);
    v[1].amplitude_high = 0;
    d = dm_phone_map(&m, v, 1, t += 5000000ull); assert(d.band[3].intensity == 0 && d.transient.intensity == 0);
    v[1].amplitude_high = 0.5f;
    d = dm_phone_map(&m, v, 1, t += 5000000ull); assert(d.transient.intensity == 0);   // refractory, not a click per update
    // A held state never times out and small changes do not turn sustained texture into taps.
    d = dm_phone_map(&m, v, 1, t += 1000000000ull); assert(d.band[3].intensity > 0 && d.transient.intensity == 0);
    v[1].amplitude_high += 0.01f;
    d = dm_phone_map(&m, v, 1, t += 5000000ull); assert(d.transient.intensity == 0);
    // An onset on another band survives even when a large background would saturate a single mixed level.
    v[0].amplitude_low = 1;
    d = dm_phone_map(&m, v, 16, t += 20000000ull); assert(d.transient.intensity > 0); sum(d);
    memset(&m, 0, sizeof m);
    v[0] = (dm_vibration){NAN, INFINITY, -1, -INFINITY}; v[1] = (dm_vibration){2, 0, INFINITY, NAN};
    d = dm_phone_map(&m, v, 1, t += 20000000ull);
    assert(d.band[0].intensity == 0 && d.band[1].intensity == 0 && d.band[2].intensity == 0.85f && d.band[3].intensity == 0); sum(d);
    d = dm_phone_map(&m, v, NAN, t += 20000000ull); assert(sum(d) == 0);
    d = dm_phone_map(&m, v, -1, t += 20000000ull); assert(sum(d) == 0);
    // Engine clock has a different origin. An 8 ms lead preserves a 5 ms pulse; late work is clamped, not scheduled backwards.
    double on = dm_phone_schedule_time(t, t, 3, 0);
    double off = dm_phone_schedule_time(t + 5000000ull, t + 5000000ull, 3.005, on);
    assert(fabs(on - 3.008) < 1e-9 && fabs(off - on - 0.005) < 1e-9);
    assert(dm_phone_schedule_time(t, t + 50000000ull, 3.05, on) == 3.05);
    assert(dm_phone_schedule_time(t, t, 3, 3.02) == 3.02);
    puts("phone haptics: independent bands, headroom, onsets, pulse edges, held state, sanitization and scheduling passed");
}
