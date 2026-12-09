#include "metal/shaders/procedural/cells.h"
#include "metal/shaders/shared/fields.h"
#include "metal/shaders/shared/hash.h"
#include "metal/shaders/shared/noise.h"
#include "metal/shaders/shared/shader_types.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

inline auto cell_color(const float4 mean) -> float3 { return mean.a > 0.0F ? mean.rgb / mean.a : float3(0.0F); }

// --- [HALFTONES]

inline auto halftone_levels(const Separation_code separation, const float3 color, const float3 luminance) -> float4 {
    const float3 saturated = metal::saturate(color);
    const float most = metal::max3(saturated.r, saturated.g, saturated.b);
    switch (separation) {
    case separation_code_mono:
        return float4(0.0F, 0.0F, 0.0F, 1.0F - metal::saturate(metal::dot(luminance, color)));
    case separation_code_process:
        return most > 0.0F ? float4(1.0F - saturated / most, 1.0F - most) : float4(0.0F, 0.0F, 0.0F, 1.0F);
    }
}

inline auto halftone_crossed(const rasm_metal_packed_float3x2 screen) -> rasm_metal_packed_float3x2 {
    return rasm_metal_packed_float3x2{{screen.rows[1], packed_float2(-float2(screen.rows[0])), screen.rows[2]}};
}

inline auto halftone_clear(const Halftone_plates parameters, const float2 point, const float level, const rasm_metal_packed_float3x2 screen) -> float {
    return level <= 0.0F ? 1.0F
                         : (1.0F - spot_coverage(parameters.spot, point, level, screen, 0.0F))
                               * (parameters.cross_onset < 1.0F ? 1.0F - spot_coverage(parameters.spot, point, level, halftone_crossed(screen), parameters.cross_onset) : 1.0F);
}

inline auto halftone_plate(const Halftone_plates parameters, const float2 point, const float level, const rasm_metal_packed_float3x2 screen, const float3 absorbance) -> float3 {
    return 1.0F - (1.0F - halftone_clear(parameters, point, level, screen)) * absorbance;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint2 pixels = uint2(input.get_width(), input.get_height());
    const uint2 cells = uint2(output.get_width(), output.get_height());
    const uint2 low = position * pixels;
    const uint2 high = low + pixels;
    const uint2 first = low / cells;
    const uint2 last = (high - 1U) / cells;
    const float2 inverse = 1.0F / float2(pixels);
    float4 sum = float4(0.0F);
    for (uint y = first.y; y <= last.y; ++y) {
        const uint down = metal::min((y + 1U) * cells.y, high.y) - metal::max(y * cells.y, low.y);
        float4 row = float4(0.0F);
        for (uint x = first.x; x <= last.x; ++x) {
            const float4 stored = input.read(uint2(x, y));
            const float3 weighted = stored.a > 0.0F && stored.a < 1.0F ? stored.rgb : stored.rgb * stored.a;
            const uint across = metal::min((x + 1U) * cells.x, high.x) - metal::max(x * cells.x, low.x);
            row += float4(weighted, stored.a) * (float(across) * inverse.x);
        }
        sum += row * (float(down) * inverse.y);
    }
    output.write(sum, position);
}

[[kernel]] void mosaic_cells(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> input [[texture(1)]],
                             metal::texture2d<float, metal::access::read> means [[texture(2)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const uint2 cell = position * uint2(means.get_width(), means.get_height()) / uint2(output.get_width(), output.get_height());
    output.write(associated(float4(cell_color(means.read(cell)), input.read(position).a)), position);
}

[[kernel]] void mosaic_sites(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                             metal::texture2d<float, metal::access::read> input [[texture(1)]],
                             constant Mosaic_sites& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 pixels = float2(output.get_width(), output.get_height());
    const float4 site = basis_sample(parameters.cells, float4((float2(position) + 0.5F - pixels / 2.0F) / parameters.pitch, 0.0F, 0.0F), seeded(parameters.seed)).site;
    const int2 source = metal::clamp(int2(metal::floor(site.xy * parameters.pitch + pixels / 2.0F)), int2(0), int2(pixels) - 1);
    output.write(associated(float4(unassociated(input.read(uint2(source))).rgb, input.read(position).a)), position);
}

[[kernel]] void halftone_plates(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                metal::texture2d<float, metal::access::read> inks [[texture(2)]],
                                constant Halftone_plates& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = unassociated(input.read(position));
    const float2 point = float2(position) + 0.5F - float2(output.get_width(), output.get_height()) / 2.0F;
    const float4 levels = halftone_levels(parameters.separation, color.rgb, float3(parameters.luminance));
    const float3 transmitted =
        halftone_plate(parameters, point, levels.x, parameters.cyan, float3(1.0F, 0.0F, 0.0F)) * halftone_plate(parameters, point, levels.y, parameters.magenta, float3(0.0F, 1.0F, 0.0F))
        * halftone_plate(parameters, point, levels.z, parameters.yellow, float3(0.0F, 0.0F, 1.0F)) * halftone_plate(parameters, point, levels.w, parameters.key, 1.0F - inks.read(uint2(0U, 0U)).rgb);
    output.write(associated(float4((inks.get_width() > 1U ? inks.read(uint2(1U, 0U)).rgb : color.rgb) * transmitted, color.a)), position);
}

[[kernel]] void
glyph_ranks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint columns = means.get_width();
    const float ink = means.read(uint2(position.x % columns, position.x / columns)).a;
    uint rank = 0U;
    for (uint other = 0U; other < output.get_width(); ++other) {
        const float held = means.read(uint2(other % columns, other / columns)).a;
        rank += (other < position.x ? held <= ink : held < ink) ? 1U : 0U;
    }
    output.write(float4(float(position.x), 0.0F, 0.0F, 1.0F), uint2(rank, 0U));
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
    const float4 gray = uniforms(key, branch(field, 0U));
    const float3 mean = cell_color(means.read(cell));
    const float level = metal::saturate(metal::saturate(metal::dot(float3(parameters.luminance), mean)) + parameters.jitter * (gray.x - 0.5F));
    const uint glyph = uint(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1U), 0U)).x);
    const uint side = atlas.get_width() / parameters.columns;
    const uint2 within = scaled % pixels * side / pixels;
    float3 text = mean;
    switch (parameters.coloring) {
    case glyph_coloring_code_input:
        break;
    case glyph_coloring_code_text:
        text = colors.read(uint2(0U, 0U)).rgb;
        break;
    case glyph_coloring_code_per_cell:
        text = metal::mix(float3(gray.y), uniforms(key, branch(field, 1U)).xyz, parameters.saturation);
        break;
    }
    output.write(
        associated(float4(metal::mix(colors.read(uint2(1U, 0U)).rgb, text, atlas.read(uint2(glyph % parameters.columns, glyph / parameters.columns) * side + within).a), input.read(position).a)),
        position);
}
