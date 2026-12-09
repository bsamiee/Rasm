#include "metal/shaders/finish/film.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

inline auto mark_shot(const SeedParameters seed, const uint index) -> uint { return branch(seeded(seed), index); }

inline auto mark_shown(const float likelihood, const uint field) -> bool { return uniforms(int4(0), field).x < likelihood; }

inline auto mark_unheld(const MarkParameters mark, const uint index) -> uint { return mark_shot(SeedParameters{mark.Seed.Seed, 0U, mark.Seed.Stream}, index); }

inline auto marked(const float4 color, const float2 mark) -> float4 { return metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a); }

// --- [FIELDS]

inline auto scratches(constant DamageMarks& marks, const uint field, const float2 pixel, const float width) -> float2 {
    const float across = pixel.x / (2.0F * width) * marks.ScratchCount;
    const float4 site =
        voronoi_sample(VoronoiFeatureCodeF1, 2, float4(across, marks.ScratchDrift, 0.0F, 0.0F), marks.SiteOctaves, marks.SiteExponent, marks.SiteRandomness, 0.0F, branch(field, 0U)).Site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.ScratchCount * width, marks.ScratchWidth, 1.0F);
    return float2(coverage, uniforms(int4(metal::floor(site)), branch(field, 1U)).x < marks.Scratches.White ? coverage : 0.0F);
}

inline auto hairs(constant DamageMarks& marks, const uint field, const float2 pixel) -> float2 {
    const float4 strand = float4(pixel / (2.0F * marks.HairLength), 0.0F, 0.0F);
    const float2 curl = marks.HairCurl * float2(fbm(2, strand, marks.StrandOctaves, branch(field, 0U)), fbm(2, strand, marks.StrandOctaves, branch(field, 1U)));
    const NoiseSample edge =
        voronoi_sample(VoronoiFeatureCodeDistanceToEdge, 3, float4(strand.xy + curl, marks.HairDrift, 0.0F), marks.SiteOctaves, marks.SiteExponent, marks.SiteRandomness, 0.0F, branch(field, 2U));
    const float4 draw = uniforms(int4(metal::floor(edge.Site)), branch(field, 3U));
    const float open = metal::smoothstep(0.0F, 1.0F, (0.5F + 0.5F * fbm(2, strand, marks.StrandOctaves, branch(field, 4U)) - 0.45F) / 0.1F);
    const float coverage = draw.x < marks.HairShare ? field_stroke(edge.Value * marks.HairLength, marks.HairWidth, 1.0F) * open : 0.0F;
    return float2(coverage, draw.y < marks.Hairs.White ? coverage : 0.0F);
}

inline auto spots(const SpotParameters spot, const uint index, const float2 point, const float side, const TableTexture rule) -> float2 {
    const uint field = mark_shot(spot.Mark.Seed, index);
    return mark_shown(spot.Mark.Likelihood, field) ? point_disc(spot.Cells, point, side, field, spot.Mark.White, rule) : float2(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             metal::texture2d<float, metal::access::read> rule [[texture(2)]],
                             constant DamageMarks& marks [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 pixel = 2.0F * float2(position) + 1.0F - extent;
    const float side = metal::min(extent.x, extent.y);
    const float2 point = pixel / (2.0F * side);
    const float2 scratched =
        marks.ScratchCount > 0.0F && mark_shown(marks.Scratches.Likelihood, mark_shot(marks.Scratches.Seed, 3U)) ? scratches(marks, mark_unheld(marks.Scratches, 3U), pixel, extent.x) : float2(0.0F);
    const float2 haired = marks.HairShare > 0.0F && mark_shown(marks.Hairs.Likelihood, mark_shot(marks.Hairs.Seed, 4U)) ? hairs(marks, mark_unheld(marks.Hairs, 4U), pixel) : float2(0.0F);
    const float4 spotted =
        marked(marked(marked(frame.read(position), spots(marks.Specks, 0U, point, side, rule)), spots(marks.Dirt, 1U, point, side, rule)), spots(marks.Blotches, 2U, point, side, rule));
    output.write(marked(marked(spotted, scratched), haired), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             constant FlickerGain& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = frame.read(position);
    output.write(float4(color.rgb * metal::exp2(parameters.Depth * fbm(1, float4(parameters.Position, 0.0F, 0.0F, 0.0F), parameters.Octaves, seeded(parameters.Seed))), color.a), position);
}
