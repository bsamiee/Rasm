#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "lighting.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float blind_shade = 0.45F;
constexpr constant float rim_start = 0.5F;
constexpr constant float rim_falloff = 1.4F;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASUREMENTS]

[[kernel]] void lighting_levels(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> source [[texture(1)]], constant Lighting_levels& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 color = source.read(position);
    const float level = metal::max(metal::dot(color.rgb, float3(parameters.weights)), parameters.floor);
    output.write(color.a > 0.0F && present(color) && metal::isfinite(level) ? float4(level, level, 0.0F, 1.0F) : float4(0.0F, parameters.floor, 0.0F, 0.0F), position);
}

[[kernel]] void lighting_gradients(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> across [[texture(2)]],
    metal::texture2d<float, metal::access::read> down [[texture(3)]],
    constant Lighting_gradients& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal::float2x4 slopes(across.read(position), down.read(position));
    const float2 gradient(slopes[0].y, slopes[1].y);
    const float magnitude = metal::length(gradient);
    const float3 moment = parameters.steepest != 0U ? float3(metal::max(metal::abs(gradient.x), metal::abs(gradient.y))) : magnitude * float3(gradient, magnitude);
    const float covered = slopes[0].a == 0.0F && slopes[1].a == 0.0F ? levels.read(position).a : 0.0F;
    output.write(covered > 0.0F && present(moment) ? covered * float4(moment, 1.0F) : float4(0.0F), position);
}

[[kernel]] void lighting_band(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> sample [[texture(1)]],
    metal::texture2d<float, metal::access::read> levels [[texture(2)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(3)]],
    constant Lighting_band& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float4 level = levels.read(position);
    const float2 band = metal::max(float2(ranks.read(uint2(uint(parameters.low), 0U)).x, ranks.read(uint2(uint(parameters.high), 0U)).x), parameters.floor);
    const bool banded = level.a > 0.0F && level.y >= band.x && level.y <= band.y;
    const float weight = banded ? metal::select(1.0F, level.y - band.x, parameters.excess != 0U) : 0.0F;
    const auto summed = [&] { return parameters.centroid != 0U ? float3(shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output))), 0.0F) : sample.read(position).rgb; };
    output.write(weight > 0.0F ? weight * float4(summed(), 1.0F) : float4(0.0F), position);
}

// --- [SCENES]

[[kernel]] void reference_scene(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> highlights [[texture(1)]], constant Reference_scene& scene [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::clip_to_ndc(shading::sample_position(position), float2(texture_extent(output)));
    const float squared = metal::length_squared(point);
    const float3 ambient = (scene.level + 0.5F * metal::max(metal::dot(point + 1.0F, float2(scene.gradient)), 0.0F)) * float3(scene.tint);
    const float3 light = fold(Steps<uint(reference_scene_lights)>(highlights.get_width() / 2U), ambient, [&](const uint index, const float3 held) {
        const float4 shape = highlights.read(uint2(2U * index, 0U));
        return held + shape.w * metal::fast::exp(-metal::distance_squared(point, shape.xy) * shape.z) * highlights.read(uint2(2U * index + 1U, 0U)).rgb;
    });
    const float phase = metal::fract(0.5F * point.y * scene.blinds);
    const float shade = scene.blinds > 0.0F && (phase >= 0.5F || phase <= 0.0F) ? blind_shade : 1.0F;
    const float rim = scene.rim * metal::fast::powr(metal::max(metal::fast::sqrt(squared) - rim_start, 0.0F), rim_falloff);
    output.write(float4((light * shade + rim) * (1.0F - metal::min(squared, 1.0F) * scene.vignette), 1.0F), position);
}
