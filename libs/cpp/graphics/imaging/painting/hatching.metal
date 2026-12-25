#include <metal_stdlib>

#include "graphics/imaging/filters/structure_tensor.h"
#include "graphics/imaging/painting/hatching.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/sampling.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float2 followed_coherence(0.05F, 0.4F);
constexpr constant float stroke_overlap = 0.85F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Arc {
    float2 origin;
    float2 heading;
    float curvature;

    auto place(const float2 at) const -> float2 {
        const float2 offset = at - origin;
        const float along = metal::dot(offset, heading);
        const float across = heading.x * offset.y - heading.y * offset.x;
        const float bent = curvature * metal::length_squared(offset) - 2.0F * across;
        const float turned = metal::precise::atan2(curvature * along, 1.0F - curvature * across);
        return float2(safe_div(turned, curvature, along), bent / (1.0F + metal::sqrt(metal::max(1.0F + curvature * bent, 0.0F))));
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void hatching(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> structure [[texture(2)]],
    const constant Hatching& record [[buffer(0)]],
    const constant Hatch_layer* const layers [[buffer(1)]]) {
    const uint2 id = grid_position();
    const float2 at = shading::sample_position(id);
    const float4 color = source.read(id);
    const float darkness = 1.0F - metal::saturate(metal::dot(unpremultiply_translucent(color).rgb, float3(record.luminance)));
    const auto followed = [&](const float2 origin) {
        const float2 turn = Orientation::doubled(clamped(structure, int2(metal::floor(origin))).xyz);
        const float coherence = metal::length(turn);
        const float share = record.following * metal::smoothstep(followed_coherence.x, followed_coherence.y, coherence);
        return Orientation::of(metal::mix(bearing(2.0F * record.angle), safe_div(turn, float2(coherence)), share)).along;
    };
    const auto drawn = [&](const Hatch_layer layer, const uint field, const float bare) {
        const metal::float2x2 lattice = rotation(-(layer.angle + record.angle));
        const float2 pitch(metal::max(layer.spacing, stroke_overlap * layer.length), layer.spacing);
        const float reach = 0.5F * layer.length;
        const float2 extent(reach, record.following > 0.0F ? reach : 0.5F * layer.width);
        const uint2 beside = metal::min(uint2((extent + 1.0F) / pitch + 0.5F * layer.jitter + 0.5F), uint2(hatch_most_across, hatch_most_down) / 2U);
        const int2 window = 2 * int2(beside) + 1;
        const int2 first = int2(metal::floor(lattice * at / pitch)) - int2(beside);
        const float width = layer.width * metal::smoothstep(0.0F, 1.0F, (darkness - layer.onset) / metal::max(layer.softness, FLT_EPSILON));
        return fold(Steps<hatch_most_across * hatch_most_down>(uint(window.x * window.y)), bare, [&](const uint index, const float held) {
            const int2 cell = first + int2(int(index) % window.x, int(index) / window.x);
            const float4 draws = unit_draws(cell, field);
            const float2 origin = metal::transpose(lattice) * ((float2(cell) + 0.5F + layer.jitter * (draws.xy - 0.5F)) * pitch);
            const float2 offset = at - origin;
            const auto stroke = [&] {
                const metal::float2x2 leaning = rotation(layer.angle);
                const float length = metal::fma(-layer.shortening, draws.z, 1.0F) * reach;
                const auto curved = [&] {
                    const float2 heading = leaning * followed(origin);
                    const auto ahead = [&](const float side) {
                        const float2 next = leaning * followed(origin + side * 0.5F * length * heading);
                        return next * metal::copysign(1.0F, metal::dot(next, heading));
                    };
                    const float2 before = ahead(-1.0F);
                    const float2 after = ahead(1.0F);
                    return Arc{origin, heading, (before.x * after.y - before.y * after.x) * metal::max(metal::dot(before, after), 0.0F) / length};
                };
                const Arc arc = record.following > 0.0F ? curved() : Arc{origin, leaning * bearing(record.angle), 0.0F};
                const float2 place = arc.place(at);
                const float rest = metal::saturate(1.0F - metal::abs(place.x) / length);
                const float narrowed = metal::smoothstep(0.0F, metal::max(layer.taper, 1.0F / length), rest);
                return field_stroke(place.y, width * narrowed * metal::fma(-layer.thinning, draws.w, 1.0F), 1.0F);
            };
            return metal::length_squared(offset) < (reach + 1.0F) * (reach + 1.0F) ? held * (1.0F - stroke()) : held;
        });
    };
    const float bare = fold(Steps<hatch_most_layers>(record.layers), 1.0F, [&](const uint index, const float held) {
        return darkness > layers[index].onset ? drawn(layers[index], branch(record.seed, index), held) : held;
    });
    output.write(metal::mix(float4(record.ink), float4(record.paper), bare) * color.a, id);
}
