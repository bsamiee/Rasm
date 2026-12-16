#include "graphics/imaging/finish/television.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto raster_applied(const float4 color, const uint2 position, const uint2 extent, const Raster_parameters parameters) -> float4 {
    const float middle = float(extent.y) / 2.0F;
    const float field = float(extent.y) * float(1U + parameters.interlaced);
    const float span = float(parameters.lines) / (field * parameters.beam.y);
    const float phase = middle * float(parameters.lines) / field + float(uint(parameters.count) & parameters.interlaced) / 2.0F;
    const float sinc = span != 0.0F ? metal::sinpi(span) / (math_tau * span) : 0.5F;
    const float lit = (1.0F - parameters.depth * (0.5F + metal::cospi(2.0F * ((float(position.y) + 0.5F - middle) * span + phase)) * sinc))
                      / (parameters.beam.x * parameters.beam.y * (1.0F - parameters.depth / 2.0F));
    const auto coverage = [&] {
        const float footprint = 1.0F / parameters.pitch;
        const float2 period = float2(parameters.mask.period);
        const float2 frequency = 1.0F / period;
        const float4 offset = float4(0.0F, 1.0F, 2.0F, 0.0F) / 3.0F;
        const float4 open = float4(float3(1.0F / 3.0F), 1.0F - parameters.mask.gap);
        const auto opened = [&](const float2 point) {
            const float2 cell = metal::floor(point * frequency);
            return cell.xxxy * open + metal::clamp((point - cell * period).xxxy - offset, float4(0.0F), open);
        };
        const auto triads = [&](const float2 shift) {
            const float2 at = metal::fast::fmod(float2(position) * footprint + shift, period);
            const float4 area = opened(at + footprint) - opened(at);
            return area.xyz * area.w;
        };
        return (triads(float2(0.0F)) + triads(period / 2.0F)) * (3.0F / (footprint * footprint * open.w));
    };
    const float3 mask = parameters.strength == 0.0F ? float3(1.0F) : metal::mix(float3(1.0F), coverage(), parameters.strength);
    return float4(color.rgb * (lit * mask), color.a);
}

inline auto snow_applied(const float4 color, const uint2 position, const uint2 extent, const Snow_parameters parameters) -> float4 {
    const float2 point = float2(position) + 0.5F;
    const float2 uv = point / float2(extent);
    const float along = point.x / parameters.length;
    const float draw = unit_draws(int4(int(along), int(scanline(position.y, parameters.lines, extent.y)), 0, 0), seeded(parameters.seed)).x;
    const float streak = metal::select(0.0F, parameters.amount * (1.0F - metal::fract(along)), draw < varied(parameters.density, uv));
    const float dimming = parameters.hum * (1.0F + metal::cospi(2.0F * (uv.y + parameters.hum_phase))) / 2.0F;
    const float3 lit = metal::mix(color.rgb, float3(color.a), streak);
    return float4(lit - dimming * metal::dot(float3(parameters.luma), lit), color.a);
}

inline auto cross_color_applied(const float4 color, const uint2 position, const uint2 extent, const Cross_color_parameters parameters) -> float4 {
    const uint line = scanline(position.y, parameters.lines, extent.y);
    const float turn = metal::fract(parameters.subcarrier / float(extent.x) * float(position.x)) + metal::fract(parameters.phase + parameters.advance * float(line));
    const float leak = parameters.amount * (color.x - parameters.lowpass.read(position).x);
    const float swing = 1.0F - 2.0F * float(parameters.alternates & (parameters.odd ^ line));
    return float4(color.x, color.yz + leak * float2(metal::cospi(2.0F * turn), swing * metal::sinpi(2.0F * turn)), color.w);
}

template <typename Parameters, auto& Applied>
[[stitchable]] auto television(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    return Applied(color, position, extent, parameters_of<Parameters>(step));
}

INSTANTIATE_STITCHABLE("raster", television, Raster_parameters, raster_applied);
INSTANTIATE_STITCHABLE("snow", television, Snow_parameters, snow_applied);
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
    constexpr float crest_share = 0.9F;
    const float head = metal::max(0.0F, metal::min(band * (1.0F / crest_share), (1.0F - band) * (1.0F / (1.0F - crest_share))));
    const float shift = ((line & 1) == 0 ? 0.0F : parameters.interlace) + jitter + wrinkle + parameters.switching * head;
    const float bounce =
        parameters.bounce == 0.0F ? 0.0F : metal::simd_broadcast_first(metal::simd_is_first() ? -parameters.bounce * metal::fma(2.0F, unit_draws(int4(0), branch(field, 3U)).x, -1.0F) : 0.0F);
    output.write(float4(-shift, bounce, 0.0F, 1.0F), position);
}
