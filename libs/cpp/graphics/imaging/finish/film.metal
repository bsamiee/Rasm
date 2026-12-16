#include "graphics/imaging/finish/film.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/scatter.h"
#include "graphics/shading/varying.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

inline auto mark_fields(const Mark_parameters mark, const uint index) -> uint2 {
    const auto shot = [&](const uint period) { return branch(seeded(rasm_metal_seed_parameters{mark.seed.seed, period, mark.seed.stream}), index); };
    return uint2(uint(unit_draws(int4(0), shot(mark.seed.period)).x < mark.likelihood), shot(0U));
}

inline auto marked(const float4 color, const float2 mark) -> float4 { return metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a); }

// --- [FIELDS]

inline auto scratches(constant Damage_marks& marks, const uint field, const float2 offset, const float width) -> float2 {
    const float across = offset.x / width * marks.scratch_count;
    const rasm_metal_voronoi_parameters cells{rasm_metal_voronoi_feature_code_f1, marks.site_exponent, marks.site_randomness, 0.0F};
    const float4 site = voronoi_sample(float2(across, marks.scratch_drift), marks.site_octaves, cells, branch(field, 0U)).site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.scratch_count * width, marks.scratch_width, 1.0F);
    return float2(coverage, unit_draws(int4(metal::floor(site)), branch(field, 1U)).x < marks.scratches.white ? coverage : 0.0F);
}

inline auto hairs(constant Damage_marks& marks, const uint field, const float2 offset) -> float2 {
    const float2 strand = offset / marks.hair_length;
    const float2 curl = marks.hair_curl * float2(fbm(strand, marks.strand_octaves, branch(field, 0U)), fbm(strand, marks.strand_octaves, branch(field, 1U)));
    const rasm_metal_voronoi_parameters cells{rasm_metal_voronoi_feature_code_distance_to_edge, marks.site_exponent, marks.site_randomness, 0.0F};
    const Noise_sample edge = voronoi_sample(float3(strand + curl, marks.hair_drift), marks.site_octaves, cells, branch(field, 2U));
    const float2 draw = unit_draws(int4(metal::floor(edge.site)), branch(field, 3U)).xy;
    const float coverage =
        draw.x < marks.hair_share ? field_stroke(edge.value * marks.hair_length, marks.hair_width, 1.0F) * metal::smoothstep(-0.1F, 0.1F, fbm(strand, marks.strand_octaves, branch(field, 4U))) : 0.0F;
    return float2(coverage, draw.y < marks.hairs.white ? coverage : 0.0F);
}

inline auto spots(constant Spot_parameters& spot, const uint index, const float2 offset, const float2 extent) -> float2 {
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const auto stained = [&](const float2 held, const Scattered element, const float2 apart, const Scatter_lattice) {
        const float weight = metal::saturate(scatter_disc(element, apart, spot.softness, pixel) * element.gain * element.share);
        return float2(held.x + weight * (1.0F - held.x), metal::mix(held.y, float(element.draw.x < spot.mark.white), weight));
    };
    return mark_fields(spot.mark, index).x != 0U ? scatter_fold(spot.elements, offset * pixel, reach, pixel, varied_across(extent), float2(0.0F), stained) : float2(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Damage_marks& marks [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const uint2 scratch = mark_fields(marks.scratches, 3U);
    const uint2 hair = mark_fields(marks.hairs, 4U);
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 offset = pixel_offset(position, extent);
    const float2 scratched = marks.scratch_count > 0.0F && scratch.x != 0U ? scratches(marks, scratch.y, offset, extent.x) : float2(0.0F);
    const float2 haired = marks.hair_share > 0.0F && hair.x != 0U ? hairs(marks, hair.y, offset) : float2(0.0F);
    const float4 spotted =
        marked(marked(marked(frame.read(position), spots(marks.specks, 0U, offset, extent)), spots(marks.dirt, 1U, offset, extent)), spots(marks.blotches, 2U, offset, extent));
    output.write(marked(marked(spotted, scratched), haired), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Flicker_gain& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 color = frame.read(position);
    const float gain = metal::exp2(parameters.depth * fbm(parameters.position, parameters.octaves, seeded(parameters.seed)));
    output.write(float4(color.rgb * gain, color.a), position);
}
