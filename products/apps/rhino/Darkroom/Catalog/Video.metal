#include <Hash.h>
#include <ShaderTypes.h>

#include "Video.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float crest_share = 0.9f;

}

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto head_switch(const float band) -> float {
    return band >= 0.0f && band < crest_share ? band / crest_share : band >= crest_share && band < 1.0f ? (1.0f - band) / (1.0f - crest_share) : 0.0f;
}

inline auto line_jitter(const metal::texture2d<float, metal::access::read> taps, const int line, const uint field) -> float {
    const int reach = int(taps.get_width()) / 2;
    float draw = 0.0f;
    for (uint tap = 0; tap < taps.get_width(); ++tap) {
        draw += taps.read(uint2(tap, 0)).x * normal_quantile(uniforms(int4(0, line + int(tap) - reach, 0, 0), field).x);
    }
    return draw;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void video_sync(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                           metal::texture2d<float, metal::access::read> taps [[texture(1)]],
                           constant VideoSync& parameters [[buffer(0)]],
                           constant GridOrigin& origin [[buffer(1)]],
                           const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint field = seeded(parameters.Seed);
    const float height = float(output.get_height());
    const int line = int(ulong(position.y) * ulong(parameters.Lines) / ulong(output.get_height()));
    const float y = float(position.y) + 0.5f;
    const float crest = y - parameters.Crest;
    const float wrinkle = parameters.Wrinkle * metal::max(0.0f, 1.0f - metal::abs(crest - metal::floor(crest / height + 0.5f) * height) / parameters.WrinkleBand);
    const float shift = (line % 2 == 0 ? 0.0f : parameters.Interlace) + parameters.Jitter * line_jitter(taps, line, branch(field, 2u)) + wrinkle
                        + parameters.Switching * head_switch((height - y) / parameters.SwitchBand);
    output.write(float4(-shift, -parameters.Bounce * (2.0f * uniforms(int4(0), branch(field, 3u)).x - 1.0f), 0.0f, 1.0f), position);
}
