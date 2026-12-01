#include <Fields.h>
#include <Hash.h>
#include <Noise.h>

#include "Film.h"
#include "Particles.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

inline auto mark_shot(const SeedParameters seed, const uint index) -> uint { return branch(seeded(seed), index); }

inline auto mark_shown(const MarkParameters mark, const uint index) -> bool { return uniforms(int4(0), mark_shot(mark.Seed, index)).x < mark.Likelihood; }

inline auto mark_unheld(const MarkParameters mark, const uint index) -> uint { return mark_shot(SeedParameters{mark.Seed.Seed, 0u, mark.Seed.Stream}, index); }

inline auto marked(const float4 color, const float2 mark) -> float4 { return float4(color.rgb * (1.0f - mark.x) + color.a * mark.y, color.a); }

// --- [FIELDS]

inline auto scratches(constant DamageMarks& marks, const uint field, const float2 pixel, const float width) -> float2 {
    const float across = pixel.x / (2.0f * width) * marks.ScratchCount;
    const float4 site =
        voronoi_sample(VoronoiFeatureCodeF1, 2, float4(across, marks.ScratchDrift, 0.0f, 0.0f), marks.SiteOctaves, marks.SiteExponent, marks.SiteRandomness, 0.0f, branch(field, 0u)).Site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.ScratchCount * width, marks.ScratchWidth, 1.0f);
    return float2(coverage, uniforms(int4(metal::floor(site)), branch(field, 1u)).x < marks.Scratches.White ? coverage : 0.0f);
}

inline auto hairs(constant DamageMarks& marks, const uint field, const float2 pixel) -> float2 {
    const float4 strand = float4(pixel / (2.0f * marks.HairLength), 0.0f, 0.0f);
    const float2 curl = marks.HairCurl * float2(fbm(2, strand, marks.StrandOctaves, branch(field, 0u)), fbm(2, strand, marks.StrandOctaves, branch(field, 1u)));
    const NoiseSample edge =
        voronoi_sample(VoronoiFeatureCodeDistanceToEdge, 3, float4(strand.xy + curl, marks.HairDrift, 0.0f), marks.SiteOctaves, marks.SiteExponent, marks.SiteRandomness, 0.0f, branch(field, 2u));
    const float4 draw = uniforms(int4(metal::floor(edge.Site)), branch(field, 3u));
    const float open = metal::smoothstep(0.0f, 1.0f, (0.5f + 0.5f * fbm(2, strand, marks.StrandOctaves, branch(field, 4u)) - 0.45f) / 0.1f);
    const float coverage = draw.x < marks.HairShare ? field_stroke(edge.Value * marks.HairLength, marks.HairWidth, 1.0f) * open : 0.0f;
    return float2(coverage, draw.y < marks.Hairs.White ? coverage : 0.0f);
}

inline auto spots(const SpotParameters spot, const uint index, const float2 point, const float side, const TableTexture rule) -> float2 {
    return mark_shown(spot.Mark, index) ? point_disc(spot.Cells, point, side, mark_shot(spot.Mark.Seed, index), spot.Mark.White, rule) : float2(0.0f);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             metal::texture2d<float, metal::access::read> rule [[texture(2)]],
                             constant DamageMarks& marks [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 pixel = 2.0f * float2(position) + 1.0f - extent;
    const float side = metal::min(extent.x, extent.y);
    const float2 point = pixel / (2.0f * side);
    const float2 scratched = mark_shown(marks.Scratches, 3u) ? scratches(marks, mark_unheld(marks.Scratches, 3u), pixel, extent.x) : float2(0.0f);
    const float2 haired = mark_shown(marks.Hairs, 4u) ? hairs(marks, mark_unheld(marks.Hairs, 4u), pixel) : float2(0.0f);
    const float4 spotted =
        marked(marked(marked(frame.read(position), spots(marks.Specks, 0u, point, side, rule)), spots(marks.Dirt, 1u, point, side, rule)), spots(marks.Blotches, 2u, point, side, rule));
    output.write(marked(marked(spotted, scratched), haired), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             constant FlickerGain& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = frame.read(position);
    output.write(float4(color.rgb * metal::exp2(parameters.Depth * fbm(1, float4(parameters.Position, 0.0f, 0.0f, 0.0f), parameters.Octaves, seeded(parameters.Seed))), color.a), position);
}
