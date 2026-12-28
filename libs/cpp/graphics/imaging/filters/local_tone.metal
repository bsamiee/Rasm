#include "graphics/imaging/color/measures.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/textures.h"
#include "local_tone.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr metal::sampler half_step(metal::coord::pixel, metal::address::clamp_to_edge, metal::filter::linear);

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Place {
    uint low;
    float share;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REFERENCES]

auto reference_count(const imaging_local_tone_pass pass) -> uint { return metal::clamp(pass.references, 2U, uint(imaging_local_tone_references)); }

auto base_slices(const imaging_local_tone_pass pass) -> uint { return reference_count(pass) / 4U + 1U; }

template <typename T>
[[gnu::always_inline]] auto references_at(const T index, const imaging_local_tone_pass pass) -> T {
    return pass.tone.darkest + index * ((pass.tone.brightest - pass.tone.darkest) / float(reference_count(pass) - 1U));
}

[[gnu::always_inline]] auto reference_place(const float level, const imaging_local_tone_pass pass) -> Place {
    const imaging_local_tone tone = pass.tone;
    const uint last = reference_count(pass) - 1U;
    const float place = float(last) * metal::saturate((level - tone.darkest) / (tone.brightest - tone.darkest));
    const uint low = metal::min(uint(place), last - 1U);
    return {low, place - float(low)};
}

// --- [HAZE]

auto least_transmission(const float3 rgb, const float3 air) -> float {
    const float3 relative = rgb / metal::max(air, FLT_MIN);
    return metal::min(metal::abs(1.0F - metal::min3(relative.r, relative.g, relative.b)), 1.0F);
}

auto dehazed(const float4 source, const float transmission, const float3 air, const imaging_haze haze) -> float4 {
    const auto recovered = [&] {
        const float3 veil = association(source.a) * air;
        const float3 offset = source.rgb - veil;
        const float3 relative = metal::abs(offset) / metal::max(veil, FLT_MIN);
        const float distance = metal::max3(relative.r, relative.g, relative.b);
        const float passed = metal::saturate(metal::max(transmission, haze.minimum_transmission) * metal::max(safe_div(haze.air_tolerance, distance, 1.0F), 1.0F));
        const float3 clear = metal::fma(offset, float3(metal::powr(passed, -haze.strength) - 1.0F), source.rgb);
        return float4(metal::max(clear, metal::min(0.0F, source.rgb)), source.a);
    };
    return source.a > 0.0F && transmission < 1.0F ? recovered() : source;
}

// --- [AREAS]

auto whole_share(const imaging_local_tone_pass pass, const float2 at) -> float2 { return (float2(uint2(pass.origin.x, pass.origin.y)) + at) / float2(uint2(pass.whole.x, pass.whole.y)); }

auto air_toward(const metal::texture2d<float, metal::access::sample> measured, const float2 uv, const imaging_haze haze) -> float3 {
    return metal::is_null_texture(measured) ? float3(haze.air) : cubic_bspline(measured, uv * float2(texture_extent(measured))).rgb;
}

[[gnu::always_inline]] auto base_offset(const metal::texture2d_array<float, metal::access::sample> level, const float2 at, const float own, const imaging_local_tone_pass pass) -> float {
    const auto read = [&](const uint slice) {
        return cubic_bspline_taps([&](const float2 point, const float weight) { return weight * level.sample(half_step, point, slice); }, at - 0.5F, bool2(true));
    };
    const Place place = reference_place(own, pass);
    const uint lane = place.low + 1U;
    const float4 held = read(lane / 4U);
    const float next = lane % 4U == 3U ? read(lane / 4U + 1U).x : held[(lane + 1U) % 4U];
    const float coverage = lane < 4U ? held.x : read(0U).x;
    return metal::mix(held[lane % 4U], next, place.share) / metal::max(coverage, FLT_MIN);
}

