#include "graphics/effects/viewport.h"
#include "graphics/shading/fields/coverage.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void viewport_daylight_ramp(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> accumulated [[texture(1)]],
    const metal::texture2d<float, metal::access::read> positions [[texture(2)]],
    const metal::texture2d<float, metal::access::read> ramp [[texture(3)]],
    const constant shader_daylight_ramp& settings [[buffer(0)]],
    const uint2 p [[thread_position_in_grid]]) {
    const float2 statistic = accumulated.read(p).rg;
    const float value = settings.relative != 0U ? safe_div(statistic.x, statistic.y) : statistic.x;
    const float level = metal::saturate(safe_div(value - settings.range[0], settings.range[1] - settings.range[0], float(value >= settings.range[0])));
    output.write(shading::with_coverage(ramp_sample(ramp, 0U, ramp.get_width(), 0.0F, level), positions.read(p).w), p);
}
