#include "metal/shaders/compute/finish/film.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/iris.h"
#include "metal/shaders/shared/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

inline auto mark_shot(const rasm_metal_seed_parameters seed, const uint index) -> uint { return branch(seeded(seed), index); }

inline auto mark_shown(const float likelihood, const uint field) -> bool { return uniforms(int4(0), field).x < likelihood; }

inline auto mark_unheld(const Mark_parameters mark, const uint index) -> uint { return mark_shot(rasm_metal_seed_parameters{mark.seed.seed, 0U, mark.seed.stream}, index); }

inline auto marked(const float4 color, const float2 mark) -> float4 { return metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a); }

// --- [FIELDS]

inline auto scratches(constant Damage_marks& marks, const uint field, const float2 offset, const float width) -> float2 {
    const float across = offset.x / width * marks.scratch_count;
    const float4 site =
        voronoi_sample(rasm_metal_voronoi_feature_code_f1, 2, float4(across, marks.scratch_drift, 0.0F, 0.0F), marks.site_octaves, marks.site_exponent, marks.site_randomness, 0.0F, branch(field, 0U))
            .site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.scratch_count * width, marks.scratch_width, 1.0F);
    return float2(coverage, uniforms(int4(metal::floor(site)), branch(field, 1U)).x < marks.scratches.white ? coverage : 0.0F);
}

inline auto hairs(constant Damage_marks& marks, const uint field, const float2 offset) -> float2 {
    const float4 strand = float4(offset / marks.hair_length, 0.0F, 0.0F);
    const float2 curl = marks.hair_curl * float2(fbm(2, strand, marks.strand_octaves, branch(field, 0U)), fbm(2, strand, marks.strand_octaves, branch(field, 1U)));
    const Noise_sample edge = voronoi_sample(
        rasm_metal_voronoi_feature_code_distance_to_edge, 3, float4(strand.xy + curl, marks.hair_drift, 0.0F), marks.site_octaves, marks.site_exponent, marks.site_randomness, 0.0F, branch(field, 2U));
    const float4 draw = uniforms(int4(metal::floor(edge.site)), branch(field, 3U));
    const float open = metal::smoothstep(0.0F, 1.0F, (0.5F + 0.5F * fbm(2, strand, marks.strand_octaves, branch(field, 4U)) - 0.45F) / 0.1F);
    const float coverage = draw.x < marks.hair_share ? field_stroke(edge.value * marks.hair_length, marks.hair_width, 1.0F) * open : 0.0F;
    return float2(coverage, draw.y < marks.hairs.white ? coverage : 0.0F);
}

inline auto spots(const Spot_parameters spot, const uint index, const float2 point, const float side, const rasm_metal_table_texture rule) -> float2 {
    const Cell_parameters cells = spot.cells;
    const uint field = mark_shot(spot.mark.seed, index);
    if (!mark_shown(spot.mark.likelihood, field)) {
        return float2(0.0F);
    }
    const uint sites = branch(field, 0U);
    const uint colors = branch(field, 1U);
    const float width = 1.0F / (cells.spacing * side);
    const float2 at = point / cells.spacing;
    const int2 low = int2(metal::floor(at - width / 2.0F - cells.randomness - cells.largest));
    const int2 high = int2(metal::floor(at + width / 2.0F + cells.largest));
    float2 disc = float2(0.0F);
    for (int line = low.y; line <= high.y; ++line) {
        for (int column = low.x; column <= high.x; ++column) {
            const int4 cell = int4(column, line, 0, 0);
            const float4 draw = uniforms(cell, colors);
            if (!(draw.x < cells.density)) {
                continue;
            }
            const float2 drawn = cell_draw(cells, draw);
            const float2 site = float2(column, line) + uniforms(cell, sites).xy * cells.randomness;
            const float4 box = float4(at - width / 2.0F - site, at + width / 2.0F - site);
            const float weight = drawn.x > 0.0F ? metal::min(iris_mass(cells.disc, drawn.x, cells.softness * drawn.x, box, rule) * drawn.y / (width * width), 1.0F) : 0.0F;
            disc = float2(disc.x + weight * (1.0F - disc.x), metal::mix(disc.y, draw.x / cells.density < spot.mark.white ? 1.0F : 0.0F, weight));
        }
    }
    return disc;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             metal::texture2d<float, metal::access::read> rule [[texture(2)]],
                             constant Damage_marks& marks [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 offset = pixel_offset(position, extent);
    const float side = metal::min(extent.x, extent.y);
    const float2 point = offset / side;
    const float2 scratched =
        marks.scratch_count > 0.0F && mark_shown(marks.scratches.likelihood, mark_shot(marks.scratches.seed, 3U)) ? scratches(marks, mark_unheld(marks.scratches, 3U), offset, extent.x) : float2(0.0F);
    const float2 haired = marks.hair_share > 0.0F && mark_shown(marks.hairs.likelihood, mark_shot(marks.hairs.seed, 4U)) ? hairs(marks, mark_unheld(marks.hairs, 4U), offset) : float2(0.0F);
    const float4 spotted =
        marked(marked(marked(frame.read(position), spots(marks.specks, 0U, point, side, rule)), spots(marks.dirt, 1U, point, side, rule)), spots(marks.blotches, 2U, point, side, rule));
    output.write(marked(marked(spotted, scratched), haired), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             constant Flicker_gain& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float4 color = frame.read(position);
    output.write(float4(color.rgb * metal::exp2(parameters.depth * fbm(1, float4(parameters.position, 0.0F, 0.0F, 0.0F), parameters.octaves, seeded(parameters.seed))), color.a), position);
}
