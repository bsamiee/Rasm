#include <metal_stdlib>

#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "pixel_sort.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto taken_part(const metal_table_texture mask, const float2 share) -> bool { return metal::is_null_texture(mask) || coverage_read(mask, share) > 0.5F; }

static inline auto sort_level(const sorting::Spans spans, const metal::texture2d<float, metal::access::read> scene, const uint2 pixel, const float moved) -> float {
    return spans.level(display_decoded(scene.read(pixel), spans.record.encoding), moved);
}

static inline auto pixel_moved(const metal::texture2d<float, metal::access::write> moves,
    const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::read> scene,
    const metal_table_texture shares,
    const float share,
    const uint2 pixel,
    const float2 way) -> void {
    const auto shown = [&] {
        const float2 center = shading::sample_position(pixel);
        const float2 part = way * share * (metal::is_null_texture(shares) ? 1.0F : coverage_read(shares, center / float2(texture_extent(scene))));
        const bool whole = metal::all(part == metal::rint(part));
        output.write(whole ? clamped(scene, int2(pixel) + int2(part)) : bilinear(scene, center + part, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp), pixel);
    };
    write_bound(moves, float4(way, 1.0F, 0.0F), pixel);
    metal::is_null_texture(output) ? void() : shown();
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FRAMES]

