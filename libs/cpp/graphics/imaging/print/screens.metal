#include <metal_stdlib>

#include "graphics/shading/grid.h"
#include "graphics/imaging/print/spot_colors.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/sampling.h"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [THRESHOLD_TILES]

[[kernel]] void screen_order(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant Screen_spot& spot [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 cell = shading::sample_position(position) / float2(texture_extent(output));
    const auto drawn = [&] {
        const float2 wave = metal::cospi(2.0F * cell);
        const float cosine = 0.5F + 0.5F * (wave.y + wave.x * (1.0F - spot.elongation)) / (2.0F - spot.elongation);
        return metal::mix(spot_threshold(spot.shape, cell), cosine, spot.joining);
    };
    const float order = metal::is_null_texture(picture) ? drawn() : 1.0F - straight_luma(sampled(picture, cell * float2(texture_extent(picture)), {metal_sampling_code_linear, 1, metal_wrap_mode_code_periodic, metal_wrap_mode_code_periodic}));
    output.write(float4(order, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void grain_order(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> thresholds [[texture(1)]],
    constant Screen_grain& grain [[buffer(0)]]) {
    const uint2 position = grid_position();
    const int2 extent = int2(texture_extent(output));
    const auto rippled = [&] {
        constexpr float support = 3.0F;
        const float core = 0.5F * grain.dot;
        const float wide = core * grain.spacing;
        const metal::float2x2 frame = rotation(-grain.angle);
        const int reach = int(metal::clamp(metal::ceil(support * wide * grain.elongation), 0.0F, float(metal::min(metal::min(extent.x, extent.y), int(screen_tile_side)) / 2 - 1)));
        const auto gathered = [&](const uint2 tap, const float4 held) {
            const int2 step = int2(tap) - reach;
            const float2 along = frame * float2(step) / float2(grain.elongation, 1.0F);
            const float squared = metal::length_squared(along);
            const float level = thresholds.read(uint2((int2(position) + step + extent) % extent)).x;
            const float2 weight(gaussian_weight(squared, core), gaussian_weight(squared, wide));
            return held + float4(weight * level, weight);
        };
        const float4 sums = fold_grid<screen_tile_side>(uint2(uint(2 * reach + 1)), float4(0.0F), gathered);
        return sums.x / sums.z - sums.y / sums.w;
    };
    const float order = metal::is_null_texture(thresholds) ? unit_draws(int4(int2(position), 0, 0), grain.seed).x : rippled();
    output.write(float4(order, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void screen_thresholds(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> orders [[texture(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = metal::min(texture_extent(orders), uint(screen_tile_side));
    const uint row = extent.x;
    const auto place = [&](const uint2 step) {
        const uint2 at = (position + step) % extent;
        return at.y * row + at.x;
    };
    const auto order = [&](const uint index) { return orders.read(uint2(index % row, index / row)).x; };
    const uint own = place(uint2(0U));
    const uint4 around(place(uint2(1U, 0U)), place(uint2(row - 1U, 0U)), place(uint2(0U, 1U)), place(uint2(0U, extent.y - 1U)));
    const float level = order(own);
    const float4 levels(order(around.x), order(around.y), order(around.z), order(around.w));
    struct Ranks {
        uint own;
        uint4 around;
    };
    const Ranks ranks = fold(Steps<screen_tile_side * screen_tile_side>(row * extent.y), Ranks{0U, uint4(0U)}, [&](const uint index, const Ranks held) {
        const float other = order(index);
        return Ranks{held.own + uint(other < level || (other == level && index < own)), held.around + uint4(other < levels || (other == levels && index < around))};
    });
    const float inverse = 1.0F / float(row * extent.y);
    const float4 near = float4(ranks.around) * inverse;
    output.write(float4((float(ranks.own) + 0.5F) * inverse, 0.5F * (near.x - near.y) * float(row), 0.5F * (near.z - near.w) * float(extent.y), 1.0F), position);
}

// --- [PLATES]

[[kernel]] void plate_screens(metal::array<metal::texture2d<float, metal::access::write>, 2> output [[texture(0)]],
    metal::array<metal::texture2d<float, metal::access::sample>, 2> separations [[texture(2)]],
    metal::texture2d<float, metal::access::sample> thresholds [[texture(4)]],
    metal::texture2d<float, metal::access::read> inks [[texture(5)]],
    constant Print_process& process [[buffer(0)]]) {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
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

    const auto threshold = [&](const float2 cell) { return thresholds.sample(tiled, cell).xyz; };
    const auto exposed = [&](const uint index) {
        const Print_screen screen = process.plates[index].screen;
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
        const auto made = [&] {
            return screen.ruling > 0.0F ? screened_edge(screen, threshold, point, tone, texel, branch(process.seed, index)) : cut_edge({tone.level, tone.slope * texel}, metal::max(reach, 0.5F));
        };
        return index < process.count ? made() : 0.5F;
    };
    output[0].write(float4(exposed(0U), exposed(1U), exposed(2U), exposed(3U)), position);
    each(Steps<1U>(uint(!metal::is_null_texture(output[1]))), [&](const uint) { output[1].write(float4(exposed(4U), exposed(5U), exposed(6U), exposed(7U)), position); });
}

[[kernel]] void plate_diffusion(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> separation [[texture(1)]],
    constant Plate_diffusion& settings [[buffer(0)]]) {
    const uint2 tile = grid_position();
    struct Trace {
        float4 error;
        float4 printed;
    };
    struct Carry {
        Trace left;
        float4 ahead;
    };
    metal::array<Trace, diffusion_tile_span + 1U> row{};
    const uint2 extent = texture_extent(output);
    const float2 ratio = float2(texture_extent(separation)) / float2(extent);
    const int2 origin = int2(tile * uint(diffusion_tile_side)) - int(diffusion_tile_apron);
    const int2 first = int2(tile * uint(diffusion_tile_side));
    const int2 last = metal::min(first + int(diffusion_tile_side), int2(extent));
    each(Steps<uint(diffusion_tile_side) + uint(diffusion_tile_apron)>(), [&](const uint y) {
        fold(Steps<diffusion_tile_span>(), Carry{}, [&](const uint x, const Carry carry) {
            const int2 at = origin + int2(uint2(x, y));
            const Trace above = row[x + 1U];
            const float4 tone = area_average(separation, (float2(at) + 0.5F) * ratio, metal::max(ratio, 1.0F));
            const float4 wanted = tone + carry.left.error + above.error;
            const float4 pull = settings.clustering * (0.5F * (carry.left.printed + above.printed) - tone);
            const float4 drawn = settings.jitter > 0.0F ? settings.jitter * (unit_draws(int4(at + int2(settings.first_column, settings.first_row), 0, 0), settings.seed) - 0.5F) : float4(0.0F);
            const float4 printed = metal::select(float4(0.0F), float4(1.0F), wanted + pull + drawn > 0.5F);
            const float4 share = (wanted - printed) / 16.0F;
            each(Steps<1U>(uint(metal::all(at >= first && at < last))), [&](const uint) { output.write(metal::select(printed, tone, tone <= 0.0F || tone >= 1.0F), uint2(at)); });
            row[x].error += 3.0F * share;
            row[x + 1U] = {carry.ahead + 5.0F * share, printed};
            return Carry{{7.0F * share, printed}, share};
        });
    });
}

[[kernel]] void raster_marks(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> raster [[texture(1)]],
    constant Print_raster& settings [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 point = shading::sample_position(position) * settings.texel_size + float2(settings.corner);
    const float2 pitch = raster_pitch(settings);
    const float resolved = screen_resolved(settings.texel_size / metal::max(pitch.x, pitch.y));
    const auto edges = [&] { return marks_edge(settings, point, texture_extent(raster), [&](const uint2 at) { return raster.read(at); }) / settings.texel_size; };
    const float2 span = settings.texel_size / pitch;
    const auto mean = [&] { return 0.5F - area_average(raster, point / pitch - float2(int2(settings.first_column, settings.first_row)), metal::select(float2(1.0F), metal::min(span, float(print_limit_footprint)), span > 1.0F)); };
    output.write(resolved < 1.0F ? resolved > 0.0F ? metal::mix(mean(), edges(), resolved) : mean() : edges(), position);
}
