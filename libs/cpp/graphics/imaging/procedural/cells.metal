#include "graphics/imaging/procedural/cells.h"
#include "graphics/shading/color.h"
#include "graphics/shading/fields.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/noise.h"
#include "graphics/shading/primitives.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

inline auto cell_color(const float4 mean) -> float3 { return mean.a > 0.0F ? mean.rgb / mean.a : float3(0.0F); }

// --- [HALFTONES]

inline auto halftone_coverage(const rasm_metal_spot_function_code spot, const float cross_onset, const float2 point, const float level, const rasm_metal_packed_float3x2 screen) -> float {
    const rasm_metal_packed_float3x2 crossed{{screen.rows[1], packed_float2(-float2(screen.rows[0])), screen.rows[2]}};
    return level <= 0.0F ? 0.0F : 1.0F - (1.0F - spot_coverage(spot, point, level, screen, 0.0F)) * (cross_onset < 1.0F ? 1.0F - spot_coverage(spot, point, level, crossed, cross_onset) : 1.0F);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint2 pixels = uint2(input.get_width(), input.get_height());
    const uint2 cells = uint2(output.get_width(), output.get_height());
    const uint2 low = position * pixels;
    const uint2 high = low + pixels;
    const uint2 last = (high - 1U) / cells;
    const float2 inverse = 1.0F / float2(pixels);
    const auto share = [&](const uint2 at, const uint axis) -> float {
        return float(metal::min((at[axis] + 1U) * cells[axis], high[axis]) - metal::max(at[axis] * cells[axis], low[axis])) * inverse[axis];
    };
    const auto swept = [&](const auto& self, const float4 row, const uint2 at) -> float4 {
        const float4 stored = input.read(at);
        const float4 next = row + float4(stored.rgb * metal::select(stored.a, 1.0F, stored.a > 0.0F && stored.a < 1.0F), stored.a) * share(at, 0U);
        return at.x < last.x ? self(self, next, at + uint2(1U, 0U)) : next;
    };
    const auto summed = [&](const auto& self, const float4 sum, const uint2 at) -> float4 {
        const float4 next = sum + swept(swept, float4(0.0F), at) * share(at, 1U);
        return at.y < last.y ? self(self, next, at + uint2(0U, 1U)) : next;
    };
    output.write(summed(summed, float4(0.0F), low / cells), position);
}

[[kernel]] void mosaic_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> input [[texture(1)]],
                             metal::texture2d<float, metal::access::read> means [[texture(2)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const uint2 cell = position * uint2(means.get_width(), means.get_height()) / uint2(output.get_width(), output.get_height());
    output.write(premultiply(float4(cell_color(means.read(cell)), input.read(position).a), Alpha_association::stored), position);
}

[[kernel]] void mosaic_sites(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> input [[texture(1)]],
                             constant Mosaic_sites& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 pixels = float2(output.get_width(), output.get_height());
    const float4 site = basis_sample(parameters.cells, float4(pixel_offset(position, pixels) / parameters.pitch, 0.0F, 0.0F), seeded(parameters.seed)).site;
    const int2 source = metal::clamp(int2(metal::floor(site.xy * parameters.pitch + pixels / 2.0F)), int2(0), int2(pixels) - 1);
    output.write(premultiply(float4(unpremultiply(input.read(uint2(source)), Alpha_association::stored).rgb, input.read(position).a), Alpha_association::stored), position);
}

[[kernel]] void halftone_plates(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                metal::texture2d<float, metal::access::read> inks [[texture(2)]],
                                constant Halftone_plates& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = unpremultiply(input.read(position), Alpha_association::stored);
    const float2 point = pixel_offset(position, float2(output.get_width(), output.get_height()));
    const float3 saturated = metal::saturate(color.rgb);
    const float most = metal::max3(saturated.r, saturated.g, saturated.b);
    const float4 levels = parameters.separation == separation_code_mono ? float4(float3(0.0F), 1.0F - metal::saturate(metal::dot(float3(parameters.luminance), color.rgb)))
                                                                        : float4(metal::select(float3(0.0F), 1.0F - saturated / most, most > 0.0F), 1.0F - most);
    const float4 coverage = float4(halftone_coverage(parameters.spot, parameters.cross_onset, point, levels.x, parameters.cyan),
                                   halftone_coverage(parameters.spot, parameters.cross_onset, point, levels.y, parameters.magenta),
                                   halftone_coverage(parameters.spot, parameters.cross_onset, point, levels.z, parameters.yellow),
                                   halftone_coverage(parameters.spot, parameters.cross_onset, point, levels.w, parameters.key));
    const float3 transmitted = (1.0F - coverage.xyz) * (1.0F - coverage.w * (1.0F - inks.read(uint2(0U, 0U)).rgb));
    output.write(premultiply(float4((inks.get_width() > 1U ? inks.read(uint2(1U, 0U)).rgb : color.rgb) * transmitted, color.a), Alpha_association::stored), position);
}

[[kernel]] void
glyph_ranks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint2 cell = uint2(position.x % means.get_width(), position.x / means.get_width());
    const float ink = means.read(cell).a;
    const auto ranked = [&](const auto& self, const uint rank, const uint other) -> uint {
        const float held = table_entry(means, other).a;
        const uint next = rank + uint(metal::select(held < ink, held <= ink, other < position.x));
        return other + 1U < output.get_width() ? self(self, next, other + 1U) : next;
    };
    output.write(float4(float2(cell), 0.0F, 1.0F), uint2(ranked(ranked, 0U, 0U), 0U));
}

[[kernel]] void glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> input [[texture(1)]],
                            metal::texture2d<float, metal::access::read> atlas [[texture(2)]],
                            metal::texture2d<float, metal::access::read> means [[texture(3)]],
                            metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(5)]],
                            constant Glyph_tiles& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint2 pixels = uint2(output.get_width(), output.get_height());
    const uint2 scaled = position * uint2(means.get_width(), means.get_height());
    const uint2 cell = scaled / pixels;
    const uint field = seeded(parameters.seed);
    const int4 key = int4(int2(cell), 0, 0);
    const float4 gray = unit_draws(key, branch(field, 0U));
    const float3 mean = cell_color(means.read(cell));
    const float level = metal::saturate(metal::saturate(metal::dot(float3(parameters.luminance), mean)) + parameters.jitter * (gray.x - 0.5F));
    const uint2 glyph = uint2(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1U), 0U)).xy);
    const uint2 within = scaled % pixels * parameters.side / pixels;
    const float3 text = parameters.coloring == glyph_coloring_code_text       ? colors.read(uint2(0U, 0U)).rgb
                        : parameters.coloring == glyph_coloring_code_per_cell ? metal::mix(float3(gray.y), unit_draws(key, branch(field, 1U)).xyz, parameters.saturation)
                                                                              : mean;
    output.write(premultiply(float4(metal::mix(colors.read(uint2(1U, 0U)).rgb, text, atlas.read(glyph * parameters.side + within).a), input.read(position).a), Alpha_association::stored), position);
}
