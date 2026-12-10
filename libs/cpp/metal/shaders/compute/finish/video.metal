#include "metal/shaders/compute/finish/television.h"
#include "metal/shaders/compute/finish/video.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float crest_share = 0.9F;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto head_switch(const float band) -> float {
    return band >= 0.0F && band < crest_share ? band / crest_share : band >= crest_share && band < 1.0F ? (1.0F - band) / (1.0F - crest_share) : 0.0F;
}

inline auto line_jitter(const metal::texture2d<float, metal::access::read> taps, const int line, const uint field) -> float {
    const uint count = taps.get_width();
    const int reach = int(count / 2U);
    float draw = 0.0F;
    for (uint tap = 0U; tap < count; ++tap) {
        draw += taps.read(uint2(tap, 0)).x * normal_quantile(uniforms(int4(0, line + int(tap) - reach, 0, 0), field).x);
    }
    return draw;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void video_sync(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> taps [[texture(1)]],
                           constant Video_sync& parameters [[buffer(0)]],
                           constant rasm_metal_grid_origin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint field = seeded(parameters.seed);
    const float height = float(output.get_height());
    const int line = int(scanline(position.y, parameters.lines, output.get_height()));
    const float y = float(position.y) + 0.5F;
    const float crest = y - parameters.crest;
    const float wrinkle = parameters.wrinkle * metal::max(0.0F, 1.0F - metal::abs(crest - metal::floor(crest / height + 0.5F) * height) / parameters.wrinkle_band);
    const float jitter = parameters.jitter != 0.0F ? parameters.jitter * line_jitter(taps, line, branch(field, 2U)) : 0.0F;
    const float shift = (line % 2 == 0 ? 0.0F : parameters.interlace) + jitter + wrinkle + parameters.switching * head_switch((height - y) / parameters.switch_band);
    output.write(float4(-shift, -parameters.bounce * (2.0F * uniforms(int4(0), branch(field, 3U)).x - 1.0F), 0.0F, 1.0F), position);
}
