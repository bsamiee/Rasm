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
    const auto shot = [&](const uint period) { return branch(seeded(metal_seed_parameters{mark.seed.seed, period, mark.seed.stream}), index); };
    return uint2(uint(unit_draws(int4(0), shot(mark.seed.period)).x < mark.likelihood), shot(0U));
}

inline auto stained(const float2 under, const float2 over) -> float2 { return under * (1.0F - over.x) + over; }

// --- [FIELDS]

inline auto scratches(constant Damage_marks& marks, const uint field, const float2 offset, const float width) -> float2 {
    const float across = offset.x / width * marks.scratch_count;
    const metal_voronoi_parameters cells{metal_voronoi_feature_code_f1, marks.site_exponent, marks.site_randomness, 0.0F};
    const float4 site = voronoi_sample(float2(across, marks.scratch_drift), marks.site_octaves, cells, branch(field, 0U)).site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.scratch_count * width, marks.scratch_width, 1.0F);
    return float2(coverage, unit_draws(int4(metal::floor(site)), branch(field, 1U)).x < marks.scratches.white ? coverage : 0.0F);
}

inline auto hairs(constant Damage_marks& marks, const uint field, const float2 offset) -> float2 {
    const float2 strand = offset / marks.hair_length;
    const float2 curl = marks.hair_curl * float2(fbm(strand, marks.strand_octaves, branch(field, 0U)), fbm(strand, marks.strand_octaves, branch(field, 1U)));
    const metal_voronoi_parameters cells{metal_voronoi_feature_code_distance_to_edge, marks.site_exponent, marks.site_randomness, 0.0F};
    const Noise_sample edge = voronoi_sample(float3(strand + curl, marks.hair_drift), marks.site_octaves, cells, branch(field, 2U));
    const float2 draw = unit_draws(int4(metal::floor(edge.site)), branch(field, 3U)).xy;
    const auto coverage = [&] {
        const float stroke = field_stroke(edge.value * marks.hair_length, marks.hair_width, 1.0F);
        return stroke > 0.0F ? stroke * metal::smoothstep(-0.1F, 0.1F, fbm(strand, marks.strand_octaves, branch(field, 4U))) : 0.0F;
    };
    const float alpha = draw.x < marks.hair_share ? coverage() : 0.0F;
    return float2(alpha, draw.y < marks.hairs.white ? alpha : 0.0F);
}

inline auto spots(constant Spot_parameters& spot, const uint index, const float2 offset, const float2 extent) -> float2 {
    const float pixel = 1.0F / metal::min(extent.x, extent.y);
    const auto reach = [](const float size, const float, const Scatter_lattice) { return size; };
    const auto deposited = [&](const float2 held, const Scattered element, const float2 apart, const Scatter_lattice) {
        const float weight = metal::saturate(scatter_disc(element, apart, spot.softness, pixel) * element.gain * element.share);
        return stained(held, float2(weight, element.draw.x < spot.mark.white ? weight : 0.0F));
    };
    return mark_fields(spot.mark, index).x != 0U ? scatter_fold(spot.elements, offset * pixel, reach, pixel, varied_across(extent), float2(0.0F), deposited) : float2(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Damage_marks& marks [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(texture_extent(output));
    const float2 offset = pixel_offset(position, extent);
    const auto scratched = [&] {
        const uint2 scratch = mark_fields(marks.scratches, 3U);
        return scratch.x != 0U ? scratches(marks, scratch.y, offset, extent.x) : float2(0.0F);
    };
    const auto haired = [&] {
        const uint2 hair = mark_fields(marks.hairs, 4U);
        return hair.x != 0U ? hairs(marks, hair.y, offset) : float2(0.0F);
    };
    const float2 speckled = spots(marks.specks, 0U, offset, extent);
    const float2 dirty = stained(speckled, spots(marks.dirt, 1U, offset, extent));
    const float2 spotted = stained(dirty, spots(marks.blotches, 2U, offset, extent));
    const float2 with_scratches = marks.scratch_count > 0.0F ? stained(spotted, scratched()) : spotted;
    const float2 mark = marks.hair_share > 0.0F && marks.hair_length > 0.0F ? stained(with_scratches, haired()) : with_scratches;
    const float4 color = frame.read(position);
    output.write(metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> frame [[texture(1)]],
    constant Flicker_gain& parameters [[buffer(0)]],
    const uint2 position [[thread_position_in_grid]]) {
    const float4 color = frame.read(position);
    const float gain = parameters.depth == 0.0F
                           ? 1.0F
                           : metal::simd_broadcast_first(metal::simd_is_first() ? metal::exp2(parameters.depth * fbm(parameters.position, parameters.octaves, seeded(parameters.seed))) : 0.0F);
    output.write(float4(color.rgb * gain, color.a), position);
}
