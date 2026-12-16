#include "graphics/imaging/finish/television.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Parameters, auto& Applied>
[[stitchable]] auto television(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return Applied(color, position, extent, parameters_of<Parameters>(step));
}

INSTANTIATE_STITCHABLE("raster", television, Raster_parameters, raster_applied);
INSTANTIATE_STITCHABLE("snow", television, Snow_parameters, snow_applied);
INSTANTIATE_STITCHABLE("video_noise", television, Video_noise_parameters, video_noise_applied);
INSTANTIATE_STITCHABLE("cross_color", television, Cross_color_parameters, cross_color_applied);

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void video_sync(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> taps [[texture(1)]],
    constant Video_sync& parameters [[buffer(0)]],
    constant metal_grid_origin& origin [[buffer(1)]],
    const uint2 within [[thread_position_in_grid]]) {
    const uint2 position = grid_position(within, origin);
    const uint field = seeded(parameters.seed);
    const float height = float(output.get_height());
    const int line = int(scanline(position.y, parameters.lines, output.get_height()));
    const float y = float(position.y) + 0.5F;
    const float crest = y - parameters.crest;
    const float band = parameters.switch_band > 0.0F ? (height - y) / parameters.switch_band : 0.0F;
    const uint tap_count = taps.get_width();
    const int half_taps = int(tap_count / 2U);
    const uint jitter_stream = branch(field, 2U);
    const auto jittered = [&](const auto& self, const float sum, const uint tap) -> float {
        const int row = line + int(tap) - half_taps;
        return tap < tap_count ? self(self, metal::fma(taps.read(uint2(tap, 0U)).x, normal_quantile(unit_draws(int4(0, row, 0, 0), jitter_stream).x), sum), tap + 1U) : sum;
    };
    const float distance = metal::abs(crest - metal::rint(crest / height) * height);
    const float wrinkle = parameters.wrinkle_band > 0.0F ? parameters.wrinkle * metal::saturate(1.0F - distance / parameters.wrinkle_band) : 0.0F;
    const float jitter = parameters.jitter != 0.0F ? parameters.jitter * jittered(jittered, 0.0F, 0U) : 0.0F;
    const float peak = parameters.head_peak;
    const float head = band < peak ? metal::saturate(band / peak) : peak < 1.0F ? metal::saturate((1.0F - band) / (1.0F - peak)) : 0.0F;
    const float shift = ((line & 1) == 0 ? 0.0F : parameters.interlace) + jitter + wrinkle + parameters.switching * head;
    const float bounce =
        parameters.bounce == 0.0F ? 0.0F : metal::simd_broadcast_first(metal::simd_is_first() ? -parameters.bounce * metal::fma(2.0F, unit_draws(int4(0), branch(field, 3U)).x, -1.0F) : 0.0F);
    output.write(float4(-shift, bounce, 0.0F, 1.0F), position);
}
