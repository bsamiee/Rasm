#include <metal_stdlib>

#include "../shading/grid.h"
#include "../shading/lights.h"
#include "../shading/microfacet.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

using namespace shading;

template <typename Radiance>
auto weighed(const uint2 texel, const float2 size, const Radiance radiance) -> float4 {
    constexpr uint side = 8U;
    constexpr float reach = 2.0F;
    constexpr float inside = float(side * side) / (4.0F * reach * reach);
    return fold(0U, side * side, 1U, float4(0.0F), [&](const uint tap, const float4 sum) {
        const float2 offset = reach * ((float2(tap % side, tap / side) + 0.5F) * (2.0F / float(side)) - 1.0F);
        const float2 beside = 1.0F - metal::abs(offset) / reach;
        const float3 light = metal::max(radiance(octahedral_direction(octahedral_wrapped((sample_position(texel) + offset) / size))), 0.0F);
        return sum + float4(float(metal::all(metal::abs(offset) < 0.5F)) * light, beside.x * beside.y * rec709_luma(light) / (reach * reach));
    }) / inside;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void environment_map(metal::texture2d<float, metal::access::write> map [[texture(0)]],
    const metal::texture2d<float, metal::access::sample> panorama [[texture(1)]],
    constant metal_studio& studio [[buffer(0)]]) {
    constexpr metal::sampler around(metal::filter::linear, metal::s_address::repeat, metal::t_address::clamp_to_edge);
    const auto seen = [&, studio = studio](const float3 direction) {
        const float2 at(0.5F - metal::precise::atan2(direction.y, direction.x) / math_tau, 0.5F - metal::asin(metal::clamp(direction.z, -1.0F, 1.0F)) * M_1_PI_F);
        return metal::is_null_texture(panorama) ? studio_radiance(studio, direction) : panorama.sample(around, at, metal::level(0.0F)).rgb;
    };
    map.write(weighed(grid_position(), float2(texture_extent(map)), seen), grid_position());
}

[[kernel]] void environment_filter(metal::texture2d<float, metal::access::write> filtered [[texture(0)]],
    constant metal_environment& source [[buffer(0)]],
    constant uint2& level [[buffer(1)]]) {
    constexpr uint taps = 256U;
    constexpr float3 view(0.0F, 0.0F, 1.0F);
    const Environment environment{source};
    const metal::float3x3 frame = basis(octahedral_direction(sample_position(grid_position()) / float2(texture_extent(filtered))));
    const bool diffuse = level.x + 1U == level.y;
    const Microfacets facets = Microfacets::rough(float(level.x) / float(level.y - 2U));
    const float4 sum = fold(0U, taps, 1U, float4(0.0F), [&](const uint tap, const float4 held) {
        const float2 random((float(tap) + 0.5F) / float(taps), float(metal::reverse_bits(tap)) * 0x1p-32F);
        const float3 half_vector = facets.visible_normal(view, random.yx);
        const float3 local = diffuse ? cap_direction(bearing(math_tau * random.y), 1.0F - metal::sqrt(1.0F - random.x)) : metal::reflect(-view, half_vector);
        const float density = diffuse ? local.z * M_1_PI_F : 0.25F * facets.distribution(half_vector) * facets.masking(view);
        const float weight = diffuse ? 1.0F : metal::max(local.z, 0.0F);
        return weight > 0.0F ? held + weight * float4(environment.radiance(environment.outward(frame * local), 1.0F / (float(taps) * density)), 1.0F) : held;
    });
    filtered.write(float4(sum.rgb / sum.w, 1.0F), grid_position());
}
