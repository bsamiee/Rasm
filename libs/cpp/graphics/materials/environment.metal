#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/sources.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/lobes.h"
#include "graphics/shading/textures.h"

namespace {

using shading::basis;
using shading::cap_direction;
using shading::Environment;
using shading::Microfacets;
using shading::octahedral_direction;
using shading::octahedral_wrapped;
using shading::sample_position;
using shading::studio_radiance;

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint map_taps = 4U;
constexpr constant float map_reach = 2.0F;

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Radiance>
auto integrate_environment_texel(const uint2 texel, const float2 size, const Radiance radiance) -> float4 {
    constexpr float center_weight = map_taps * map_taps / (map_reach * map_reach);
    return fold(Steps<4U * map_taps * map_taps>(), float4(0.0F), [&](const uint tap, const float4 sum) {
        const float2 offset = map_reach * ((float2(tap % (2U * map_taps), tap / (2U * map_taps)) + 0.5F) / float(map_taps) - 1.0F);
        const float2 beside = 1.0F - metal::abs(offset) / map_reach;
        const float3 light = metal::max(radiance(octahedral_direction(octahedral_wrapped((sample_position(texel) + offset) / size))), 0.0F);
        return sum + float4(float(metal::all(metal::abs(offset) < 0.5F)) * light, beside.x * beside.y * luminance(light) / (map_reach * map_reach));
    }) / center_weight;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void material_environment_map(
    metal::texture2d<float, metal::access::write> map [[texture(0)]], const metal::texture2d<float, metal::access::sample> panorama [[texture(1)]], constant metal_studio& studio [[buffer(0)]]) {
    constexpr metal::sampler around(metal::filter::linear, metal::s_address::repeat, metal::t_address::clamp_to_edge);
    const float tap = metal::sqrt(4.0F * M_PI_F) * map_reach / float(map_taps * map.get_width());
    const auto seen = [&, studio = studio](const float3 direction) {
        const float2 at(0.5F - metal::precise::atan2(direction.y, direction.x) / math_tau, 0.5F - metal::asin(metal::clamp(direction.z, -1.0F, 1.0F)) * M_1_PI_F);
        const auto sample_panorama = [&] {
            const float level = metal::max(metal::log2(tap * float(panorama.get_height()) * M_1_PI_F), 0.0F);
            return panorama.sample(around, at, metal::level(level)).rgb;
        };
        return metal::is_null_texture(panorama) ? studio_radiance(studio, direction) : sample_panorama();
    };
    const uint2 texel = grid_position();
    map.write(integrate_environment_texel(texel, float2(texture_extent(map)), seen), texel);
}

[[kernel]] void material_environment_filter(
    metal::texture2d<float, metal::access::write> filtered [[texture(0)]], constant metal_environment& source [[buffer(0)]], constant uint2& level [[buffer(1)]]) {
    constexpr uint taps = 256U;
    constexpr float3 view(0.0F, 0.0F, 1.0F);
    const Environment environment{source};
    const metal::float3x3 frame = basis(octahedral_direction(float2(grid_position()) / float2(texture_extent(filtered) - 1U)));
    const bool diffuse = level.x + 1U == level.y;
    const Microfacets facets = Microfacets::rough(float(level.x) / float(level.y - 2U));
    const float4 sum = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
        const float2 random((float(tap) + 0.5F) / float(taps), float(metal::reverse_bits(tap)) * 0x1p-32F);
        const auto gathered = [&](const float3 local, const float weight, const float density) {
            return weight > 0.0F ? held + weight * float4(environment.radiance(environment.outward(frame * local), 1.0F / (float(taps) * density)), 1.0F) : held;
        };
        const auto spread = [&] {
            const float3 local = cap_direction(bearing(math_tau * random.y), 1.0F - metal::sqrt(1.0F - random.x));
            return gathered(local, 1.0F, local.z * M_1_PI_F);
        };
        const auto mirrored = [&] {
            const float3 half_vector = facets.visible_normal(view, random.yx);
            const float3 local = metal::reflect(-view, half_vector);
            return gathered(local, local.z, 0.25F * facets.distribution(half_vector) * facets.masking(view));
        };
        return diffuse ? spread() : mirrored();
    });
    filtered.write(float4(sum.rgb / sum.w, 1.0F), grid_position());
}
