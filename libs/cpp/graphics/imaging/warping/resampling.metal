#include <metal_stdlib>

#include "graphics/shading/fields/evaluation.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/pictures.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/motion.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/textures.h"

#include "maps.h"
#include "resampling.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint warp_filter [[function_constant(imaging_warp_constant_filter)]];
constant bool warp_sequence [[function_constant(imaging_warp_constant_sequence)]];
constant bool warp_softened [[function_constant(imaging_warp_constant_softened)]];
constant bool warp_exposure [[function_constant(imaging_warp_constant_exposure)]];
constant uint warp_contents [[function_constant(imaging_warp_constant_contents)]];
constant uint warp_kinds [[function_constant(imaging_warp_constant_kinds)]];
constant uint warp_basis [[function_constant(imaging_warp_constant_basis)]];
constant bool warp_followed [[function_constant(imaging_warp_constant_followed)]];

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Source {
    const device imaging_warp_frame* frames;
    const thread imaging_warp_sampling& sampling;
    float2 extent;
    float2 held;
    float2 size;
    bool colored;

    auto filter() const -> Texture_filter { return with<&Texture_filter::sampling>(sampling.filter(colored), static_cast<shading_texture_filter>(warp_filter)); }

    auto placed(const float2 at) const -> float2 {
        return float2(folded_place(sampling.across, at.x, extent.x), folded_place(sampling.down, at.y, extent.y)) + float2(sampling.region.left, sampling.region.top);
    }

    [[gnu::noinline]] auto recalled(const float2 at, const float delay) const -> float4 {
        const Texture_filter shape = filter();
        const float back = warp_sequence ? metal::clamp(delay, 0.0F, float(sampling.frames - 1U)) : 0.0F;
        const uint first = uint(back);
        const float share = back - float(first);
        const imaging_warp_frame later = frames[first];
        const auto between = [&] {
            const imaging_warp_frame earlier = frames[metal::min(first + 1U, sampling.frames - 1U)];
            const graphics::shading::Motion moved = graphics::shading::Motion_reader::over(later.motion, later.field, size)(at, sampling.interval);
            const float2 way = moved.confidence * moved.offset;
            return metal::mix(sampled(later.picture, at + share * way, shape), sampled(earlier.picture, at - (1.0F - share) * way, shape), share);
        };
        return share > 0.0F ? between() : sampled(later.picture, at, shape);
    }

    [[gnu::noinline]] auto operator()(const float2 at, const float delay) const -> float4 {
        const auto read = [&](const float2 place) { return recalled(placed(place) / held * size, delay); };
        const bool seamed = sampling.feather > 0.0F && sampling.across == shading_texture_wrap_periodic;
        return !present(at) ? float4(0.0F) : seamed ? joined_seam(at, extent.x, sampling.feather, read) : read(at);
    }

    [[gnu::noinline]] auto softened(const float2 at) const -> float4 { return sampled(sampling.softened, placed(at) / held * float2(texture_extent(sampling.softened)), filter()); }

    auto nearest(const Warp_point point) const -> float4 {
        const float3 seen = wrapped_point(sampling.across, sampling.down, metal::floor(placed(point.at) / held * size), size, float2(0.5F));
        const auto read = [&] {
            const uint2 place = uint2(metal::clamp(seen.xy, float2(0.0F), size - 0.5F));
            const uint back = warp_sequence ? uint(metal::clamp(metal::rint(point.delay), 0.0F, float(sampling.frames - 1U))) : 0U;
            return frames[back].picture.read(place);
        };
        return present(point.at) && point.coverage * seen.z >= 0.5F ? read() : float4(frames[0].absent);
    }
};

struct Table_host {
    float2 extent;
    float2 pixel;

    static auto kinds() -> uint { return warp_kinds; }

    static auto follows() -> bool { return warp_followed; }

    static auto basis(const shading_noise_basis stated) -> shading_noise_basis { return warp_basis == 0U ? stated : static_cast<shading_noise_basis>(warp_basis - 1U); }

    auto plane(const imaging_warp_picture map, const device uchar* const) const -> shading_texture_table { return map.plane; }

