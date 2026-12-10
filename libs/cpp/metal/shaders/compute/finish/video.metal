#include "metal/shaders/compute/finish/television.h"
#include "metal/shaders/compute/finish/video.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/shader_types.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constant float crest_share = 0.9F;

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
    const float band = (height - y) / parameters.switch_band;
    const auto jittered = [&](const auto& self, const float sum, const uint tap) -> float {
        const int row = line + int(tap) - int(taps.get_width() / 2U);
        return tap < taps.get_width() ? self(self, metal::fma(taps.read(uint2(tap, 0U)).x, normal_quantile(unit_draws(hashed(int4(0, row, 0, 0), branch(field, 2U))).x), sum), tap + 1U) : sum;
    };
    const float wrinkle = parameters.wrinkle * metal::max(0.0F, 1.0F - metal::abs(crest - metal::rint(crest / height) * height) / parameters.wrinkle_band);
    const float jitter = parameters.jitter != 0.0F ? parameters.jitter * jittered(jittered, 0.0F, 0U) : 0.0F;
    const float head = metal::max(0.0F, metal::min(band * (1.0F / crest_share), (1.0F - band) * (1.0F / (1.0F - crest_share))));
    const float shift = (line % 2 == 0 ? 0.0F : parameters.interlace) + jitter + wrinkle + parameters.switching * head;
    output.write(float4(-shift, -parameters.bounce * metal::fma(2.0F, unit_draws(hashed(int4(0), branch(field, 3U))).x, -1.0F), 0.0F, 1.0F), position);
}
