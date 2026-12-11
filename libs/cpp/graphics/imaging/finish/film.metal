#include "graphics/imaging/finish/film.h"
#include "graphics/shading/aperture.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

inline auto mark_fields(const Mark_parameters mark, const uint index) -> uint3 {
    const auto shot = [&](const uint period) { return branch(seeded(rasm_metal_seed_parameters{mark.seed.seed, period, mark.seed.stream}), index); };
    return uint3(uint(uniforms(int4(0), shot(mark.seed.period)).x < mark.likelihood), shot(mark.seed.period), shot(0U));
}

inline auto marked(const float4 color, const float2 mark) -> float4 { return metal::all(mark == 0.0F) ? color : float4(color.rgb * (1.0F - mark.x) + color.a * mark.y, color.a); }

// --- [FIELDS]

inline auto scratches(const thread Damage_marks& marks, const uint field, const float2 offset, const float width) -> float2 {
    const float across = offset.x / width * marks.scratch_count;
    const float4 site =
        voronoi_sample(rasm_metal_voronoi_feature_code_f1, 2, float4(across, marks.scratch_drift, 0.0F, 0.0F), marks.site_octaves, marks.site_exponent, marks.site_randomness, 0.0F, branch(field, 0U))
            .site;
    const float coverage = field_stroke(metal::abs(site.x - across) / marks.scratch_count * width, marks.scratch_width, 1.0F);
    return float2(coverage, unit_draws(hashed(int4(metal::floor(site)), branch(field, 1U))).x < marks.scratches.white ? coverage : 0.0F);
}

inline auto hairs(const thread Damage_marks& marks, const uint field, const float2 offset) -> float2 {
    const float4 strand = float4(offset / marks.hair_length, 0.0F, 0.0F);
    const float2 curl = marks.hair_curl * float2(fbm(2, strand, marks.strand_octaves, branch(field, 0U)), fbm(2, strand, marks.strand_octaves, branch(field, 1U)));
    const Noise_sample edge = voronoi_sample(
        rasm_metal_voronoi_feature_code_distance_to_edge, 3, float4(strand.xy + curl, marks.hair_drift, 0.0F), marks.site_octaves, marks.site_exponent, marks.site_randomness, 0.0F, branch(field, 2U));
    const float2 draw = unit_draws(hashed(int4(metal::floor(edge.site)), branch(field, 3U)).xy);
    const float coverage = draw.x < marks.hair_share
                               ? field_stroke(edge.value * marks.hair_length, marks.hair_width, 1.0F) * metal::smoothstep(-0.1F, 0.1F, fbm(2, strand, marks.strand_octaves, branch(field, 4U)))
                               : 0.0F;
    return float2(coverage, draw.y < marks.hairs.white ? coverage : 0.0F);
}

inline auto spots(const thread Spot_parameters& spot, const uint2 fields, const float2 offset, const float side, const rasm_metal_table_texture rule) -> float2 {
    const thread Cell_parameters& cells = spot.cells;
    const uint sites = branch(fields.y, 0U);
    const uint colors = branch(fields.y, 1U);
    const float scale = cells.spacing * side;
    const float4 pixel = float4(offset - 0.5F, offset + 0.5F) * (1.0F / scale);
    const float whiteness = spot.mark.white * cells.density;
    const int2 first = int2(metal::floor(pixel.xy - cells.randomness - cells.largest));
    const int2 last = int2(metal::floor(pixel.zw + cells.largest));
    const auto weighed = [&](const int4 cell, const float3 draw) __attribute__((always_inline)) -> float {
        const float2 drawn = cell_draw(cells, float4(draw, 0.0F));
        const float2 site = float2(cell.xy) + unit_draws(hashed(cell, sites).xy) * cells.randomness;
        return drawn.x > 0.0F ? metal::min(iris_mass(cells.disc, drawn.x, cells.softness * drawn.x, pixel - site.xyxy, rule) * drawn.y * (scale * scale), 1.0F) : 0.0F;
    };
    const auto covered = [&](const auto& self, const float2 disc, const int2 at) __attribute__((always_inline)) -> float2 {
        const int4 cell = int4(at, 0, 0);
        const float3 draw = unit_draws(hashed(cell, colors));
        const float weight = draw.x < cells.density ? weighed(cell, draw) : 0.0F;
        const float2 held = float2(disc.x + weight * (1.0F - disc.x), metal::mix(disc.y, float(draw.x < whiteness), weight));
        return metal::all(at == last) ? held : self(self, held, metal::select(at + int2(1, 0), int2(first.x, at.y + 1), bool2(at.x == last.x)));
    };
    return fields.x != 0U && metal::all(first <= last) ? covered(covered, float2(0.0F), first) : float2(0.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void damage_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             metal::texture2d<float, metal::access::read> rule [[texture(2)]],
                             constant Damage_marks& marks [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]],
                             const uint index [[thread_index_in_threadgroup]]) {
    const float4 color = frame.read(position);
    threadgroup metal::array<uint3, 5> drawn;
    const auto& fields = shared(drawn, index, [&] {
        return metal::array<uint3, 5>{
            mark_fields(marks.specks.mark, 0U), mark_fields(marks.dirt.mark, 1U), mark_fields(marks.blotches.mark, 2U), mark_fields(marks.scratches, 3U), mark_fields(marks.hairs, 4U)};
    });
    const Damage_marks local = marks;
    const float2 extent = float2(output.get_width(), output.get_height());
    const float2 offset = pixel_offset(position, extent);
    const float side = metal::min(extent.x, extent.y);
    const float2 scratched = local.scratch_count > 0.0F && fields[3].x != 0U ? scratches(local, fields[3].z, offset, extent.x) : float2(0.0F);
    const float2 haired = local.hair_share > 0.0F && fields[4].x != 0U ? hairs(local, fields[4].z, offset) : float2(0.0F);
    const float4 spotted = marked(marked(marked(color, spots(local.specks, fields[0].xy, offset, side, rule)), spots(local.dirt, fields[1].xy, offset, side, rule)),
                                  spots(local.blotches, fields[2].xy, offset, side, rule));
    output.write(marked(marked(spotted, scratched), haired), position);
}

[[kernel]] void flicker_gain(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> frame [[texture(1)]],
                             constant Flicker_gain& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]],
                             const uint index [[thread_index_in_threadgroup]]) {
    const float4 color = frame.read(position);
    threadgroup float flicker;
    const float gain = shared(flicker, index, [&] { return metal::exp2(parameters.depth * fbm(1, float4(parameters.position, 0.0F, 0.0F, 0.0F), parameters.octaves, seeded(parameters.seed))); });
    output.write(float4(color.rgb * gain, color.a), position);
}