    auto plane(const imaging_warp_motion map, const device uchar* const) const -> metal::texture2d<float> { return map.plane; }

    [[gnu::always_inline]] auto fields(const device uchar* const chain, const float2 at, const float time) const -> Field_answers<imaging_warp_most_answers> {
        return by_reference<true>([&]() __attribute__((always_inline)) {
            const float scale = 1.0F / metal::min(extent.x, extent.y);
            const Field_site site(Surface_location{float3(at * scale, 0.0F), float3(pixel.x * scale, 0.0F, 0.0F), float3(0.0F, pixel.y * scale, 0.0F)}, time);
            return fields_answered<imaging_warp_most_answers>(chain, shared_fields(), site, Field_textures::behind(chain, extent * scale));
        });
    }

    [[gnu::always_inline]] auto answers(const device uchar* const record, const imaging_warp_map map, const float2 at, const float time) const -> Field_answers<imaging_warp_most_answers> {
        return fields(record + map.fields, at, time);
    }
};

struct Chains {
    const device uchar* buffer;
    imaging_warp_sampling stated;
    float2 extent;
    float2 pixel;
    bool posed;

    [[gnu::always_inline]] static auto over(const device uchar* const buffer, const uint2 held = uint2(0U), const bool posed = false) -> Chains {
        const imaging_warp_sampling stated = *reinterpret_cast<const device imaging_warp_sampling*>(buffer);
        const float2 result = float2(uint2(stated.whole.x, stated.whole.y));
        const shading_sample_region region = stated.region;
        const float2 extent = region.right > region.left ? float2(region.right - region.left, region.bottom - region.top) : float2(held);
        return {buffer, stated, extent, extent / result, posed};
    }

    auto start(const uint2 at) const -> float2 { return (graphics::shading::sample_position(at) + float2(stated.origin.x, stated.origin.y)) * pixel; }

    [[gnu::always_inline]] auto sampling(const float2 at) const -> imaging_warp_sampling {
        return fields_form == field_chain_form_none ? stated : Table_host{extent, pixel}.fields(buffer + stated.fields, at, stated.time).stated(stated);
    }

    auto first() const -> const device uchar* { return step_after<imaging_warp_sampling>(buffer); }

    auto chain(const device uchar* const moment, const float seconds) const -> Warp_chain<Table_host> {
        return {moment + sizeof(parameter_step), next_record(moment), extent, stated.period(extent), {extent, pixel}, stated.time + seconds, posed};
    }

