#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "resampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint warp_content [[function_constant(warp_constant_content)]];
constant uint warp_placed [[function_constant(warp_constant_placed)]];
constant uint warp_delayed [[function_constant(warp_constant_delayed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Source_picture {
    metal::texture2d<float> texture;
    const device Warp_frame* frames;
    Warp_sampling sampling;
    float2 extent;

    auto filter() const -> Texture_filter { return {sampling.sampling, sampling.reach, sampling.across, sampling.down}; }

    auto filtered(const float2 at) const -> float4 {
        constexpr metal::sampler clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
        constexpr metal::sampler mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
        constexpr metal::sampler repeat(metal::coord::normalized, metal::filter::linear, metal::address::repeat);
        const auto computed = [&] { return sampled_associated(texture, at, filter()); };
        const auto hardware = [&]() -> float4 {
            switch (sampling.across) {
            case metal_wrap_mode_code_black:
                return computed();
            case metal_wrap_mode_code_clamp:
                return texture.sample(clamp, at / extent);
            case metal_wrap_mode_code_periodic:
                return texture.sample(repeat, at / extent);
            case metal_wrap_mode_code_mirror:
                return texture.sample(mirror, at / extent);
            }
        };
        return sampling.sampling == metal_sampling_code_linear && sampling.across == sampling.down ? hardware() : computed();
    }

    auto recalled(const float2 at, const float delay) const -> float4 {
        const float back = metal::clamp(delay, 0.0F, float(sampling.frames - 1U));
        const uint first = uint(back);
        const float share = back - float(first);
        const Warp_frame later = frames[first];
        const Warp_frame earlier = frames[metal::min(first + 1U, sampling.frames - 1U)];
        const shading::Motion moved = shading::Motion_reader::over(later.motion, later.field, extent)(at, sampling.interval);
        const float2 way = moved.confidence * moved.offset;
        const auto read = [&](const metal_table_texture picture, const float2 place) { return sampled_associated(picture, place, filter()); };
        const auto between = [&] { return metal::mix(read(later.picture, at + share * way), read(earlier.picture, at - (1.0F - share) * way), share); };
        return share > 0.0F ? between() : read(later.picture, at);
    }

    auto operator()(const float2 at, const float delay) const -> float4 {
        const auto read = [&](const float2 place) { return warp_delayed != 0U ? recalled(place, delay) : filtered(place); };
        const bool seamed = sampling.feather > 0.0F && sampling.across == metal_wrap_mode_code_periodic;
        return !present(at) ? float4(0.0F) : seamed ? joined_seam(at, extent.x, sampling.feather, read) : read(at);
    }

    auto exact(const float2 at, const float delay) const -> float4 {
        const float2 across = bounded(sampling.across, metal_sampling_code_nearest, at.x, extent.x);
        const float2 down = bounded(sampling.down, metal_sampling_code_nearest, at.y, extent.y);
        const uint2 place(metal::clamp(float2(across.x, down.x), float2(0.0F), extent - 0.5F));
        const auto read = [&] { return warp_delayed != 0U ? frames[uint(metal::clamp(metal::rint(delay), 0.0F, float(sampling.frames - 1U)))].picture.read(place) : texture.read(place); };
        return present(at) && across.y * down.y >= 0.5F ? read() : float4(sampling.absent);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto chain_of(const device uchar* const moment, const float2 extent, const float2 period) {
    return Warp_chain<Table_planes>{payload_after<Warp_moment>(moment), next_record(moment), extent, period, {}};
}

inline auto moment_at(const device uchar* const first, const uint index) -> const device uchar* {
    return fold(Steps<uint(warp_most_moments)>(index), first, [](const uint, const device uchar* const held) { return next_record(held); });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

[[kernel]] void imaging_warp(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> places [[texture(2), function_constant(warp_placed)]],
    metal::texture2d<uint, metal::access::read> ways [[texture(3), function_constant(warp_placed)]],
    const device uchar* const buffer [[buffer(0)]],
    const device Warp_frame* const frames [[buffer(1), function_constant(warp_delayed)]]) {
    const Warp_sampling sampling = *reinterpret_cast<const device Warp_sampling*>(buffer);
    const uint2 pixel = grid_position();
    const float2 extent = warp_delayed != 0U ? float2(texture_extent(frames[0].picture)) : float2(texture_extent(source));
    const float2 scale = extent / float2(texture_extent(output));
    const float2 start = shading::sample_position(pixel) * scale;
    const float2 period(sampling.across == metal_wrap_mode_code_periodic ? extent.x : 0.0F, sampling.down == metal_wrap_mode_code_periodic ? extent.y : 0.0F);
    const Source_picture picture{source, warp_delayed != 0U ? frames : nullptr, sampling, extent};
    const device uchar* const first = step_after<Warp_sampling>(buffer);
    const uint moments = warp_placed != 0U ? 1U : metal::max(sampling.moments, 1U);
    const uint middle = moments / 2U;
    const auto strength = [&](const float2 at) { return varied(sampling.share, at / extent); };
    const auto traced = [&](const device uchar* const moment, const float2 at) __attribute__((always_inline)) { return warp_traced(chain_of(moment, extent, period), at, strength); };
    const auto measured = [&]() __attribute__((always_inline)) {
        const device uchar* const moment = moment_at(first, middle);
        return warp_place([&](const float2 at) __attribute__((always_inline)) { return traced(moment, at); }, start, scale, period);
    };
    const auto stored = [&] { return Warp_place::read(places.read(pixel), ways.read(pixel)); };
    const Warp_place place = warp_placed != 0U ? stored() : measured();

    const auto exposed = [&] {
        struct Exposed {
            float4 light;
            float covered;
            float weight;
            const device uchar* moment;
        };

        const uint2 cells = sampling.sampling == metal_sampling_code_nearest ? uint2(1U) : warp_cells(place, metal::clamp(sampling.taps, 1U, uint(warp_most_taps)));
        const bool glazed = !metal::is_null_texture(sampling.softened);
        const float frosted = glazed ? metal::min(metal::abs(strength(start)), 1.0F) : 0.0F;
        const auto read = [&](const float2 at, const float delay) __attribute__((always_inline)) {
            const auto softened = [&] { return sampled_associated(sampling.softened, at / extent * float2(texture_extent(sampling.softened)), picture.filter()); };
            return frosted <= 0.0F ? picture(at, delay) : frosted >= 1.0F ? softened() : metal::mix(picture(at, delay), softened(), frosted);
        };
        const auto gathered = [&](const uint part, const Exposed held) __attribute__((always_inline)) {
            const float weight = warp_placed != 0U ? 1.0F : reinterpret_cast<const device Warp_moment*>(held.moment + sizeof(metal_step_header))->weight;
            const auto shifted = [&]() __attribute__((always_inline)) {
                const Warp_point point = traced(held.moment, start);
                return Warp_place{point.at, point.coverage, point.delay, place.stretch, place.bend};
            };
            const Warp_place seen = part == middle ? place : shifted();
            const auto averaged = [&]() __attribute__((always_inline)) { return warp_averaged(seen, cells, part, moments, warp_fringe(sampling, seen.at, start, extent), read); };
            const bool shown = seen.shows(sampling.sides);
            return Exposed{
                shown ? held.light + weight * seen.coverage * averaged() : held.light,
                held.covered + (shown ? weight * seen.coverage : 0.0F),
                held.weight + weight,
                warp_placed != 0U ? held.moment : next_record(held.moment)
            };
        };
        const Exposed all = fold(Steps<uint(warp_most_moments)>(moments), Exposed{float4(0.0F), 0.0F, 0.0F, first}, gathered);
        const float4 light = safe_div(all.light, float4(all.weight));
        return glazed ? light + (1.0F - metal::saturate(safe_div(all.covered, all.weight))) * picture(start, place.delay) : light;
    };
    const auto turned = [&] {
        const float3 normal = exposed().xyz;
        const float2 flat = float2(normal.x, -normal.y) * place.turn();
        return float4(safe_normalize(float3(flat.x, -flat.y, normal.z)), metal::saturate(place.coverage));
    };
    const auto carried = [&] {
        const float4 moved = exposed();
        const float2 way = moved.x * float2(sampling.motion_across) + moved.y * float2(sampling.motion_down);
        const float area = metal::determinant(place.stretch);
        const auto back = [&] { return float2(wedge(way, place.stretch[1]), wedge(place.stretch[0], way)) / area; };
        return metal::abs(area) > FLT_EPSILON ? float4(back(), moved.zw) : float4(0.0F);
    };
    const auto exact = [&] { return place.shows(sampling.sides) && place.coverage >= 0.5F ? picture.exact(place.at, place.delay) : float4(sampling.absent); };
    const auto resampled = [&]() -> float4 {
        switch (static_cast<Warp_content>(warp_content)) {
        case warp_content_averaged:
            return exposed();
        case warp_content_exact:
            return exact();
        case warp_content_normal:
            return turned();
        case warp_content_motion:
            return carried();
        }
    };
    output.write(resampled(), pixel);
}

// --- [PLACES]

[[kernel]] void imaging_warp_places(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<uint, metal::access::write> ways [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    const constant Warp_placement& placement [[buffer(1)]]) {
    const Warp_sampling sampling = *reinterpret_cast<const device Warp_sampling*>(buffer);
    const uint2 pixel = grid_position();
    const float2 extent(placement.width, placement.height);
    const float2 scale = extent / float2(texture_extent(output));
    const float2 period(sampling.across == metal_wrap_mode_code_periodic ? extent.x : 0.0F, sampling.down == metal_wrap_mode_code_periodic ? extent.y : 0.0F);
    const auto chain = chain_of(step_after<Warp_sampling>(buffer), extent, period);
    const auto strength = [&](const float2 at) { return varied(sampling.share, at / extent); };
    const auto trace = [&](const float2 at) __attribute__((always_inline)) { return warp_traced(chain, at, strength); };
    const Warp_place place = warp_place(trace, shading::sample_position(pixel) * scale, scale, period);
    const auto exchanged = [&] {
        const float2 across = bounded(sampling.across, sampling.sampling, place.at.x, extent.x);
        const float2 down = bounded(sampling.down, sampling.sampling, place.at.y, extent.y);
        const float covered = place.coverage * across.y * down.y;
        return float4(across.x / extent.x, 1.0F - down.x / extent.y, covered, covered);
    };
    output.write(placement.exchanged != 0U ? exchanged() : float4(place.at, place.coverage, place.delay), pixel);
    write_bound(ways, place.stored(), pixel);
}

[[kernel]] void imaging_warp_regions(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> places [[texture(1)]],
    metal::texture2d<uint, metal::access::read> ways [[texture(2)]],
    const constant Warp_regions& regions [[buffer(0)]]) {
    const uint2 tile = grid_position();
    const uint side = metal::clamp(regions.tile, 1U, uint(warp_most_tile));
    const uint2 extent = texture_extent(places);
    const float4 bounds = fold(Steps<uint(warp_most_tile) * uint(warp_most_tile)>(side * side), float4(INFINITY), [&](const uint index, const float4 held) {
        const uint2 at = tile * side + uint2(index % side, index / side);
        const auto widened = [&] {
            const Warp_place place = Warp_place::read(places.read(at), ways.read(at));
            const float2 around = 0.5F * (metal::abs(place.stretch[0]) + metal::abs(place.stretch[1])) + 0.25F * (metal::abs(place.bend[0]) + metal::abs(place.bend[1])) + regions.reach;
            return place.coverage > 0.0F ? metal::min(held, float4(place.at - around, -place.at - around)) : held;
        };
        return metal::all(at < extent) ? widened() : held;
    });
    output.write(float4(bounds.xy, -bounds.zw), tile);
}
