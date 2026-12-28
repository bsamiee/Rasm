#include <metal_stdlib>

#include "aurora.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint air_rows = 24U;
constexpr constant metal::array<float2, air_rows> air_warmth{
    {float2(80.0F, 198.6F),
        float2(86.0F, 186.9F),
        float2(90.0F, 186.9F),
        float2(95.0F, 188.4F),
        float2(100.0F, 195.1F),
        float2(105.0F, 208.8F),
        float2(110.0F, 240.0F),
        float2(115.0F, 300.0F),
        float2(120.0F, 360.0F),
        float2(130.0F, 469.3F),
        float2(140.0F, 559.6F),
        float2(150.0F, 634.4F),
        float2(160.0F, 696.3F),
        float2(180.0F, 790.1F),
        float2(200.0F, 854.6F),
        float2(220.0F, 899.0F),
        float2(240.0F, 929.7F),
        float2(260.0F, 951.0F),
        float2(300.0F, 976.0F),
        float2(350.0F, 990.1F),
        float2(400.0F, 995.8F),
        float2(450.0F, 998.2F),
        float2(500.0F, 999.2F),
        float2(600.0F, 999.9F)}
};
constexpr constant metal::array<packed_float3, air_rows> air_particles{
    {packed_float3(3.0e14F, 5.0e10F, 8.1e13F),
        packed_float3(1.130e14F, 8.600e10F, 3.031e13F),
        packed_float3(5.547e13F, 2.443e11F, 1.479e13F),
        packed_float3(2.268e13F, 4.365e11F, 5.830e12F),
        packed_float3(9.210e12F, 4.298e11F, 2.151e12F),
        packed_float3(3.883e12F, 3.406e11F, 7.645e11F),
        packed_float3(1.641e12F, 2.303e11F, 2.621e11F),
        packed_float3(7.254e11F, 1.428e11F, 9.646e10F),
        packed_float3(3.726e11F, 9.275e10F, 4.395e10F),
        packed_float3(1.326e11F, 4.625e10F, 1.375e10F),
        packed_float3(6.009e10F, 2.729e10F, 5.702e9F),
        packed_float3(3.124e10F, 1.780e10F, 2.750e9F),
        packed_float3(1.774e10F, 1.238e10F, 1.460e9F),
        packed_float3(6.740e9F, 6.747e9F, 4.921e8F),
        packed_float3(2.925e9F, 4.050e9F, 1.918e8F),
        packed_float3(1.373e9F, 2.573e9F, 8.145e7F),
        packed_float3(6.778e8F, 1.695e9F, 3.653e7F),
        packed_float3(3.459e8F, 1.143e9F, 1.700e7F),
        packed_float3(9.593e7F, 5.433e8F, 3.942e6F),
        packed_float3(2.069e7F, 2.249e8F, 6.850e5F),
        packed_float3(4.669e6F, 9.584e7F, 1.252e5F),
        packed_float3(1.086e6F, 4.164e7F, 2.368e4F),
        packed_float3(2.592e5F, 1.836e7F, 4.607e3F),
        packed_float3(1.575e4F, 3.707e6F, 1.880e2F)}
};
constexpr constant metal::array<float4, 8> dissipation{
    {float4(1.24616F, 1.45903F, -2.42269e-1F, 5.95459e-2F),
        float4(2.23976F, -4.22918e-7F, 1.36458e-2F, 2.53332e-3F),
        float4(1.41754F, 1.44597e-1F, 1.70433e-2F, 6.39717e-4F),
        float4(2.48775e-1F, -1.50890e-1F, 6.30894e-9F, 1.23707e-3F),
        float4(-4.65119e-1F, -1.05081e-1F, -8.95701e-2F, 1.22450e-2F),
        float4(3.86019e-1F, 1.75430e-3F, -7.42960e-4F, 4.60881e-4F),
        float4(-6.45454e-1F, 8.49555e-4F, -4.28581e-2F, -2.99302e-3F),
        float4(9.48930e-1F, 1.97385e-1F, -2.50660e-3F, -2.06938e-3F)}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Upper_air {
    float3 particles;
    float warmth;

    static auto at(const float kilometers) -> Upper_air {
        const uint row = metal::clamp(fold(Steps<air_rows>(), 0U, [&](const uint index, const uint held) { return held + uint(warmth_of(index).x <= kilometers); }), 1U, air_rows - 1U);
        const float share = metal::saturate((kilometers - warmth_of(row - 1U).x) / (warmth_of(row).x - warmth_of(row - 1U).x));
        const float3 thinned = metal::mix(metal::log(float3(air_particles[row - 1U])), metal::log(float3(air_particles[row])), share);
        return {metal::exp(thinned), metal::mix(warmth_of(row - 1U).y, warmth_of(row).y, share)};
    }

    static auto warmth_of(const uint row) -> float2 { return air_warmth[row]; }

    auto pairs(const float energy, const float kilometers) const -> float {
        constexpr float3 weights(28.0134F, 15.9994F, 31.9988F);
        constexpr float gas = 8.314463e+7F;
        constexpr float avogadro = 6.02214e+23F;
        constexpr float pair_energy = 0.035F;
        const float number = metal::dot(particles, float3(1.0F));
        const float weight = metal::dot(particles, weights) / number;
        const float globe = 6356.8F / (6356.8F + kilometers);
        const float rise = gas * warmth / (weight * 980.665F * globe * globe);
        const float column = 2.0F / energy * metal::powr(number / avogadro * weight * rise / 6.0e-6F, 0.7F);
        const float logarithm = metal::log(energy);
        const float4 powers(1.0F, logarithm, logarithm * logarithm, logarithm * logarithm * logarithm);
        const auto shape = [&](const uint index) { return metal::exp(metal::dot(dissipation[index], powers)); };
        const auto lobe = [&](const uint index) { return shape(index) * metal::powr(column, shape(index + 1U)) * metal::exp(-shape(index + 2U) * metal::powr(column, shape(index + 3U))); };
        return (lobe(0U) + lobe(4U)) / (pair_energy * rise);
    }

    auto light(const float energy, const float kilometers) const -> float3 {
        constexpr float kilorayleighs = 0.62415F;
        const float nitrogen = particles.x;
        const float oxygen = particles.y;
        const float molecules = particles.z;
        const float3 struck = float3(0.92F, 0.56F, 1.0F) * particles;
        const float3 shares = struck / metal::dot(struck, float3(1.0F));
        const float rate = kilorayleighs * pairs(energy, kilometers);
        const float handed = 2.8e-11F * oxygen / (2.8e-11F * oxygen + 4.0e-12F * molecules + 0.38F);
        const float quick = 1.28F / (1.28F + 4.0e-12F * metal::exp(-865.0F / warmth) * molecules + 2.0e-14F * oxygen);
        const float slow = 0.0071F / (0.0093F + 2.0e-11F * metal::exp(107.8F / warmth) * nitrogen + 2.9e-11F * metal::exp(67.5F / warmth) * molecules + 5.0e-12F * oxygen);
        return rate * float3(0.1F * handed * quick, 0.9F * (shares.y + shares.z) * slow, 0.0145F * shares.x);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Texture>
auto table(const Texture held, const float2 uv) -> float3 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const float2 extent(texture_extent(held));
    return held.sample(linear, (uv * (extent - 1.0F) + 0.5F) / extent).xyz;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_aurora_heights(metal::texture2d<float, metal::access::write> output [[texture(0)]]) {
    constexpr uint most_rows = 512U;
    constexpr uint pieces = 4U;
    const uint2 position = grid_position();
    const float2 last = float2(texture_extent(output) - 1U);
    const float energy = Aurora::energies.x * metal::powr(Aurora::energies.y / Aurora::energies.x, float(position.x) / last.x);
    const auto altitude = [&](const float row) {
        constexpr float lowest = 1e-3F * float(effect_aurora_lowest);
        constexpr float highest = 1e-3F * float(effect_aurora_highest);
        return lowest + (highest - lowest) * (row / last.y) * (row / last.y);
    };
    const float3 below = fold(Steps<pieces * most_rows>(pieces * position.y), float3(0.0F), [&](const uint piece, const float3 held) {
        const float low = altitude(float(piece) / float(pieces));
        const float high = altitude(float(piece + 1U) / float(pieces));
        const float middle = 0.5F * (low + high);
        return held + 1e+5F * (high - low) * Upper_air::at(middle).light(energy, middle);
    });
    output.write(float4(below, 1.0F), position);
}

[[kernel]] void effect_aurora_footprint(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> current [[texture(1)]],
    metal::texture2d<float> energy [[texture(2)]],
    const device uchar* const block [[buffer(0)]]) {
    constexpr metal::sampler bounded(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    constexpr metal::sampler edge(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Aurora aurora{*reinterpret_cast<const device effect_aurora_drawing*>(block)};
    const Path_tree way{reinterpret_cast<const device field_tree*>(block + sizeof(effect_aurora_drawing))};
    const float2 offset = aurora.ring(shading::sample_position(position) / float2(texture_extent(output)));
    const float2 point = offset + transform(aurora.record.view.camera.view_to_world)[3].xz;
    const float texel = metal::length(offset) * math_tau / float(output.get_width());
    const float4 area(aurora.record.area);
    const float2 uv = 0.5F + 0.5F * safe_div(point - area.xy, area.zw);
    const bool painted = !metal::is_null_texture(current);
    const auto even = [&] {
        const float2 cell = 2.0F * area.zw / float2(metal::max(texture_extent(current), 1U));
        return float4(1.0F, 1.0F, 0.0F, 1e-3F * metal::max3(cell.x, cell.y, texel));
    };
    const float4 hung = aurora.record.hung > 0U ? aurora.hung(point, texel, way) : even();
    const float share = painted ? metal::max(current.sample(bounded, uv).r, 0.0F) : 1.0F;
    const float deeper = metal::is_null_texture(energy) ? 1.0F : metal::max(energy.sample(edge, uv).r, 0.0F);
    output.write(hung * float4(share, deeper, 1.0F, 1.0F), position);
}

[[kernel]] void effect_aurora_light(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> footprint [[texture(1)]],
    metal::texture2d<float> heights [[texture(2)]],
    metal::texture2d<float, metal::access::read> depth [[texture(3)]],
    constant effect_aurora_drawing& drawing [[buffer(0)]]) {
    constexpr metal::sampler around(metal::coord::normalized, metal::s_address::repeat, metal::t_address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const Aurora aurora{drawing};
    const Ray ray = world_ray(drawing.view.camera, shading::sample_position(position) - float2(drawing.view.jitter));
    const bool open = present(ray.direction) && !metal::isfinite(shading::surface_distance(drawing.view, ray, depth, position));
    const auto seen = [&] { return aurora.light(ray, [&](const float2 uv) { return footprint.sample(around, uv); }, [&](const float2 uv) { return table(heights, uv); }); };
    output.write(open ? seen() : float4(0.0F), position);
}

[[kernel]] void effect_aurora(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float> light [[texture(2)]],
    constant effect_aurora_drawing& drawing [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float4 base = metal::is_null_texture(scene) ? float4(0.0F) : display_decoded_premultiplied(scene.read(position), drawing.source);
    const float3 shone = metal::max(shading::air_seen(light.sample(smooth, shading::sample_position(position) / float2(texture_extent(output)))), 0.0F);
    const float4 lit(base.rgb + shone, metal::max(base.a, metal::saturate(metal::max3(shone.r, shone.g, shone.b))));
    output.write(display_encoded_premultiplied(lit, drawing.destination), position);
}
