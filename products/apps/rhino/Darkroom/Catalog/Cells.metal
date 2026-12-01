#include <Blend.h>
#include <Fields.h>
#include <Hash.h>
#include <Noise.h>
#include <ShaderTypes.h>

#include "Cells.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CELLS]

inline auto cell_edge(const uint index, const uint pixels, const uint cells) -> float {
    const uint scaled = index * pixels;
    return float(scaled / cells) + float(scaled % cells) / float(cells);
}

inline auto cell_color(const float4 mean) -> float3 { return mean.a > 0.0f ? mean.rgb / mean.a : float3(0.0f); }

// --- [HALFTONES]

inline auto halftone_levels(const SeparationCode separation, const float3 color, const float3 luminance) -> float4 {
    const float3 saturated = metal::saturate(color);
    const float most = metal::max3(saturated.r, saturated.g, saturated.b);
    switch (separation) {
    case SeparationCodeMono:
        return float4(0.0f, 0.0f, 0.0f, 1.0f - metal::saturate(metal::dot(luminance, color)));
    case SeparationCodeProcess:
        return most > 0.0f ? float4(1.0f - saturated / most, 1.0f - most) : float4(0.0f, 0.0f, 0.0f, 1.0f);
    }
}

inline auto halftone_crossed(const packed_float3x2 screen) -> packed_float3x2 { return packed_float3x2{{screen.Rows[1], packed_float2(-float2(screen.Rows[0])), screen.Rows[2]}}; }

inline auto halftone_clear(const HalftonePlates parameters, const float2 point, const float level, const packed_float3x2 screen) -> float {
    return level <= 0.0f ? 1.0f
                         : (1.0f - spot_coverage(parameters.Spot, point, level, screen, 0.0f))
                               * (parameters.CrossOnset < 1.0f ? 1.0f - spot_coverage(parameters.Spot, point, level, halftone_crossed(screen), parameters.CrossOnset) : 1.0f);
}

inline auto halftone_plate(const HalftonePlates parameters, const float2 point, const float level, const packed_float3x2 screen, const float3 absorbance) -> float3 {
    return 1.0f - (1.0f - halftone_clear(parameters, point, level, screen)) * absorbance;
}

// --- [GLYPHS]