    [[gnu::always_inline]] auto walk(const device uchar* const moment, const uint index, const float2 start, const float share) const -> Warp_walk<5> {
        return chain(moment, imaging_warp_moment(stated, index)).walked(warp_sites(start, pixel), [this, start, share](const float2 at) {
            return fields_form != field_chain_form_none && metal::any(at != start) ? sampling(at).share : share;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto content_of(const uint plane) -> imaging_warp_content { return static_cast<imaging_warp_content>(warp_contents >> 4U * plane & 0xFU); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [PICTURES]

[[host_name("imaging_warp")]] [[kernel]] void warp(const metal::array<metal::texture2d<float, metal::access::write>, imaging_warp_most_planes> outputs [[texture(0)]],
    const device uchar* const buffer [[buffer(0)]],
    const device imaging_warp_frame* const frames [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Steps<uint(imaging_warp_most_planes)> planes((uint(sizeof(uint) * CHAR_BIT) - metal::clz(warp_contents) + 3U) / 4U);
    const uint stride = reinterpret_cast<const device imaging_warp_sampling*>(buffer)->frames;
    const uint2 held = fold(
        planes,
        uint2(0U),
        [&](const uint plane, const uint2) {
            const auto picture = frames[plane * stride].picture;
            return metal::is_null_texture(picture) ? uint2(0U) : texture_extent(picture);
        },
        [](const uint2 size) { return size.x == 0U; });
    const uint contents = unrolled<0, imaging_warp_most_planes>(0U, [](const int plane, const uint bits) { return bits | (1U << uint(content_of(uint(plane)))); });
    const auto holds = [&](const imaging_warp_content content) { return (contents & (1U << uint(content))) != 0U; };
    const bool depth = holds(imaging_warp_content_depth) || holds(imaging_warp_content_inverse_depth);
    const Chains chains = Chains::over(buffer, held, depth || holds(imaging_warp_content_normal));
    const float2 extent = chains.extent;
    const float2 start = chains.start(pixel);
    const imaging_warp_sampling sampling = chains.sampling(start);
    const uint center = warp_middle(sampling, start / extent);
    const Warp_walk<5> walk = chains.walk(warp_moment_at(chains.first(), center), center, start, sampling.share);
    const Warp_place middle = warp_place(walk.sites, sampling.period(extent));
    const auto traced = [&](const device uchar* const moment, const float seconds)
                            __attribute__((noinline)) { return warp_exposure ? chains.chain(moment, seconds).traced(start, sampling.share) : walk.sites[0]; };
    const Warp_path path = by_reference<true>([&]() __attribute__((always_inline)) { return warp_path(sampling, chains.first(), start, extent, float2(1.0F), middle, traced); });
    const float frosted = metal::saturate(metal::abs(sampling.share));
    const auto exact = [&] {
        const float coverage = path.gathered([](const float2, const float, const metal::float2x2) { return float4(0.0F); }).covered;
        return with<&Warp_point::coverage>(path.during(0.5F), coverage);
    };
    const Warp_point nearest = depth || holds(imaging_warp_content_exact) ? exact() : Warp_point{};

    const auto filtered = [&](const thread Source& source, const uint plane, const imaging_warp_content content) {
        const bool normal = content == imaging_warp_content_normal;
        const bool soft = plane == 0U && warp_softened && (source.colored || content == imaging_warp_content_averaged);
        const bool full = soft && frosted >= 1.0F;
        const bool partial = soft && !full && frosted > 0.0F;
        const auto read = [&](const float2 at, const float delay, const metal::float2x2 stretch) __attribute__((always_inline)) {
            const float4 value = full ? source.softened(at) : source(at, delay);
            const float4 seen = normal ? float4(value.xyz * walk.attitude.turned(stretch), 0.0F) : value;
            return partial ? metal::mix(value, source.softened(at), frosted) : seen;
        };
        const Warp_exposure seen = path.gathered(read, source.colored);
        const auto carried = [&] {
            constexpr float flattest = 1.0e-5F;
            const shading_motion_field field = source.frames[0].field;
            const float4 stored = safe_div(seen.light, float4(seen.covered));
            const float2 way = (stored.x * float2(field.across) + stored.y * float2(field.down)) * source.held / source.size - field.span * path.rate;
            const metal::float2x2 squared = metal::transpose(middle.stretch) * middle.stretch;
            const float damping = flattest * (squared[0].x + squared[1].y);
            const float2 pulled = way * middle.stretch;
            const float2 kept(squared[0].x + damping, squared[1].y + damping);
            const float2 back = safe_div(float2(wedge(pulled, float2(squared[0].y, kept.y)), wedge(float2(kept.x, squared[0].y), pulled)), float2(kept.x * kept.y - squared[0].y * squared[0].y));
            return seen.covered > 0.0F ? float4(back, stored.zw) : float4(0.0F);
        };
        const float coverage = metal::saturate(seen.covered);
        const float4 light = soft ? seen.light + (1.0F - coverage) * source(start, middle.delay) : seen.light;
        const float4 value = normal ? float4(safe_normalize(seen.light.xyz), coverage) : light;
        return content == imaging_warp_content_motion ? carried() : value;
    };
    const auto sampled_plane = [&](const uint plane, const imaging_warp_content content) {
        const device imaging_warp_frame* const own = frames + plane * sampling.frames;
        const Source source{own, sampling, extent, float2(held), float2(texture_extent(own[0].picture)), content == imaging_warp_content_color};
        const auto discrete = [&] {
            const float4 value = source.nearest(nearest);
            const float scale = content == imaging_warp_content_inverse_depth ? 1.0F / walk.attitude.range : walk.attitude.range;
            return content == imaging_warp_content_exact || value.x == own[0].absent ? value : float4(value.x * scale, value.yzw);
        };
        const bool point = content == imaging_warp_content_exact || content == imaging_warp_content_depth || content == imaging_warp_content_inverse_depth;
        return point ? discrete() : filtered(source, plane, content);
    };
    each(planes, [&](const uint plane) {
        const imaging_warp_content content = content_of(plane);
        content != imaging_warp_content_none ? outputs[plane].write(sampled_plane(plane, content), pixel) : void();
    });
}

// --- [PLACES]

[[kernel]] void imaging_warp_places(
    metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]], const constant imaging_warp_placement& placement [[buffer(1)]]) {
    const uint2 pixel = grid_position();
    const Chains chains = Chains::over(buffer);
    const float2 extent = chains.extent;
    const float2 start = chains.start(pixel);
    const imaging_warp_sampling sampling = chains.sampling(start);
    const auto moment = warp_moment_at(chains.first(), placement.moment);
    const Warp_place place = warp_place(chains.walk(moment, placement.moment, start, sampling.share).sites, sampling.period(extent));
    const float2 seen = place.at + placement.parting * sampling.parted(place.at, start, extent);
    const auto exchanged = [&] {
        const float3 held = sampling.filter().wrapped(seen, extent);
        return float4(held.x / extent.x, 1.0F - held.y / extent.y, place.delay, sampling.shows(place.stretch) ? place.coverage * held.z : 0.0F);
    };
    output.write(placement.exchanged != 0U ? exchanged() : float4(seen / extent, place.delay, place.coverage), pixel);
}

[[host_name("imaging_warp_regions")]] [[kernel]] void warp_regions(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> delays [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]],
    const constant imaging_warp_regions& regions [[buffer(1)]]) {
    struct Bounds {
        float4 places;
        float2 delays;
        const device uchar* next;
    };

    const uint2 tile = grid_position();
    const uint cuts = regions.cuts;
    const Chains whole = Chains::over(buffer);
    const float2 extent = whole.extent;
    const float2 first = metal::min(float2(tile * regions.tile + uint2(whole.stated.origin.x, whole.stated.origin.y)) * whole.pixel, extent);
    const float2 cell = (metal::min(first + float(regions.tile) * whole.pixel, extent) - first) / float(cuts);
    const Chains chains = with<&Chains::pixel>(whole, cell);
    const auto scanned = [&](const uint place, const Bounds held) {
        const float2 start = first + (float2(place % cuts, place / cuts) + 0.5F) * cell;
        const imaging_warp_sampling sampling = chains.sampling(start);
        return fold(Steps<imaging_warp_most_moments>(chains.stated.moments), Bounds{held.places, held.delays, chains.first()}, [&](const uint index, const Bounds prior) {
            const Warp_place seen = warp_place(chains.walk(prior.next, index, start, sampling.share).sites, sampling.period(extent));
            const float2 around = 0.5F * (metal::abs(seen.stretch[0]) + metal::abs(seen.stretch[1]) + metal::abs(seen.bend[0]) + metal::abs(seen.bend[1]))
                                  + metal::abs(sampling.parted(seen.at, start, extent)) + imaging_warp_filter_reach(sampling);
            return Bounds{
                seen.coverage > 0.0F ? metal::min(prior.places, float4(seen.at - around, -seen.at - around)) : prior.places,
                seen.coverage > 0.0F ? metal::min(prior.delays, float2(seen.delay, -seen.delay)) : prior.delays,
                next_record(prior.next)
            };
        });
    };
    const Steps<uint(imaging_warp_most_cuts) * uint(imaging_warp_most_cuts)> cells(metal::all(cell > 0.0F) ? cuts * cuts : 0U);
    const Bounds bounds = fold(cells, Bounds{float4(INFINITY), float2(INFINITY), chains.first()}, scanned);
    write_bound(output, float4(bounds.places.xy, -bounds.places.zw), tile);
    write_bound(delays, float4(bounds.delays.x, -bounds.delays.y, 0.0F, 1.0F), tile);
}
