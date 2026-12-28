#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "hatching.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float2 structure_alignment_range(0.05F, 0.4F);
constexpr constant float stroke_overlap = 0.85F;

// --- [TYPES] ---------------------------------------------------------------------------

struct Hatch_arc {
    float2 origin;
    float2 heading;
    float curvature;

    auto coordinates(const float2 at) const -> float2 {
        const float2 offset = at - origin;
        const float along = metal::dot(offset, heading);
        const float across = heading.x * offset.y - heading.y * offset.x;
        const auto curved = [&] {
            const float radial_term = curvature * metal::length_squared(offset) - 2.0F * across;
            const float angular_offset = metal::precise::atan2(curvature * along, 1.0F - curvature * across);
            return float2(angular_offset / curvature, radial_term / (1.0F + metal::sqrt(metal::max(1.0F + curvature * radial_term, 0.0F))));
        };
        return curvature == 0.0F ? float2(along, -across) : curved();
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
    const auto aligned_direction = [&](const float2 origin) {
        const float2 turn = Orientation::doubled(clamped(structure, int2(metal::floor(origin))).xyz);
        const float coherence = metal::length(turn);
        const float share = record.following * metal::smoothstep(structure_alignment_range.x, structure_alignment_range.y, coherence);
        return Orientation::of(metal::mix(bearing(2.0F * record.angle), safe_div(turn, float2(coherence)), share)).along;
    };
    const auto kubelka_munk_transmittance = [&](const Hatch_layer layer, const uint field, const float paper_coverage) {
        const metal::float2x2 lattice = rotation(-(layer.angle + record.angle));
        const float2 pitch(metal::max(layer.spacing, stroke_overlap * layer.length), layer.spacing);
        const float reach = 0.5F * layer.length;
        const float width = layer.width * metal::smoothstep(0.0F, 1.0F, (darkness - layer.onset) / metal::max(layer.softness, FLT_EPSILON));
        const float half_width = 0.5F * width;
        const float radial = metal::sqrt(reach * reach + half_width * half_width + reach * half_width * metal::sin(0.25F) * 2.0F);
        const float2 extent = record.following > 0.0F ? float2(radial) : float2(reach, half_width);
        const float limit = radial + 0.5F * M_SQRT2_F;
        const float2 scale = (extent + 0.5F * M_SQRT2_F) / pitch + 0.5F * layer.jitter;
        const float2 center = lattice * at / pitch - 0.5F;
        const int2 first = int2(metal::ceil(center - scale));
        const uint2 window = uint2(metal::max(int2(metal::floor(center + scale)) - first + 1, 0));
        return fold(Steps<hatch_most_across * hatch_most_down>(window.x * window.y), paper_coverage, [&](const uint index, const float held) {
            const int2 cell = first + int2(uint2(index % window.x, index / window.x));
            const float4 draws = unit_draws(cell, field);
            const float2 origin = metal::transpose(lattice) * ((float2(cell) + 0.5F + layer.jitter * (draws.xy - 0.5F)) * pitch);
            const float2 offset = at - origin;
            const auto stroke = [&] {
                const metal::float2x2 leaning = rotation(layer.angle);
                const float length = metal::fma(-layer.shortening, draws.z, 1.0F) * reach;
                const auto curved = [&] {
                    const float2 heading = leaning * aligned_direction(origin);
                    const auto ahead = [&](const float side) {
                        const float2 next = leaning * aligned_direction(origin + side * 0.5F * length * heading);
                        return next * metal::copysign(1.0F, metal::dot(next, heading));
                    };
                    const float2 before = ahead(-1.0F);
                    const float2 after = ahead(1.0F);
                    return Hatch_arc{origin, heading, (before.x * after.y - before.y * after.x) * metal::max(metal::dot(before, after), 0.0F) / length};
                };
                const Hatch_arc arc = record.following > 0.0F ? curved() : Hatch_arc{origin, leaning * bearing(record.angle), 0.0F};
                const float2 coordinates = arc.coordinates(at);
                const float tip_distance_fraction = metal::saturate(1.0F - metal::abs(coordinates.x) / length);
                const float taper_gain = metal::smoothstep(0.0F, metal::max(layer.taper, 1.0F / length), tip_distance_fraction);
                return outline_coverage(coordinates.y, width * taper_gain * metal::fma(-layer.thinning, draws.w, 1.0F), 1.0F);
            };
            return metal::length_squared(offset) <= limit * limit ? held * (1.0F - stroke()) : held;
        });
    };
    const auto composite_hatching = [&] {
        const float paper_coverage = fold(Steps<hatch_most_layers>(record.layers), 1.0F, [&](const uint index, const float held) {
            return darkness > layers[index].onset ? kubelka_munk_transmittance(layers[index], branch(record.seed, index), held) : held;
        });
        return metal::mix(float4(record.ink), float4(record.paper), paper_coverage) * color.a;
    };
    output.write(color.a > 0.0F ? composite_hatching() : color, id);
}