[[kernel]] void imaging_sort_headings(metal::texture2d<float, metal::access::write> headings [[texture(0)]],
    metal::texture2d<float> motion [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant motion_field& path [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 extent(uint2(frame.width, frame.height));
    const float2 cell = extent / float2(texture_extent(headings));
    const auto field = shading::Motion_reader::over(motion, path, extent);
    const float2 seen = 0.25F * fold(Steps<4U>(), float2(0.0F), [&](const uint tap, const float2 held) {
        const shading::Motion there = field.velocity((float2(position) + 0.25F + 0.5F * float2(uint2(tap & 1U, tap >> 1U))) * cell);
        const float2 way = metal::saturate(there.confidence) * safe_normalize(there.offset);
        return metal::dot(way, held) < 0.0F ? held - way : held + way;
    });
    const float2 before = read_or(previous, position, float4(0.0F)).xy;
    const float2 earlier = metal::dot(before, seen) < 0.0F ? -before : before;
    const float sure = metal::saturate(metal::length(seen));
    const float kept = frame.kept * metal::saturate(metal::length(before));
    headings.write(float4(metal::mix(earlier, metal::mix(seen, earlier, kept), sure), 0.0F, 0.0F), position);
}

[[kernel]] void imaging_sort_levels(metal::texture2d<float, metal::access::write> levels [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2)]],
    metal::texture2d<float> previous [[texture(3)]],
    metal::texture2d<float> motion [[texture(4)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]],
    constant motion_field& path [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(scene);
    const float2 extent(size);
    const float2 center = shading::sample_position(position);
    const auto lines = sorting::Lines::over(parameters.angle, size, frame.upright != 0U);
    const auto spans = sorting::Spans::of(parameters, false);
    const float level = sort_level(spans, scene, position, frame.follows != 0U ? 0.0F : spans.shift(lines.line(lines.place(int2(position)))));
    const auto carried = [&] {
        const shading::Motion moved = shading::Motion_reader::over(motion, path, extent).velocity(center);
        return previous.sample(edge_linear, center - frame.interval * moved.confidence * moved.offset).xy;
    };
    const float2 before = metal::is_null_texture(previous) ? float2(0.0F) : carried();
    const bool seen = !metal::isnan(level) && taken_part(mask, center / extent);
    const bool turned = circular(spans.record.measure);
    const auto eased = [&] {
        const float kept = metal::is_null_texture(previous) ? 0.0F : frame.kept;
        const float apart = before.x - level;
        const float stood = level + kept * metal::saturate(before.y) * (turned ? apart - metal::rint(apart) : apart);
        const float held = float(spans.holds(level, before.y > 0.5F ? spans.record.margin : 0.0F));
        return float2(turned ? metal::fract(stood) : stood, metal::mix(held, before.y, kept));
    };
    levels.write(float4(seen ? eased() : float2(0.0F), 0.0F, 0.0F), position);
}

// --- [LINES]

[[kernel]] void imaging_sort_keys(metal::texture2d<float, metal::access::write> keys [[texture(0)]],
    metal::texture2d<float, metal::access::read> levels [[texture(1)]],
    metal::texture2d<float, metal::access::read> scene [[texture(2)]],
    metal::texture2d<float, metal::access::read> mask [[texture(3)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(scene);
    const int2 at = int2(position) + int2(0, int(frame.first));
    const auto lines = sorting::Lines::over(parameters.angle, extent, frame.upright != 0U);
    const auto spans = sorting::Spans::of(parameters, lines.reversed);
    const uint2 pixel = uint2(lines.pixel(at));
    const int line = lines.line(at);
    const auto measured_there = [&] {
        const float level = sort_level(spans, scene, pixel, spans.shift(line));
        return spans.key(level, spans.holds(level) && taken_part(mask, shading::sample_position(pixel) / float2(extent)));
    };
    const auto stored = [&] {
        const float2 level = levels.read(pixel).xy;
        return spans.key(level.x, level.y > 0.5F);
    };
    const float4 key = metal::is_null_texture(levels) ? measured_there() : stored();
    const bool starts = at.x > 0 && (line != lines.line(at - int2(1, 0)) || spans.starts(int2(at.x, line)));
    keys.write(float4(key.x, key.y != float(span_place_outside) && starts ? float(span_place_start) : key.y, key.z, float(at.x)), position);
}

[[kernel]] void imaging_sort_lines(metal::texture2d<float, metal::access::write> moves [[texture(0)]],
    metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<float, metal::access::read> scene [[texture(2)]],
    metal::texture2d<float, metal::access::read> sorted [[texture(3)]],
    metal::texture2d<float, metal::access::read> shares [[texture(4)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const int2 at = int2(position) + int2(0, int(frame.first));
    const auto lines = sorting::Lines::over(parameters.angle, texture_extent(scene), frame.upright != 0U);
    const int2 pixel = lines.pixel(at);
    const int2 from = lines.pixel(int2(int(sorted.read(position).w), at.y));
    pixel_moved(moves, output, scene, shares, parameters.share, uint2(pixel), float2(from - pixel));
}

// --- [FIELDS]

[[kernel]] void imaging_sort_walk(metal::texture2d<float, metal::access::write> moves [[texture(0)]],
    metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<float, metal::access::read> scene [[texture(2)]],
    metal::texture2d<float, metal::access::read> levels [[texture(3)]],
    metal::texture2d<float> headings [[texture(4)]],
    metal::texture2d<float, metal::access::read> shares [[texture(5)]],
    constant Spans_parameters& parameters [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(scene);
    const auto spans = sorting::Spans::of(parameters, false);
    const auto ordered = [&](const float2 at) {
        const float2 level = shading::inside_extent(at, extent) ? levels.read(uint2(at)).xy : float2(0.0F);
        return spans.order(level.x, level.y > 0.5F);
    };
    const auto heading = [&](const float2 at) {
        const float2 way = headings.sample(smooth, at / float2(extent)).xy;
        return shading::Motion{way, metal::length(way), 0.0F};
    };
    pixel_moved(moves, output, scene, shares, parameters.share, position, spans.walked(shading::sample_position(position), sort_walk_taps, ordered, heading));
}

// --- [MOVES]

[[kernel]] void imaging_sorted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> moves [[texture(2)]],
    metal::texture2d<float, metal::access::read> shares [[texture(3)]],
    constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    pixel_moved({}, output, scene, shares, parameters.share, position, moves.read(position).xy);
}
