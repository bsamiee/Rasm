#include <metal_stdlib>

#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "maps.h"
#include "meshes.h"
#include "resampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint warp_contents [[function_constant(warp_constant_contents)]];
constant uint warp_stated_kinds [[function_constant(warp_constant_kinds)]];
constant uint warp_kinds = is_function_constant_defined(warp_stated_kinds) ? warp_stated_kinds : ~0U;
constant bool warp_followed [[function_constant(warp_constant_followed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Source {
    const device Warp_frame* frames;
    Warp_sampling sampling;
    float2 extent;
    float2 size;
    bool colored;

    auto taken(const metal::texture2d<float> picture, const float2 at) const -> float4 {
        const bool even = !colored && sampling.sampling == metal_sampling_code_cubic;
        return even ? texture_slopes(picture, at, sampling.across, sampling.down, Catmull_rom{}).value : sampled(picture, at, sampling.filter());
    }

    auto recalled(const float2 at, const float delay) const -> float4 {
        const float back = metal::clamp(delay, 0.0F, float(sampling.frames - 1U));
        const uint first = uint(back);
        const float share = back - float(first);
        const Warp_frame later = frames[first];
        const auto between = [&] {
            const Warp_frame earlier = frames[metal::min(first + 1U, sampling.frames - 1U)];
            const shading::Motion moved = shading::Motion_reader::over(later.motion, later.field, size)(at, sampling.interval);
            const float2 way = moved.confidence * moved.offset;
            return metal::mix(taken(later.picture, at + share * way), taken(earlier.picture, at - (1.0F - share) * way), share);
        };
        return share > 0.0F ? between() : taken(later.picture, at);
    }

    auto operator()(const float2 at, const float delay) const -> float4 {
        const auto read = [&](const float2 place) { return recalled(place / extent * size, delay); };
        const bool seamed = sampling.feather > 0.0F && sampling.across == metal_wrap_mode_code_periodic;
        return !present(at) ? float4(0.0F) : seamed ? joined_seam(at, extent.x, sampling.feather, read) : read(at);
    }

    auto nearest(const Warp_point point) const -> float4 {
        const float3 held = wrapped_point(sampling.across, sampling.down, metal::floor(point.at / extent * size), size, float2(0.5F));
        const uint2 place(metal::clamp(held.xy, float2(0.0F), size - 0.5F));
        const uint back = uint(metal::clamp(metal::rint(point.delay), 0.0F, float(sampling.frames - 1U)));
        return present(point.at) && point.coverage * held.z >= 0.5F ? frames[back].picture.read(place) : float4(frames[0].absent);
    }
};

struct Chains {
    const device uchar* buffer;
    Warp_sampling stated;
    float2 extent;
    float2 pixel;
    bool posed;

    auto host() const -> Warp_followed { return {extent, pixel, warp_followed}; }

    [[gnu::always_inline]] auto sampling(const float2 at) const -> Warp_sampling { return host().answers(buffer, stated.fields, at, stated.time).stated(stated); }

    [[gnu::always_inline]] auto strength() const {
        return [this](const float2 at) __attribute__((always_inline)) { return warp_followed && stated.fields != 0U ? sampling(at).share : stated.share; };
    }

    auto first() const -> const device uchar* { return step_after<Warp_sampling>(buffer); }

    [[gnu::always_inline]] auto chain(const device uchar* const moment, const float seconds) const -> Warp_chain<Table_planes, Warp_followed> {
        return {moment + sizeof(metal_step_header), next_record(moment), extent, stated.period(extent), {}, host(), stated.time + seconds, warp_kinds, posed};
    }

    [[gnu::always_inline]] auto walk(const uint moment, const float2 start) const -> Warp_walk<5> {
        return warp_walked(chain(warp_moment_at(first(), moment), imaging_warp_moment(stated, moment)), warp_sites(start, pixel), strength());
    }
};

auto content_of(const uint plane) -> Warp_content { return static_cast<Warp_content>(warp_contents >> 4U * plane & 0xFU); }

auto holds(const Warp_content content) -> bool {
    return fold(Steps<uint(warp_most_planes)>(), false, [&](const uint plane, const bool held) { return held || content_of(plane) == content; });
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

[[kernel]] void imaging_warp(const metal::array<metal::texture2d<float, metal::access::write>, warp_most_planes> outputs [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    const device Warp_frame* const frames [[buffer(1)]]) {
    const Warp_sampling stated = *reinterpret_cast<const device Warp_sampling*>(buffer);
    const uint2 pixel = grid_position();
    const float2 extent = float2(texture_extent(frames[0].picture));
    const float2 scale = extent / float2(texture_extent(outputs[0]));
    const float2 start = shading::sample_position(pixel) * scale;
    const Chains chains{buffer, stated, extent, scale, holds(warp_content_normal) || holds(warp_content_depth) || holds(warp_content_inverse_depth)};
    const Warp_sampling sampling = chains.sampling(start);
    const auto strength = chains.strength();
    const Warp_walk<5> walk = chains.walk(warp_middle(sampling, start / extent), start);
    const Warp_place middle = warp_place(walk.sites, sampling.period(extent));
    const Warp_path path = warp_path(sampling, chains.first(), start, extent, 1.0F, middle, [&](const device uchar* const moment, const float seconds) __attribute__((always_inline)) {
        return warp_traced(chains.chain(moment, seconds), start, strength);
    });
    const bool glazed = !metal::is_null_texture(sampling.softened);
    const float frosted = glazed ? metal::min(metal::abs(strength(start)), 1.0F) : 0.0F;

    each(Steps<uint(warp_most_planes)>((uint(sizeof(uint) * CHAR_BIT) - metal::clz(warp_contents) + 3U) / 4U), [&](const uint plane) __attribute__((always_inline)) {
        const device Warp_frame* const own = frames + plane * metal::max(sampling.frames, 1U);
        const Source source{own, with<&Warp_sampling::frames>(sampling, metal::max(sampling.frames, 1U)), extent, float2(texture_extent(own[0].picture)), content_of(plane) == warp_content_color};
        const auto exact = [&] {
            return source.nearest(with<&Warp_point::coverage>(path.during(0.5F), path.gathered([](const float2, const float, const metal::float2x2) { return float4(0.0F); }).covered));
        };
        const auto averaged = [&](const bool colored) {
            const bool soft = plane == 0U && glazed;
            const Warp_exposure seen = path.gathered(
                [&](const float2 at, const float delay, const metal::float2x2) __attribute__((always_inline)) {
                    const auto softened = [&] { return sampled(sampling.softened, at / extent * float2(texture_extent(sampling.softened)), sampling.filter()); };
                    return !soft || frosted <= 0.0F ? source(at, delay) : frosted >= 1.0F ? softened() : metal::mix(source(at, delay), softened(), frosted);
                },
                colored);
            return soft ? seen.light + (1.0F - metal::saturate(seen.covered)) * source(start, middle.delay) : seen.light;
        };
        const auto distant = [&](const float scaled) {
            const float4 meters = exact();
            return meters.x == own[0].absent ? meters : float4(meters.x * scaled, meters.yzw);
        };
        const auto turned = [&] {
            const Warp_exposure seen = path.gathered(
                [&](const float2 at, const float delay, const metal::float2x2 stretch) __attribute__((always_inline)) { return float4(source(at, delay).xyz * walk.attitude.turned(stretch), 0.0F); });
            return float4(safe_normalize(seen.light.xyz), metal::saturate(seen.covered));
        };
        const auto carried = [&] {
            constexpr float flattest = 1.0e-5F;
            const motion_field field = own[0].field;
            const Warp_exposure seen = path.gathered([&](const float2 at, const float delay, const metal::float2x2) __attribute__((always_inline)) { return source(at, delay); });
            const float4 stored = safe_div(seen.light, float4(seen.covered));
            const float2 way = (stored.x * float2(field.across) + stored.y * float2(field.down)) * extent / source.size - field.span * path.rate;
            const metal::float2x2 squared = metal::transpose(middle.stretch) * middle.stretch;
            const float damping = flattest * (squared[0].x + squared[1].y);
            const float2 pulled = way * middle.stretch;
            const float2 kept(squared[0].x + damping, squared[1].y + damping);
            const float2 back = safe_div(float2(wedge(pulled, float2(squared[0].y, kept.y)), wedge(float2(kept.x, squared[0].y), pulled)), float2(kept.x * kept.y - squared[0].y * squared[0].y));
            return seen.covered > 0.0F ? float4(back, stored.zw) : float4(0.0F);
        };
        const auto resampled = [&]() -> float4 {
            switch (content_of(plane)) {
            case warp_content_none:
                return float4(0.0F);
            case warp_content_color:
                return averaged(true);
            case warp_content_averaged:
                return averaged(false);
            case warp_content_exact:
                return exact();
            case warp_content_depth:
                return distant(walk.attitude.range);
            case warp_content_inverse_depth:
                return distant(1.0F / walk.attitude.range);
            case warp_content_normal:
                return turned();
            case warp_content_motion:
                return carried();
            }
        };
        content_of(plane) != warp_content_none ? outputs[plane].write(resampled(), pixel) : void();
    });
}

// --- [PLACES]

[[kernel]] void imaging_warp_places(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]], const constant Warp_placement& placement [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const float2 extent = placement.width > 0U ? float2(placement.width, placement.height) : float2(texture_extent(output));
    const float2 scale = extent / float2(texture_extent(output));
    const float2 start = shading::sample_position(pixel) * scale;
    const Chains chains{buffer, *reinterpret_cast<const device Warp_sampling*>(buffer), extent, scale, false};
    const Warp_sampling sampling = chains.sampling(start);
    const Warp_place place = warp_place(chains.walk(placement.moment, start).sites, sampling.period(extent));
    const float2 seen = place.at + placement.parting * sampling.parted(place.at, start, extent);
    const auto exchanged = [&] {
        const bool back = metal::determinant(place.stretch) < 0.0F;
        const bool shown = sampling.sides == warp_sides_both || back == (sampling.sides == warp_sides_back);
        const float3 held = sampling.filter().wrapped(seen, extent);
        return float4(held.x / extent.x, 1.0F - held.y / extent.y, place.delay, shown ? place.coverage * held.z : 0.0F);
    };
    output.write(placement.exchanged != 0U ? exchanged() : float4(seen / extent, place.delay, place.coverage), pixel);
}

[[kernel]] void imaging_warp_regions(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> delays [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    const constant Warp_regions& regions [[buffer(1)]]) {
    struct Bounds {
        float4 places;
        float2 delays;
    };

    const uint2 tile = grid_position();
    const uint cuts = metal::clamp(regions.cuts, 1U, uint(warp_most_cuts));
    const float2 result(regions.width, regions.height);
    const float2 extent(regions.source_width, regions.source_height);
    const float2 low = metal::min(float2(tile * regions.tile), result);
    const float2 cell = (metal::min(low + float(regions.tile), result) - low) / float(cuts) * (extent / result);
    const Chains chains{buffer, *reinterpret_cast<const device Warp_sampling*>(buffer), extent, cell, false};
    const uint moments = metal::clamp(chains.stated.moments, 1U, uint(warp_most_moments));
    const Bounds bounds = fold(Steps<uint(warp_most_cuts) * uint(warp_most_cuts) * uint(warp_most_moments)>(metal::all(cell > 0.0F) ? cuts * cuts * moments : 0U),
        Bounds{float4(INFINITY), float2(INFINITY)},
        [&](const uint index, const Bounds held) __attribute__((always_inline)) {
            const uint place = index / moments;
            const float2 start = low * extent / result + (float2(place % cuts, place / cuts) + 0.5F) * cell;
            const Warp_sampling sampling = chains.sampling(start);
            const Warp_place seen = warp_place(chains.walk(index % moments, start).sites, sampling.period(extent));
            const float filter = sampling.sampling == metal_sampling_code_lanczos ? float(metal::clamp(sampling.reach, 1, int(metal_sampling_limit_reach))) : float(uint(sampling.sampling));
            const float2 around =
                0.5F * (metal::abs(seen.stretch[0]) + metal::abs(seen.stretch[1]) + metal::abs(seen.bend[0]) + metal::abs(seen.bend[1])) + metal::abs(sampling.parted(seen.at, start, extent)) + filter;
            const auto widened = [&] { return Bounds{metal::min(held.places, float4(seen.at - around, -seen.at - around)), metal::min(held.delays, float2(seen.delay, -seen.delay))}; };
            return seen.coverage > 0.0F ? widened() : held;
        });
    output.write(float4(bounds.places.xy, -bounds.places.zw), tile);
    write_bound(delays, float4(bounds.delays.x, -bounds.delays.y, 0.0F, 1.0F), tile);
}
