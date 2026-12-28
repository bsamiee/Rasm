#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "halftones.h"
#include "processes.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint exposure [[function_constant(plate_constant_exposure)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Grain_filter_axes {
    float2 row;
    float2 column;
    float shear;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto grain_filter_axes(const Screen_grain grain) -> Grain_filter_axes {
    const float2 heading = bearing(grain.angle);
    const float long_variance = grain.elongation * grain.elongation;
    const float upright = metal::dot(heading * heading, float2(1.0F, long_variance));
    const float mixed = (long_variance - 1.0F) * heading.x * heading.y;
    const float2 sigmas = 0.5F * grain.dot * float2(1.0F, grain.spacing);
    return {sigmas * grain.elongation / metal::sqrt(upright), sigmas * metal::sqrt(upright), mixed / upright};
}

inline auto exposed_place(const device Print_process& process, const uint index, const float2 sheet) -> float2 {
    const device Print_press& press = print_plates(process)[index].press;
    const float2 away = exposure == uint(plate_exposure_ghost) ? float2(press.ghost_offset) : exposure == uint(plate_exposure_track) ? float2(0.0F, press.feed.circumference) : float2(0.0F);
    return plate_place(process, index, sheet + away);
}

template <typename Source>
inline auto filter_grain_axis(const Source source, const uint2 position, const float2 step, const float2 sigmas) -> float2 {
    constexpr float support = 3.0F;
    const uint reach = Steps<screen_tile_side / 2U - 1U>(metal::ceil(support * sigmas.y)).count;
    const float4 sums = fold(Steps<screen_tile_side - 1U>(2U * reach + 1U), float4(0.0F), [&](const uint tap, const float4 held) {
        const float along = float(int(tap) - int(reach));
        const float across = along * step.x;
        const float low = metal::floor(across);
        const int2 at = int2(position) + int2(int(low), int(along * step.y));
        const float2 level = metal::mix(source(at), source(at + int2(1, 0)), across - low);
        const float2 weight(gaussian_weight(along * along, sigmas.x), gaussian_weight(along * along, sigmas.y));
        return held + float4(weight * level, weight);
    });
    return sums.xy / sums.zw;
}

template <typename Source>
inline auto wrapped(const Source source, const int2 at) -> float4 {
    const int2 extent = int2(texture_extent(source));
    return source.read(uint2((at + extent) % extent));
}

