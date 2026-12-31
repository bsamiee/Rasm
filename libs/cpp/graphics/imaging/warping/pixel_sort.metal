#include <metal_stdlib>

#include "graphics/imaging/analysis/sorting.h"
#include "graphics/imaging/color/measures.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#include "pixel_sort.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint sort_path [[function_constant(imaging_sort_constant_path)]];

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto taken_part(const shading_texture_table mask, const float2 share) -> bool { return metal::is_null_texture(mask) || coverage_read(mask, share) > 0.5F; }

static inline auto sort_level(const Spans spans, const metal::texture2d<float, metal::access::read> scene, const uint2 pixel, const float moved) -> float {
    return spans.level(display_decoded(scene.read(pixel), spans.record.encoding), moved);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [FRAMES]

[[kernel]] void imaging_sort_headings(metal::texture2d<float, metal::access::write> headings [[texture(0)]],
    metal::texture2d<float> motion [[texture(1)]],
    metal::texture2d<float, metal::access::read> previous [[texture(2)]],
    constant shading_motion_field& path [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const auto field = graphics::shading::Motion_reader::over(motion, path, float2(frame.width, frame.height));
    const float2 seen = 0.25F * fold(Steps<4U>(), float2(0.0F), [&](const uint tap, const float2 held) {
        const graphics::shading::Motion there = field.velocity((float2(position) + 0.25F + 0.5F * float2(uint2(tap & 1U, tap >> 1U))) * float(imaging_sort_heading_cell));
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
    constant imaging_spans& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]],
    constant shading_motion_field& path [[buffer(2)]]) {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(scene);
    const float2 extent = float2(size);
    const float2 center = graphics::shading::sample_position(position);
    const auto lines = Lines::over(parameters.angle, size, frame.upright != 0U, uint2(frame.origin.x, frame.origin.y));
    const auto spans = Spans::of(parameters, false);
    const float level = sort_level(spans, scene, position, frame.follows != 0U ? 0.0F : spans.shift(lines.counted(lines.place(int2(position))).y));
    const auto carried = [&] {
        const graphics::shading::Motion moved = graphics::shading::Motion_reader::over(motion, path, extent).velocity(center);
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
    constant imaging_spans& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(scene);
    const int2 at = int2(position) + int2(0, int(frame.first));
    const auto lines = Lines::over(parameters.angle, extent, frame.upright != 0U, uint2(frame.origin.x, frame.origin.y));
    const auto spans = Spans::of(parameters, lines.reversed);
    const uint2 pixel = uint2(lines.pixel(at));
    const int2 own = lines.counted(at);
    const auto measured_there = [&] {
        const float level = sort_level(spans, scene, pixel, spans.shift(own.y));
        return float2(level, float(spans.holds(level) && taken_part(mask, graphics::shading::sample_position(pixel) / float2(extent))));
    };
    const float4 key = spans.key(metal::is_null_texture(levels) ? measured_there() : levels.read(pixel).xy);
    const bool starts = at.x > 0 && (own.y != lines.counted(at - int2(1, 0)).y || spans.starts(own));
    keys.write(float4(key.x, key.y != float(imaging_span_place_outside) && starts ? float(imaging_span_place_start) : key.y, key.z, float(at.x)), position);
}

// --- [MOVES]

[[kernel]] void imaging_sort_moves(metal::texture2d<float, metal::access::write> moves [[texture(0)]],
    metal::texture2d<float, metal::access::write> output [[texture(1)]],
    metal::texture2d<float, metal::access::read> scene [[texture(2)]],
    metal::texture2d<float, metal::access::read> found [[texture(3)]],
    metal::texture2d<float> headings [[texture(4)]],
    metal::texture2d<float, metal::access::read> shares [[texture(5)]],
    constant imaging_spans& parameters [[buffer(0)]],
    constant imaging_sort_frame& frame [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(scene);
    const int2 at = int2(position) + int2(0, int(frame.first));
    const auto lines = Lines::over(parameters.angle, extent, frame.upright != 0U, uint2(frame.origin.x, frame.origin.y));
    const uint2 pixel = sort_path == imaging_sort_path_lines ? uint2(lines.pixel(at)) : position;
    const float2 center = graphics::shading::sample_position(pixel);
    const auto walked = [&] {
        const auto spans = Spans::of(parameters, false);
        const auto ordered = [&](const float2 place) {
            const float2 level = graphics::shading::inside_extent(place, extent) ? found.read(uint2(place)).xy : float2(0.0F);
            return spans.order(level.x, level.y > 0.5F);
        };
        const auto heading = [&](const float2 place) {
            const float2 way = headings.sample(edge_linear, place / float(imaging_sort_heading_cell)).xy;
            return graphics::shading::Motion{way, metal::length(way), 0.0F};
        };
        return spans.walked(center, ordered, heading);
    };
    const auto taken = [&]() -> float2 {
        switch (static_cast<imaging_sort_path>(sort_path)) {
        case imaging_sort_path_lines:
            return float2(lines.pixel(int2(int(found.read(position).w), at.y)) - int2(pixel));
        case imaging_sort_path_field:
            return walked();
        case imaging_sort_path_held:
            return found.read(position).xy;
        }
    };
    const float2 way = taken();
    const auto shown = [&] {
        const float2 part = way * parameters.share * (metal::is_null_texture(shares) ? 1.0F : coverage_read(shares, center / float2(extent)));
        return metal::all(part == metal::rint(part)) ? clamped(scene, int2(pixel) + int2(part)) : bilinear(scene, center + part);
    };
    write_bound(moves, float4(way, 0.0F, 1.0F), pixel);
    metal::is_null_texture(output) ? void() : output.write(shown(), pixel);
}
