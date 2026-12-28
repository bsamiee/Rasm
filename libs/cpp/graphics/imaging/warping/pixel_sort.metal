#include <metal_stdlib>

#include "graphics/imaging/analysis/sorting.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"
#include "pixel_sort.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [LINES]

[[kernel]] void imaging_sort_keys(metal::texture2d<float, metal::access::write> keys [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2)]],
    constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const int2 at = int2(position);
    const auto lines = sorting::Lines::over(parameters.angle, extent, texture_extent(keys));
    const auto spans = sorting::Spans::of(parameters, lines.reversed);
    const uint2 pixel = uint2(lines.pixel(at));
    const int line = lines.line(at);
    const float share = metal::is_null_texture(mask) ? 1.0F : coverage_read(mask, shading::sample_position(pixel) / float2(extent));
    const float4 key = share > 0.5F ? spans.key(display_decoded_premultiplied(picture.read(pixel), parameters.encoding), spans.shift(line)) : float4(0.0F);
    const bool starts = at.x > 0 && (line != lines.line(at - int2(1, 0)) || spans.starts(int2(at.x, line)));
    keys.write(float4(key.x, key.y != float(span_place_outside) && starts ? float(span_place_start) : key.y, key.z, float(at.x)), position);
}

// --- [MOVES]

[[kernel]] void imaging_sort_moves(
    metal::texture2d<float, metal::access::write> moves [[texture(0)]], metal::texture2d<float, metal::access::read> sorted [[texture(1)]], constant Spans_parameters& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto lines = sorting::Lines::over(parameters.angle, texture_extent(moves), texture_extent(sorted));
    const int2 at = lines.place(int2(position));
    const int2 from = lines.pixel(int2(int(sorted.read(uint2(at)).w), at.y));
    moves.write(float4(float2(from - int2(position)), 1.0F, 0.0F), position);
}

[[kernel]] void imaging_sort_walk(metal::texture2d<float, metal::access::write> moves [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> mask [[texture(2)]],
    metal::texture2d<float> motion [[texture(3)]],
    constant Spans_parameters& parameters [[buffer(0)]],
    constant motion_field& path [[buffer(1)]]) {
    struct Walk {
        float2 at;
        float2 heading;
        uint members;
        bool open;
    };

    constexpr uint half_taps = uint(sort_walk_taps) / 2U;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(picture);
    const float2 center = shading::sample_position(position);
    const auto spans = sorting::Spans::of(parameters, false);
    const auto field = shading::Motion_reader::over(motion, path, float2(extent));
    const float reach = parameters.length > 0U ? 0.5F * float(parameters.length) : float(half_taps);
    const float stride = metal::max(reach / float(half_taps), 1.0F);
    const Steps<half_taps - 1U> steps(reach / stride);
    const auto ordered = [&](const float2 at) {
        const auto measured = [&] { return spans.order(spans.key(display_decoded_premultiplied(picture.read(uint2(at)), parameters.encoding), 0.0F)); };
        const auto covered = [&] { return metal::is_null_texture(mask) || coverage_read(mask, at / float2(extent)) > 0.5F; };
        return shading::inside_extent(at, extent) && covered() ? measured() : sorting::absent;
    };
    const auto advanced = [&](const float2 at, const float2 before) {
        const auto headed = [&](const float2 point) {
            const float2 way = safe_normalize(field.velocity(point).offset);
            return metal::dot(way, before) < 0.0F ? -way : way;
        };
        const float2 heading = headed(at + 0.5F * stride * headed(at));
        return metal::float2x2(at + stride * heading, heading);
    };
    metal::array<uint, sort_walk_taps> orders;
    const uint own = ordered(center);
    orders[half_taps] = own;
    const float2 heading = safe_normalize(field.velocity(center).offset);
    const auto walked = [&](const int side) {
        return fold(
            steps,
            Walk{center, float(side) * heading, 0U, own != sorting::absent && metal::any(heading != 0.0F)},
            [&](const uint index, const Walk held) {
                const metal::float2x2 next = advanced(held.at, held.heading);
                const uint order = metal::any(next[1] != 0.0F) ? ordered(next[0]) : sorting::absent;
                orders[uint(int(half_taps) + side * (int(index) + 1))] = order;
                return Walk{next[0], next[1], held.members + uint(order != sorting::absent), order != sorting::absent};
            },
            [](const Walk held) { return held.open; })
            .members;
    };
    const uint behind = walked(-1);
    const uint ahead = walked(1);
    const auto moved = [&] {
        const int chosen = sorting::selected([&](const int index) { return orders[uint(index)]; }, int(half_taps - behind), behind + ahead + 1U, behind, own) - int(half_taps);
        const metal::float2x2 start(center, chosen < 0 ? -heading : heading);
        return fold(Steps<half_taps>(uint(metal::abs(chosen))), start, [&](const uint, const metal::float2x2 held) { return advanced(held[0], held[1]); })[0] - center;
    };
    moves.write(float4(behind + ahead > 0U ? moved() : float2(0.0F), 1.0F, 0.0F), position);
}

[[kernel]] void imaging_sorted(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::read> moves [[texture(2)]],
    constant metal_varying_parameters& share [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 center = shading::sample_position(position);
    const float2 way = varied(share, center / float2(texture_extent(output))) * moves.read(position).xy;
    const bool whole = metal::all(way == metal::rint(way));
    output.write(whole ? clamped(picture, int2(position) + int2(way)) : bilinear(picture, center + way, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp), position);
}