[[gnu::always_inline]] auto near_offset(const metal::texture2d<float, metal::access::read> picture, const uint2 position, const float own, const imaging_local_tone tone) -> float {
    constexpr uint side = 7U;
    constexpr float falloff = 0.5F / 2.4F;
    const float2 sum = fold(Steps<side * side>(), float2(0.0F), [&](const uint tap, const float2 held) {
        const int2 offset = int2(tap % side, tap / side) - int(side / 2U);
        const float4 color = clamped(picture, int2(position), offset);
        const float weight = metal::saturate(color.a) * metal::exp(-falloff * metal::length_squared(float2(offset)));
        return held + weight * float2(toning::pulled(toning::level_of(color, tone) - own, tone.edge), 1.0F);
    });
    return sum.x / sum.y;
}

[[gnu::always_inline]] auto passed_light(const metal::texture2d_array<float, metal::access::sample> level, const float2 at, const float own, const imaging_local_tone_pass pass) -> float {
    const auto read = [&](const uint pair) { return level.sample(half_step, at, pair); };
    const Place place = reference_place(own, pass);
    const float4 held = read(place.low / 2U);
    const float4 ends = place.low % 2U == 0U ? held : float4(held.zw, read(place.low / 2U + 1U).xy);
    const float2 mean = metal::mix(ends.xy, ends.zw, place.share);
    return mean.y > 0.0F ? metal::powr(metal::saturate(mean.x / mean.y), 1.0F / pass.tone.haze.veil_power) : 1.0F;
}

auto curve_place(const float level, const imaging_tone_equalization settings) -> float { return metal::saturate((level - settings.darkest) / settings.range); }