inline auto glyph_tint(const GlyphColoringCode coloring, const float3 text, const float3 mean, const float gray, const float3 tint, const float saturation) -> float3 {
    switch (coloring) {
    case GlyphColoringCodeInput:
        return mean;
    case GlyphColoringCodeText:
        return text;
    case GlyphColoringCodePerCell:
        return metal::mix(float3(gray), tint, saturation);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[[kernel]] void
cell_means(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> input [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint2 pixels = uint2(input.get_width(), input.get_height());
    const uint2 cells = uint2(output.get_width(), output.get_height());
    const float2 low = float2(cell_edge(position.x, pixels.x, cells.x), cell_edge(position.y, pixels.y, cells.y));
    const float2 high = float2(cell_edge(position.x + 1u, pixels.x, cells.x), cell_edge(position.y + 1u, pixels.y, cells.y));
    float4 sum = float4(0.0f);
    for (uint y = uint(low.y); y < uint(metal::ceil(high.y)); ++y) {
        for (uint x = uint(low.x); x < uint(metal::ceil(high.x)); ++x) {
            const float4 straight = unassociated(input.read(uint2(x, y)));
            const float2 overlap = metal::min(float2(x, y) + 1.0f, high) - metal::max(float2(x, y), low);
            sum += float4(straight.rgb * straight.a, straight.a) * (overlap.x * overlap.y);
        }
    }
    output.write(sum / ((high.x - low.x) * (high.y - low.y)), position);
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
                             constant MosaicSites& parameters [[buffer(0)]],
                             const uint2 position [[thread_position_in_grid]]) {
    const float2 pixels = float2(output.get_width(), output.get_height());
    const float4 site = basis_sample(parameters.Cells, float4((float2(position) + 0.5f - pixels / 2.0f) / parameters.Pitch, 0.0f, 0.0f), seeded(parameters.Seed)).Site;
    const int2 source = metal::clamp(int2(metal::floor(site.xy * parameters.Pitch + pixels / 2.0f)), int2(0), int2(pixels) - 1);
    output.write(associated(float4(unassociated(input.read(uint2(source))).rgb, input.read(position).a)), position);
}

[[kernel]] void halftone_plates(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                                metal::texture2d<float, metal::access::read> input [[texture(1)]],
                                metal::texture2d<float, metal::access::read> inks [[texture(2)]],
                                constant HalftonePlates& parameters [[buffer(0)]],
                                const uint2 position [[thread_position_in_grid]]) {
    const float4 color = unassociated(input.read(position));
    const float2 point = float2(position) + 0.5f - float2(output.get_width(), output.get_height()) / 2.0f;
    const float4 levels = halftone_levels(parameters.Separation, color.rgb, float3(parameters.Luminance));
    const float3 transmitted =
        halftone_plate(parameters, point, levels.x, parameters.Cyan, float3(1.0f, 0.0f, 0.0f)) * halftone_plate(parameters, point, levels.y, parameters.Magenta, float3(0.0f, 1.0f, 0.0f))
        * halftone_plate(parameters, point, levels.z, parameters.Yellow, float3(0.0f, 0.0f, 1.0f)) * halftone_plate(parameters, point, levels.w, parameters.Key, 1.0f - inks.read(uint2(0u, 0u)).rgb);
    output.write(associated(float4((inks.get_width() > 1u ? inks.read(uint2(1u, 0u)).rgb : color.rgb) * transmitted, color.a)), position);
}

[[kernel]] void
glyph_ranks(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> means [[texture(1)]], const uint2 position [[thread_position_in_grid]]) {
    const uint columns = means.get_width();
    const float ink = means.read(uint2(position.x % columns, position.x / columns)).a;
    uint rank = 0u;
    for (uint other = 0u; other < output.get_width(); ++other) {
        const float held = means.read(uint2(other % columns, other / columns)).a;
        rank += held < ink || (held == ink && other < position.x) ? 1u : 0u;
    }
    output.write(float4(float(position.x), 0.0f, 0.0f, 1.0f), uint2(rank, 0u));
}

[[kernel]] void glyph_tiles(metal::texture2d<float, metal::access::write> output [[texture(0)]],
                            metal::texture2d<float, metal::access::read> input [[texture(1)]],
                            metal::texture2d<float, metal::access::read> atlas [[texture(2)]],
                            metal::texture2d<float, metal::access::read> means [[texture(3)]],
                            metal::texture2d<float, metal::access::read> ranks [[texture(4)]],
                            metal::texture2d<float, metal::access::read> colors [[texture(5)]],
                            constant GlyphTiles& parameters [[buffer(0)]],
                            const uint2 position [[thread_position_in_grid]]) {
    const uint2 pixels = uint2(output.get_width(), output.get_height());
    const uint2 scaled = position * uint2(means.get_width(), means.get_height());
    const uint2 cell = scaled / pixels;
    const uint field = seeded(parameters.Seed);
    const float4 gray = uniforms(int4(int2(cell), 0, 0), branch(field, 0u));
    const float3 mean = cell_color(means.read(cell));
    const float level = metal::saturate(metal::saturate(metal::dot(float3(parameters.Luminance), mean)) + parameters.Jitter * (gray.x - 0.5f));
    const uint glyph = uint(ranks.read(uint2(metal::min(uint(level * float(ranks.get_width())), ranks.get_width() - 1u), 0u)).x);
    const uint side = atlas.get_width() / parameters.Columns;
    const uint2 within = scaled % pixels * side / pixels;
    const float3 text = glyph_tint(parameters.Coloring, colors.read(uint2(0u, 0u)).rgb, mean, gray.y, uniforms(int4(int2(cell), 0, 0), branch(field, 1u)).xyz, parameters.Saturation);
    output.write(
        associated(float4(metal::mix(colors.read(uint2(1u, 0u)).rgb, text, atlas.read(uint2(glyph % parameters.Columns, glyph / parameters.Columns) * side + within).a), input.read(position).a)),
        position);
}
