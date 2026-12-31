#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"

#include "controls.h"
#include "halftones.h"
#include "paper.h"
#include "processes.h"

// --- [VALUES] --------------------------------------------------------------------------

constant bool grain_upright [[function_constant(imaging_screen_constant_upright)]];
constant uint exposure [[function_constant(imaging_plate_constant_exposure)]];

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto exposed_place(const device imaging_print_process& process, const uint index, const float2 sheet) -> float2 {
    const device imaging_print_press& press = print_plates(process)[index].press;
    const float2 away = exposure == uint(imaging_plate_exposure_ghost)   ? float2(press.ghost_offset)
                        : exposure == uint(imaging_plate_exposure_track) ? float2(0.0F, press.feed.circumference)
                                                                         : float2(0.0F);
    return plate_place(process, index, sheet + away);
}

template <typename Edge>
inline auto smeared(const device imaging_print_process& process, const uint index, const float2 sheet, const Edge edge) -> float {
    constexpr uint most = 8U;
    const float2 slur(print_plates(process)[index].press.slur);
    const Steps<most> taps(exposure == uint(imaging_plate_exposure_own) ? 1.0F + metal::ceil(metal::length(slur) / process.texel_size) : 1.0F);
    const float2 step = slur / float(metal::max(taps.count, 2U) - 1U);
    return fold(taps, INFINITY, [&](const uint tap, const float held) { return metal::min(held, edge(exposed_place(process, index, sheet - float(tap) * step))); });
}

template <typename Source>
inline auto filter_grain_axis(const Source source, const uint2 position, const imaging_screen_grain grain) -> float2 {
    constexpr float support = 3.0F;
    const float2 heading = bearing(grain.angle);
    const float long_variance = grain.elongation * grain.elongation;
    const float upright = metal::dot(heading * heading, float2(1.0F, long_variance));
    const float shear = (long_variance - 1.0F) * heading.x * heading.y / upright;
    const float2 scale = 0.5F * grain.dot * float2(1.0F, grain.spacing);
    const float2 sigmas = grain_upright ? scale * metal::sqrt(upright) : scale * grain.elongation / metal::sqrt(upright);
    const uint reach = Steps<imaging_screen_tile_side / 2U - 1U>(metal::ceil(support * sigmas.y)).count;
    const float4 sums = fold(Steps<imaging_screen_tile_side - 1U>(2U * reach + 1U), float4(0.0F), [&](const uint tap, const float4 held) {
        const float along = float(int(tap) - int(reach));
        const float across = grain_upright ? along * shear : along;
        const float low = metal::floor(across);
        const int2 at = int2(position) + int2(int(low), grain_upright ? int(along) : 0);
        const float2 level = source(at, across - low);
        const float2 weight(gaussian_weight(along * along, sigmas.x), gaussian_weight(along * along, sigmas.y));
        return held + float4(weight * level, weight);
    });
    return sums.xy / sums.zw;
}

inline auto rocked(const imaging_screen_grain grain, const uint2 position) -> float {
    constexpr uint headings = 3U;
    constexpr uint waves = 3U;
    constexpr float straying = 0.17F;
    constexpr float turning = 0.07F;
    const float narrow = 0.5F * grain.dot;
    const float deviation = metal::sqrt((1.0F + 1.0F / (grain.spacing * grain.spacing)) / (12.0F * 4.0F * M_PI_F * grain.elongation)) / narrow;
    const float level = fold(Steps<headings * waves>(), 0.0F, [&](const uint index, const float held) {
        const float beside = float(index % waves) - 1.0F;
        const float2 along = bearing(grain.headings[index / waves] + turning * beside);
        const float2 turns = metal::rint(float2(-along.y, along.x) * (float(imaging_screen_tile_side) / (grain.row * grain.dot * (1.0F + straying * beside))));
        const float2 place = graphics::shading::sample_position(position) / float(imaging_screen_tile_side);
        return held + metal::cospi(2.0F * (metal::dot(turns, place) + unit_draws(int4(int(index), 0, 1, 0), grain.seed).x));
    });
    return grain.rocking * deviation * metal::sqrt(2.0F / float(headings * waves)) * level;
}