auto equalized(const metal::texture2d<float, metal::access::sample> curves, const float2 uv, const float level, const imaging_tone_equalization settings) -> float {
    const float place = curve_place(level, settings);
    const float2 tiles(settings.columns, settings.rows);
    const float2 tile = metal::clamp(uv * tiles - 0.5F, 0.0F, tiles - 1.0F);
    const float2 near = metal::floor(tile);
    const float2 far = metal::min(near + 1.0F, tiles - 1.0F);
    const auto curve = [&](const float column, const float row) { return curves.sample(half_step, float2(place * float(imaging_tone_curve_bins), row * tiles.x + column + 0.5F)).r; };
    const float2 rows = metal::mix(float2(curve(near.x, near.y), curve(near.x, far.y)), float2(curve(far.x, near.y), curve(far.x, far.y)), tile.x - near.x);
    return settings.amount * settings.range * (metal::mix(rows.x, rows.y, tile.y - near.y) - place);
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [MEASUREMENTS]

[[kernel, required_threads_per_threadgroup(imaging_airlight_side, imaging_airlight_side, 1U)]] void imaging_airlight(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    constant imaging_local_tone& parameters [[buffer(0)]],
    const uint2 cell [[thread_position_in_threadgroup]],
    const uint index [[thread_index_in_threadgroup]]) {
    constexpr uint cells = imaging_airlight_side * imaging_airlight_side;
    constexpr uint taps = 8U;
    threadgroup float4 lights[cells];
    const imaging_haze haze = parameters.haze;
    const float2 extent = float2(texture_extent(input));
    const float2 stride = extent / float(imaging_airlight_side * taps);

    struct Cell {
        float4 light;
        float2 stops;
        float veil;
    };

    const Cell seen = fold(Steps<taps * taps>(), Cell{float4(0.0F), float2(0.0F), INFINITY}, [&](const uint tap, const Cell held) {
        const float4 color = unpremultiply(input.sample(half_step, shading::sample_position(cell * taps + uint2(tap % taps, tap / taps)) * stride));
        const bool usable = color.a > 0.0F && metal::max3(color.r, color.g, color.b) < haze.clipping;
        const float stop = light_stops(color.r + color.g + color.b);
        return usable ? Cell{held.light + float4(color.rgb, 1.0F), held.stops + float2(stop, stop * stop), metal::min(held.veil, metal::min3(color.r, color.g, color.b))} : held;
    });
    const auto placed = [&] {
        const float2 stops = seen.stops / seen.light.a;
        const float texture = metal::max(metal::fma(-stops.x, stops.x, stops.y), 0.0F) / (haze.smoothness * haze.smoothness);
        return float4(seen.light.rgb / seen.light.a, metal::fma(haze.selectivity, light_stops(seen.veil), -0.5F * M_LOG2E_F * texture));
    };
    lights[index] = seen.light.a > 0.0F ? placed() : float4(0.0F, 0.0F, 0.0F, -INFINITY);
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const float2 reach = extent / (metal::min(extent.x, extent.y) * haze.spread * float(imaging_airlight_side));

    struct Gathered {
        float4 light;
        float peak;
    };

    const Gathered air = fold(Steps<cells>(), Gathered{float4(0.0F), -INFINITY}, [&](const uint other, const Gathered held) {
        const float4 light = lights[other];
        const float2 offset = (float2(uint2(other % imaging_airlight_side, other / imaging_airlight_side)) - float2(cell)) * reach;
        const float score = light.a - 2.0F * metal::log2(1.0F + metal::length_squared(offset));
        const float peak = metal::max(held.peak, score);
        const auto joined = [&] { return held.light * metal::exp2(held.peak - peak) + float4(light.rgb, 1.0F) * metal::exp2(score - peak); };
        return Gathered{metal::isfinite(peak) ? joined() : held.light, peak};
    });
    output.write(float4(air.light.a > 0.0F ? air.light.rgb / air.light.a : float3(1.0F), 1.0F), cell);
}

[[host_name("imaging_depth_veil")]] [[kernel]] void depth_veil(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> depth [[texture(1)]], constant imaging_depth_veil& parameters [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float distance = depth.read(position).r;
    output.write(float4(is_surface(distance) ? -expm1(-distance * parameters.density) : 0.0F, 0.0F, 0.0F, 1.0F), position);
}

[[kernel]] void imaging_tone_curves(metal::texture2d<float, metal::access::write> curves [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    constant imaging_local_tone& parameters [[buffer(0)]],
    const uint2 group [[threadgroup_position_in_grid]],
    const uint index [[thread_index_in_threadgroup]],
    const uint2 size [[threads_per_threadgroup]],
    const uint wave [[simdgroup_index_in_threadgroup]]) {
    constexpr uint most = 512U;
    threadgroup metal::atomic_uint counts[imaging_tone_curve_bins];
    threadgroup uint cumulative[imaging_tone_curve_bins];
    const imaging_local_tone tone = parameters;
    const imaging_tone_equalization settings = tone.equalization;
    const Worker worker{index, size.x * size.y};
    const uint tile = grid_group(group, size).y;
    const uint2 tiles = metal::max(uint2(settings.columns, settings.rows), 1U);
    const uint2 at(tile % tiles.x, tile / tiles.x);
    const uint2 extent = texture_extent(picture);
    const uint2 first = at * extent / tiles;
    const uint2 covered = (at + 1U) * extent / tiles - first;
    const uint2 stride = metal::max((covered + most - 1U) / most, 1U);
    const uint2 taps = (covered + stride - 1U) / stride;
    cumulative_histogram(counts, cumulative, worker, wave, [&](const auto vote) {
        return each_share<most * most>(taps.x * taps.y, worker, [&](const uint tap) {
            const uint2 cell(tap % taps.x, tap / taps.x);
            const uint2 drawn = hashed(int2(cell), tile).xy % metal::min(stride, covered - cell * stride);
            const float4 color = picture.read(first + cell * stride + drawn);
            const float place = curve_place(tone.light.stops(color) - tone.pivot, settings);
            return vote(metal::min(uint(place * float(imaging_tone_curve_bins)), imaging_tone_curve_bins - 1U), uint(color.a > 0.0F));
        });
    });
    const float total = float(cumulative[imaging_tone_curve_bins - 1U]);
    const auto clipped = [&](const uint bin) {
        return metal::min(float(metal::atomic_load_explicit(&counts[bin], metal::memory_order_relaxed)), settings.limit * total / float(imaging_tone_curve_bins));
    };
    each(Steps<1U>(uint(wave == 0U)), [&](const uint) {
        const float spread = (total - simd_scan<imaging_tone_curve_bins>(imaging_tone_curve_bins, clipped, [](const uint, const float) {})) / float(imaging_tone_curve_bins);
        const auto share = [&](const uint bin) { return clipped(bin) + spread; };
        return simd_scan<imaging_tone_curve_bins>(imaging_tone_curve_bins, share, [&](const uint bin, const float through) {
            curves.write(float4(total > 0.0F ? (through - 0.5F * share(bin)) / total : (float(bin) + 0.5F) / float(imaging_tone_curve_bins)), uint2(bin, tile));
        });
    });
}

// --- [LEVELS]

[[kernel]] void imaging_tone_averages(metal::texture2d_array<float, metal::access::write> bases [[texture(0)]],
    metal::texture2d_array<float, metal::access::write> hazes [[texture(1)]],
    metal::texture2d<float, metal::access::read> picture [[texture(2)]],
    metal::texture2d<float, metal::access::sample> air [[texture(3)]],
    metal::texture2d<float, metal::access::read> veil [[texture(4)]],
    constant imaging_local_tone_pass& parameters [[buffer(0)]],
    constant uint& halvings [[buffer(1)]]) {
    constexpr uint most_side = 2U << uint(imaging_local_tone_direct_level);
    const uint2 position = grid_position();
    const imaging_local_tone_pass pass = parameters;
    const imaging_local_tone tone = pass.tone;
    const uint reach = 1U << metal::clamp(halvings, 1U, uint(imaging_local_tone_direct_level));
    const uint side = 2U * reach;
    const int2 origin = int2(position * reach) - int(reach / 2U);
    const Steps<imaging_local_tone_references / 4U + 1U> quads(metal::is_null_texture(bases) ? 0U : base_slices(pass));
    const Steps<imaging_local_tone_references / 2U> pairs(metal::is_null_texture(hazes) ? 0U : (reference_count(pass) + 1U) / 2U);
    const float3 light = pairs.count > 0U ? air_toward(air, whole_share(pass, float(reach) * shading::sample_position(position)), tone.haze) : float3(1.0F);
    metal::array<float4, imaging_local_tone_references / 4U + 1U> pulls{};
    metal::array<float4, imaging_local_tone_references / 2U> clears{};
    each(Steps<most_side * most_side>(side * side), [&](const uint tap) {
        const uint2 step(tap % side, tap / side);
        const float2 near = 1.0F - metal::abs(shading::sample_position(step) / float(reach) - 1.0F);
        const float4 color = clamped(picture, origin, int2(step));
        const float weight = metal::saturate(color.a) * near.x * near.y / float(reach * reach);
        const float level = toning::level_of(color, tone);
        const auto passed = [&] {
            const float share = metal::is_null_texture(veil) ? least_transmission(unpremultiply(color).rgb, light) : 1.0F - metal::saturate(clamped(veil, origin, int2(step)).r);
            return metal::powr(share, tone.haze.veil_power);
        };
        each(quads, [&](const uint slice) {
            const float4 offsets = toning::pulled(level - references_at(4.0F * float(slice) + float4(-1.0F, 0.0F, 1.0F, 2.0F), pass), tone.edge);
            pulls[slice] += weight * (slice == 0U ? float4(1.0F, offsets.yzw) : offsets);
        });
        const float clear = pairs.count > 0U ? passed() : 0.0F;
        each(pairs, [&](const uint pair) {
            const float2 offset = (level - references_at(2.0F * float(pair) + float2(0.0F, 1.0F), pass)) / tone.edge;
            const float2 close = 1.0F / ((1.0F + offset * offset) * (1.0F + offset * offset));
            clears[pair] += weight * float4(clear * close.x, close.x, clear * close.y, close.y);
        });
    });
    each(quads, [&](const uint slice) { bases.write(pulls[slice], position, slice); });
    each(pairs, [&](const uint pair) { hazes.write(clears[pair], position, pair); });
}

[[kernel]] void imaging_tone_reduced(metal::texture2d_array<float, metal::access::write> output [[texture(0)]], metal::texture2d_array<float, metal::access::sample> finer [[texture(1)]]) {
    const uint3 position = grid_index();
    const float2 center = 2.0F * shading::sample_position(position.xy);
    const auto tap = [&](const float x, const float y) { return finer.sample(half_step, center + 0.75F * float2(x, y), position.z); };
    output.write(0.25F * (tap(-1.0F, -1.0F) + tap(1.0F, -1.0F) + tap(-1.0F, 1.0F) + tap(1.0F, 1.0F)), position.xy, position.z);
}

// --- [PICTURE]

[[host_name("imaging_tone_by_area")]] [[kernel]] void tone_by_area(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> picture [[texture(1)]],
    metal::texture2d<float, metal::access::sample> curves [[texture(2)]],
    metal::texture2d<float, metal::access::sample> air [[texture(3)]],
    metal::texture2d<float, metal::access::read> veil [[texture(4)]],
    metal::texture2d_array<float, metal::access::sample> haze [[texture(5)]],
    const metal::array<metal::texture2d_array<float, metal::access::sample>, imaging_local_tone_levels> levels [[texture(6)]],
    constant imaging_local_tone_pass& parameters [[buffer(0)]],
    const device float* gains [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_local_tone_pass pass = parameters;
    const imaging_local_tone tone = pass.tone;
    const float4 color = picture.read(position);
    const auto adjusted = [&] {
        const float2 at = shading::sample_position(position);
        const float2 uv = whole_share(pass, at);
        const float level = toning::level_of(color, tone);
        const auto within = [&](const uint index) { return at * metal::exp2(-float(index)); };
        const auto averaged = [&](const uint index) { return index == 1U ? near_offset(picture, position, level, tone) : base_offset(levels[index - 1U], within(index), level, pass); };

        struct Walk {
            float finer;
            float detail;
            float base;
        };

        const Walk walked = fold(Steps<imaging_local_tone_levels>(pass.levels), Walk{0.0F, 0.0F, 0.0F}, [&](const uint octave, const Walk held) {
            const uint above = octave + 1U;
            const bool read = gains[octave] != 0.0F || above == pass.base || (above < pass.levels && gains[above] != 0.0F);
            const float coarser = read ? averaged(above) : 0.0F;
            const float detail = gains[octave] != 0.0F ? gains[octave] * toning::kept_detail(held.finer - coarser, level, octave, tone) : 0.0F;
            return Walk{coarser, held.detail + detail, above == pass.base ? coarser : held.base};
        });
        const float base = level + walked.base;
        const float curved = metal::is_null_texture(curves) || tone.equalization.amount == 0.0F ? 0.0F : equalized(curves, uv, base, tone.equalization);
        const auto cleared = [&] {
            const float3 light = air_toward(air, uv, tone.haze);
            const auto given = [&] { return metal::max(1.0F - metal::saturate(veil.read(position).r), least_transmission(unpremultiply(color).rgb, light)); };
            return dehazed(color, metal::is_null_texture(haze) ? given() : passed_light(haze, within(pass.veil), level, pass), light, tone.haze);
        };
        const float4 clear = tone.haze.strength != 0.0F ? cleared() : color;
        return float4(clear.rgb * metal::exp2(toning::tone_change(base, tone) + curved + walked.detail), clear.a);
    };
    output.write(color.a > 0.0F ? adjusted() : color, position);
}
