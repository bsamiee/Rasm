#include <metal_stdlib>

#include "glyphs.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

inline auto glyph_sampled(metal::texture2d<float, metal::access::read> atlas, const uint2 glyph, const uint side, const float2 local) -> float {
    const uint2 origin = glyph * side;
    const auto filtered = [&] {
        constexpr metal::sampler edge(metal::coord::pixel, metal::address::clamp_to_edge);
        const float2 point = metal::clamp(local - 0.5F, 0.0F, float(side - 1U));
        const uint2 base = metal::min(uint2(point), side - 2U);
        const float2 weight = point - float2(base);
        const int2 at = int2(origin + base);
        const auto [upper_left, upper_right] = atlas.block_read<2, 1>(edge, at);
        const auto [lower_left, lower_right] = atlas.block_read<2, 1>(edge, at, int2(0, 1));
        const float2 rows = metal::mix(float2(upper_left.a, lower_left.a), float2(upper_right.a, lower_right.a), weight.x);
        return metal::mix(rows.x, rows.y, weight.y);
    };
    return side > 1U ? filtered() : atlas.read(origin).a;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void glyph_inks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 cell = uint2(position.x % means.get_width(), position.x / means.get_width());
    const float ink = means.read(cell).a;
    output.write(float4(metal::isnan(ink) ? -INFINITY : ink, float2(cell), 1.0F), position);
}

[[kernel]] void glyph_alignment(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]], constant Glyph_alignment& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 cell = int2(position);
    const auto level = [&](const int2 at) { return metal::dot(float3(parameters.luminance), unpremultiply(clamped(means, cell + at)).rgb); };
    const float2 gradient = float2(level(int2(1, 0)) - level(int2(-1, 0)), level(int2(0, 1)) - level(int2(0, -1)));
    const float2 cardinal = float2(gradient.y, -gradient.x);
    const float2 tangent = cardinal.x < 0.0F ? -cardinal : cardinal;
    const float angle = metal::any(gradient != 0.0F) ? metal::precise::atan2(tangent.y, tangent.x) * parameters.follow : 0.0F;
    output.write(float4(bearing(angle), 0.0F, 1.0F), position);
}

[[kernel]] void glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> atlas [[texture(2)]],
    metal::texture2d<float, metal::access::read> means [[texture(3)]],
    metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
    metal::texture2d<float, metal::access::read> colors [[texture(5)]],
    constant Glyph_tiles& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 pixels = texture_extent(output);
    const uint2 center = (2U * position + 1U) * texture_extent(means);
    const uint2 cell = center / (2U * pixels);
    const uint field = seeded(parameters.seed);
    const int4 key = int4(int2(cell), 0, 0);
    const float4 gray = unit_draws(key, branch(field, 0U));
    const float3 mean = unpremultiply(means.read(cell)).rgb;
    const float level = metal::saturate(metal::saturate(metal::dot(float3(parameters.luminance), mean)) + parameters.jitter * (gray.x - 0.5F));
    const uint2 glyph = uint2(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1U), 0U)).yz);
    const float2 cell_size = float2(pixels) / float2(texture_extent(means));
    const float pitch = metal::max(cell_size.x, cell_size.y);
    const float2 within = (float2(center % (2U * pixels)) / float2(2U * pixels) - 0.5F) * cell_size / pitch;
    const float2 rotation = metal::is_null_texture(parameters.alignment) ? float2(1.0F, 0.0F) : parameters.alignment.read(cell).xy;
    const metal::float2x2 frame(rotation * float2(1.0F, -1.0F), rotation.yx);
    const float side = float(parameters.side);
    const float2 local = (frame * within + 0.5F) * side;
    const auto cover = [&](const float2 tap) { return metal::all(tap >= 0.0F && tap < side) ? glyph_sampled(atlas, glyph, parameters.side, tap) : 0.0F; };
    const float stretch = side / pitch;
    const auto filtered = [&] {
        const float separation = metal::saturate(stretch - 1.0F) * stretch / (2.0F * metal::sqrt(3.0F));
        const float2 across = frame[0] * separation;
        const float2 down = frame[1] * separation;
        return 0.25F * (cover(local - across - down) + cover(local + across - down) + cover(local - across + down) + cover(local + across + down));
    };
    const float glyph_coverage = stretch > 1.0F ? filtered() : cover(local);
    const auto text = [&]() -> float3 {
        switch (parameters.coloring) {
        case glyph_coloring_code_input:
            return mean;
        case glyph_coloring_code_text:
            return colors.read(uint2(0U)).rgb;
        case glyph_coloring_code_per_cell:
            return metal::mix(float3(gray.y), unit_draws(key, branch(field, 1U)).xyz, parameters.saturation);
        }
    };
    const float4 source = input.read(position);
    const float4 under = colors.read(uint2(1U, 0U));
    const float4 over = colors.read(uint2(0U));
    const float3 background = metal::mix(unpremultiply_translucent(source).rgb, under.rgb, under.a);
    const float3 printed = metal::mix(background, text(), glyph_coverage * over.a);
    output.write(source.a == 0.0F ? source : premultiply_translucent(float4(printed, source.a)), position);
}