inline auto share_under(const shading_texture_table sorted, const float level) -> float {
    constexpr uint side = imaging_screen_tile_side;
    const uint twice = fold(Steps<side>(), 0U, [&](const uint row, const uint held) {
        const uint2 range = order_range([&](const uint column) { return sorted.read(uint2(column, row)).x; }, level);
        return held + range.x + range.y;
    });
    return 0.5F * float(twice) / float(side * side);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [THRESHOLD_SCREENS]

[[kernel]] void imaging_screen_order(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant imaging_print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 cell = graphics::shading::sample_position(position) * float(screen.lattice.columns) / float2(texture_extent(output));
    const imaging_print_screen held = screen;
    const auto order = marks_order<1U>(held, cell, picture, [](const int2 mark) { return Screen_name{mark}; }, [&](const float2) { return held.mark; }, 0.0F);
    output.write(float4(order[0]), position);
}

[[kernel]] void imaging_grain_spread(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> held [[texture(1)]], constant imaging_print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const imaging_screen_grain grain = screen.grain;
    const bool empty = metal::is_null_texture(held);
    const auto read = [&](const int2 at) {
        const int2 place = at & (int(imaging_screen_tile_side) - 1);
        return empty ? unit_draws(int4(place, 0, 0), grain.seed).xy : held.read(uint2(place)).xy;
    };
    const auto level = [&](const int2 at, const float share) { return grain_upright ? metal::mix(read(at), read(at + int2(1, 0)), share) : read(at); };
    const float2 spread = filter_grain_axis(level, position, grain);
    const float rows = grain_upright && grain.rocking > 0.0F && grain.row > 0.0F ? rocked(grain, position) : 0.0F;
    output.write(grain_upright ? float4(spread.x - spread.y + rows) : float4(spread, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_screen_thresholds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> orders [[texture(1)]],
    metal::texture2d<float, metal::access::read> sorted [[texture(2)]]) {
    const uint2 position = grid_position();
    output.write(float4(share_under(sorted, orders.read(position % texture_extent(orders)).x)), position);
}

[[kernel]] void imaging_screen_starts(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> sorted [[texture(1)]]) {
    constexpr uint halvings = 20U;
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(sorted);
    const float share = (float(position.y % uint(imaging_screen_tile_side)) + 0.5F) / float(imaging_screen_tile_side);
    const float2 ends = fold(Steps<imaging_screen_tile_side>(extent.y), float2(INFINITY, -INFINITY), [&](const uint row, const float2 held) {
        return float2(metal::min(held.x, sorted.read(uint2(0U, row)).x), metal::max(held.y, sorted.read(uint2(extent.x - 1U, row)).x));
    });
    const auto found = bisected<halvings>(Bisection<float>{ends.x, ends.y}, [&](const float level) { return share_under(sorted, level) < share; });
    output.write(float4(found.after), position);
}

// --- [PLATES]

[[kernel]] void imaging_plate_screens(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(2)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(3)]],
    metal::texture2d<float, metal::access::read> places [[texture(4)]],
    shading_texture_table mark [[texture(5)]],
    const metal::array<shading_texture_table, 4 * imaging_screen_tile_fields> guides [[texture(6)]],
    const device uchar* const printing [[buffer(0)]],
    const device uchar* fields [[buffer(1)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint3 position = grid_index();
    const float texel = process.texel_size;
    const float2 sheet = printed_place(process, places, position.xy, texture_extent(output));
    const auto edge = [&](const uint index, const uint lane, const float2 point) {
        const auto toned = [&](const float2 at) { return separations.sample(zero_linear, picture_place(process, at), position.z)[lane]; };
        return Plate_fields{process, fields}.edge(index, point, texel, toned, thresholds, mark, bends, guides);
    };
    const auto exposed = [&](const uint index, const uint lane) { return smeared(process, index, sheet, [&](const float2 point) { return edge(index, lane, point); }); };
    output.write(plate_lanes(process, position.z, 0.5F, exposed), position.xy, position.z);
}

[[kernel]] void imaging_raster_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> raster [[texture(1)]],
    metal::texture2d<float, metal::access::read> places [[texture(2)]],
    constant imaging_print_raster& settings [[buffer(0)]],
    const device uchar* const printing [[buffer(1)]],
    constant uint& group [[buffer(2)]]) {
    const device imaging_print_process& process = print_process(printing);
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const float2 sheet = printed_place(process, places, position, texture_extent(output));
    const float2 pitch = raster_pitch(settings);
    const float2 span = texel / pitch;
    const float resolved = screen_resolved(metal::min(span.x, span.y));
    const auto edges = [&](const float2 point) { return marks_edge(settings, point, texture_extent(raster), [&](const uint2 at) { return raster.read(at); }) / texel; };
    const float2 first = float2(uint2(settings.origin.x, settings.origin.y));
    const auto mean = [&](const float2 point) {
        return 0.5F - area_average(raster, point / pitch - first, metal::select(float2(1.0F), metal::min(span, float(imaging_print_limit_footprint)), span > 1.0F));
    };
    const auto marked = [&](const uint index, const uint lane) {
        return smeared(process, index, sheet, [&](const float2 place) {
            const float2 point = place - float2(process.place) + 0.5F * float2(process.size);
            return metal::mix(resolved < 1.0F ? mean(point) : float4(0.0F), resolved > 0.0F ? edges(point) : float4(0.0F), resolved)[lane];
        });
    };
    output.write(plate_lanes(process, group, 0.5F, marked), position);
}
