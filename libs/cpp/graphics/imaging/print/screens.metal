#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "screens.h"
#include "spot_colors.h"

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

[[kernel]] void screen_order(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> picture [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 cell = shading::sample_position(position) * float(screen.lattice.columns) / float2(texture_extent(output));
    const auto pictured = [&](const float2 at) {
        const float2 place = at / float2(screen.mark.size) + 0.5F;
        const bool inside = metal::all(place >= 0.0F && place <= 1.0F);
        return inside ? straight_luma(sampled(picture, place * float2(texture_extent(picture)), {metal_sampling_code_linear, 1, metal_wrap_mode_code_clamp, metal_wrap_mode_code_clamp}))
                      : 1.0F + metal::length(at);
    };
    const float order = metal::is_null_texture(picture) ? marks_order(screen, cell, [&](const float2 at) { return mark_growth(screen.mark, at); }) : marks_order(screen, cell, pictured);
    output.write(float4(order), position);
}

[[kernel]] void grain_rows(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> thresholds [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Grain_filter_axes passes = grain_filter_axes(screen.grain);
    const auto threshold = [&](const int2 at) { return wrapped(thresholds, at).xx; };
    const float2 spread = metal::is_null_texture(thresholds) ? unit_draws(int4(int2(position), 0, 0), screen.grain.seed).xy : filter_grain_axis(threshold, position, float2(1.0F, 0.0F), passes.row);
    output.write(float4(spread, 0.0F, 1.0F), position);
}

[[kernel]] void grain_order(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> rows [[texture(1)]], constant Print_screen& screen [[buffer(0)]]) {
    const uint2 position = grid_position();
    const Grain_filter_axes passes = grain_filter_axes(screen.grain);
    const float2 spread = filter_grain_axis([&](const int2 at) { return wrapped(rows, at).xy; }, position, float2(passes.shear, 1.0F), passes.column);
    output.write(float4(spread.x - spread.y), position);
}

[[kernel]] void order_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> orders [[texture(1)]]) {
    const uint2 position = grid_position();
    const float level = orders.read(position).x;
    output.write(float4(level), uint2(rank_in_row(orders, position, level), position.y));
}

[[kernel]] void screen_thresholds(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> orders [[texture(1)]],
    metal::texture2d<float, metal::access::read> sorted [[texture(2)]]) {
    constexpr uint halvings = 8U;
    static_assert(1U << halvings == uint(screen_tile_side));
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(orders);
    const float level = orders.read(position).x;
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

[[kernel]] void plate_bitmap(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> edges [[texture(1)]]) {
    const uint2 at = grid_position();
    output.write(float4(edges.read(at) < 0.0F), at);
}

[[kernel]] void plate_screens(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> separations [[texture(2)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(4)]],
    metal::texture2d<float, metal::access::read> inks [[texture(5)]],
    metal::texture2d<float, metal::access::sample> bends [[texture(6)]],
    constant Print_process& process [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const uint2 position = grid_position();
    const float texel = process.texel_size;
    const float2 extent = float2(texture_extent(output[0]));
    const float2 center = shading::sample_position(position);
    const float2 point = (center - 0.5F * extent) * texel + float2(process.center);
    const auto toned = [&](const float2 step) {
        const float2 uv = (center + step) / extent;
        return Plate_films{separations[0].sample(smooth, uv), metal::is_null_texture(separations[1]) ? float4(0.0F) : separations[1].sample(smooth, uv)};
    };
    const Plate_films own = toned(float2(0.0F));
    const auto trapped = [&] {
        const auto dark_of = [&](const uint plate) { return plate < inks.get_height() ? inks.read(uint2(ink_table_bands, plate)).x : 0.0F; };
        const Plate_films solids{float4(dark_of(0U), dark_of(1U), dark_of(2U), dark_of(3U)), float4(dark_of(4U), dark_of(5U), dark_of(6U), dark_of(7U))};
        const float dark = dot(own, solids);
        constexpr uint taps = 8U;
        return fold(Steps<taps>(), own, [&](const uint tap, const Plate_films held) {
            const Plate_films other = toned(process.separation.trap / texel * bearing(math_tau * float(tap) / float(taps)));
            const bool lighter = dot(other, solids) < dark;
            return lighter ? Plate_films{metal::max(held.first, other.first), metal::max(held.second, other.second)} : held;
        });
    };
    const Plate_films tones = process.separation.trap > 0.0F ? trapped() : own;

    const auto bent = [&] {
        const auto shift = [&](const float2 step) { return bends.sample(smooth, (center + step) / extent).xy; };
        const float2 across = (shift(float2(1.0F, 0.0F)) - shift(float2(-1.0F, 0.0F))) / (2.0F * texel);
        const float2 down = (shift(float2(0.0F, 1.0F)) - shift(float2(0.0F, -1.0F))) / (2.0F * texel);
        return Screen_bend{shift(float2(0.0F)), metal::float2x2(float2(across.x, down.x), float2(across.y, down.y))};
    };
    const Screen_bend bend = metal::is_null_texture(bends) ? Screen_bend{float2(0.0F), metal::float2x2(0.0F)} : bent();

    const auto exposed = [&](const uint index) {
        const Print_screen screen = process.plates[index].screen;
        const auto threshold = [&](const Screen_place place) { return tile_order(thresholds, index, screen, place); };
        const float reach = screen.tool / texel;
        const auto rounded = [&] {
            constexpr uint taps = 32U;
            const float4 sums = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
                const float radius = metal::sqrt((float(tap) + 0.5F) / float(taps));
                const float2 step = radius * bearing(math_golden_angle * float(tap));
                const float weight = 1.0F - radius * radius;
                const float tone = toned(step * reach)[index];
                return held + float4(tone, tone * step, 1.0F) * weight;
            });
            return Plate_tone{sums.x / sums.w, sums.yz / sums.w * 6.0F / screen.tool};
        };
        const Plate_tone tone = reach > 0.5F ? rounded() : Plate_tone{tones[index], float2(0.0F)};
        return index < process.count ? screened_edge(screen, threshold, point, tone, texel, branch(process.seed, index), {bend.shift * screen.bend, bend.rates * screen.bend}) : 0.5F;
    };
    output[0].write(float4(exposed(0U), exposed(1U), exposed(2U), exposed(3U)), position);
    each(Steps<1U>(uint(!metal::is_null_texture(output[1]))), [&](const uint) { output[1].write(float4(exposed(4U), exposed(5U), exposed(6U), exposed(7U)), position); });
}

[[kernel, required_threads_per_threadgroup(diffusion_tile_rows, 1, 1)]] void plate_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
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

[[kernel]] void raster_marks(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> raster [[texture(1)]], constant Print_raster& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::sample_position(position) * settings.texel_size + float2(settings.corner);
    const float2 pitch = raster_pitch(settings);
    const float resolved = screen_resolved(settings.texel_size / metal::max(pitch.x, pitch.y));
    const auto edges = [&] { return marks_edge(settings, point, texture_extent(raster), [&](const uint2 at) { return raster.read(at); }) / settings.texel_size; };
    const float2 span = settings.texel_size / pitch;
    const auto mean = [&] {
        return 0.5F
               - area_average(
                   raster, point / pitch - float2(int2(settings.first_column, settings.first_row)), metal::select(float2(1.0F), metal::min(span, float(print_limit_footprint)), span > 1.0F));
    };
    output.write(resolved < 1.0F ? resolved > 0.0F ? metal::mix(mean(), edges(), resolved) : mean() : edges(), position);
}