template <typename Source>
inline auto rank_in_row(const Source orders, const uint2 position, const float level) -> uint {
    return fold(Steps<screen_tile_side>(texture_extent(orders).x), 0U, [&](const uint column, const uint held) {
        const float other = orders.read(uint2(column, position.y)).x;
        return held + uint(other < level || (other == level && column < position.x));
    });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [THRESHOLD_SCREENS]

[[kernel]] void imaging_screen_order(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 cell = shading::sample_position(position) * float(screen.lattice.columns) / float2(texture_extent(output));
    const auto pictured = [&](const float2 at) {
        const float2 place = at / float2(screen.mark.size) + 0.5F;
        const bool inside = metal::all(place >= 0.0F && place <= 1.0F);
        return inside ? luminance(sampled(picture, place * float2(texture_extent(picture)), {metal_sampling_code_linear, 1, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}))
                      : 1.0F + metal::length(at);
    };
    const float order = metal::is_null_texture(picture) ? marks_order(screen, cell, [&](const float2 at) { return mark_growth(screen.mark, at); }) : marks_order(screen, cell, pictured);
    output.write(float4(order), position);
}

[[kernel]] void imaging_grain_rows(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> thresholds [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Grain_filter_axes passes = grain_filter_axes(screen.grain);
    const auto threshold = [&](const int2 at) { return wrapped(thresholds, at).xx; };
    const float2 spread = metal::is_null_texture(thresholds) ? unit_draws(int4(int2(position), 0, 0), screen.grain.seed).xy : filter_grain_axis(threshold, position, float2(1.0F, 0.0F), passes.row);
    output.write(float4(spread, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_grain_order(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> rows [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Grain_filter_axes passes = grain_filter_axes(screen.grain);
    const float2 spread = filter_grain_axis([&](const int2 at) { return wrapped(rows, at).xy; }, position, float2(passes.shear, 1.0F), passes.column);
    output.write(float4(spread.x - spread.y), position);
}

[[kernel]] void imaging_order_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> orders [[texture(1)]]) {
    const uint2 position = grid_position();
    const float level = orders.read(position).x;
    output.write(float4(level), uint2(rank_in_row(orders, position, level), position.y));
}

[[kernel]] void imaging_screen_thresholds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> orders [[texture(1)]],
    metal::texture2d<float, metal::access::read> sorted [[texture(2)]]) {
    constexpr uint halvings = 8U;
    static_assert(1U << halvings == uint(screen_tile_side));
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(orders);
    const float level = orders.read(position % extent).x;
    const auto below = [&](const uint row, const bool with_equals) {
        return fold(Steps<halvings + 1U>(), 0U, [&](const uint halving, const uint found) {
            const uint next = found + (uint(screen_tile_side) >> halving);
            const float other = next <= extent.x ? sorted.read(uint2(next - 1U, row)).x : INFINITY;
            return other < level || (with_equals && other == level) ? next : found;
        });
    };
    const uint twice = fold(Steps<screen_tile_side>(extent.y), 0U, [&](const uint row, const uint held) { return held + below(row, false) + below(row, true); });
    output.write(float4(0.5F * float(twice) / float(extent.x * extent.y)), position);
}

// --- [PLATES]

[[kernel]] void imaging_plate_screens(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::sample> separations [[texture(1)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(2)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(3)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> stripes [[texture(4)]],
    metal::array<metal::texture2d<float, metal::access::read>, screen_tile_fields> waves [[texture(12)]],
    const device Print_process& process [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
    const uint3 position = grid_index();
    const float texel = process.texel_size;
    const float2 sheet = Sheet_window{float2(process.center), float2(texture_extent(output)) * texel}.place(position.xy, texel);
    const auto exposed = [&](const uint lane) {
        const uint index = 4U * position.z + lane;
        const auto toned = [&](const float2 at) { return separations.sample(smooth, picture_place(process, at), position.z)[lane]; };
        const auto printed = [&] {
            const device Print_plate& plate = print_plates(process)[index];
            const float2 point = exposed_place(process, index, sheet);
            const float2 pictured = point - float2(process.place);
            const Screen_bend bend = screen_bend(bends, float2(process.size), pictured);
            const Screen_bend followed{bend.shift, bend.rates, screen_rows(plate.screen, stripes, waves, float2(process.size), pictured)};
            return exposed_edge(plate, thresholds, index, toned, point, texel, branch(seeded(process.screen), index), followed, process.separation.gain_compensation);
        };
        return index < metal::min(process.count, uint(plate_limit_count)) ? printed() : 0.5F;
    };
    output.write(float4(exposed(0U), exposed(1U), exposed(2U), exposed(3U)), position.xy, position.z);
}

[[kernel, required_threads_per_threadgroup(diffusion_tile_rows, 1, 1)]] void imaging_plate_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> separation [[texture(1)]],
    constant Plate_diffusion& settings [[buffer(0)]],
    const uint2 tile [[threadgroup_position_in_grid]],
    const uint lane [[thread_index_in_threadgroup]]) {
    struct Trace {
        float4 share;
        float4 printed;
    };

    struct Carry {
        Trace last;
        Trace second;
        float4 third;
    };

    constexpr uint steps = uint(diffusion_tile_span) + 2U * (uint(diffusion_tile_rows) - 1U);
    const uint2 extent = texture_extent(output);
    const float2 ratio = float2(texture_extent(separation)) / float2(extent);
    const int2 first = int2(grid_group(tile, uint2(diffusion_tile_rows, 1U)) * uint2(diffusion_tile_width, diffusion_tile_height));
    const int2 last = metal::min(first + int2(diffusion_tile_width, diffusion_tile_height), int2(extent));
    const float sizes = float(metal::max(settings.sizes, 1U));
    const auto down = [&](const float4 level) { return metal::select(float4(0.0F), metal::simd_shuffle_up(level, ushort(1)), lane > 0U); };
    fold(Steps<steps>(), Carry{}, [&](const uint step, const Carry carry) {
        const float4 owed = down(3.0F * carry.last.share + 5.0F * carry.second.share + carry.third) + 7.0F * carry.last.share;
        const float4 above = down(carry.second.printed);
        const int column = int(step) - 2 * int(lane);
        const auto placed = [&] {
            const int2 at = first + int2(column, int(lane)) - int(diffusion_tile_apron);
            const float4 tone = area_average(separation, (float2(at) + 0.5F) * ratio, metal::max(ratio, 1.0F));
            const float4 wanted = tone + owed;
            const float4 pull = settings.clustering * (0.5F * (carry.last.printed + above) - tone);
            const float4 drawn = settings.jitter > 0.0F ? settings.jitter * (unit_draws(int4(at + int2(settings.first_column, settings.first_row), 0, 0), settings.seed) - 0.5F) : float4(0.0F);
            const float4 printed = metal::saturate(metal::ceil((wanted + pull + drawn) * sizes - 0.5F) / sizes);
            each(Steps<1U>(uint(metal::all(at >= first && at < last))), [&](const uint) { output.write(metal::select(printed, tone, tone <= 0.0F || tone >= 1.0F), uint2(at)); });
            return Trace{(wanted - printed) / 16.0F, printed};
        };
        return Carry{column >= 0 && column < int(diffusion_tile_span) ? placed() : Trace{}, carry.last, carry.second.share};
    });
}

[[kernel]] void imaging_raster_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> raster [[texture(1)]],
    constant Print_raster& settings [[buffer(0)]],
    const device Print_process& process [[buffer(1)]],
    constant uint& group [[buffer(2)]]) {
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const float2 sheet = Sheet_window{float2(process.center), float2(texture_extent(output)) * texel}.place(position, texel);
    const float2 pitch = raster_pitch(settings);
    const float2 span = texel / pitch;
    const float resolved = screen_resolved(metal::min(span.x, span.y));
    const auto edges = [&](const float2 point) { return marks_edge(settings, point, texture_extent(raster), [&](const uint2 at) { return raster.read(at); }) / texel; };
    const auto mean = [&](const float2 point) { return 0.5F - area_average(raster, point / pitch, metal::select(float2(1.0F), metal::min(span, float(print_limit_footprint)), span > 1.0F)); };
    const auto marked = [&](const uint lane) {
        const uint index = 4U * group + lane;
        const auto laid = [&] {
            const float2 point = exposed_place(process, index, sheet) - float2(process.place) + 0.5F * float2(process.size);
            return metal::mix(resolved < 1.0F ? mean(point) : float4(0.0F), resolved > 0.0F ? edges(point) : float4(0.0F), resolved)[lane];
        };
        return index < metal::min(process.count, uint(plate_limit_count)) ? laid() : 0.5F;
    };
    output.write(float4(marked(0U), marked(1U), marked(2U), marked(3U)), position);
}
