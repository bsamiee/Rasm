#include <metal_stdlib>

#include "graphics/imaging/lens/lens.h"
#include "graphics/imaging/warping/coordinate_maps.h"
#include "graphics/shading/grid.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Mapped {
    float3 point;
    const device uchar* last;
};

struct Samples {
    float4 light;
    float4 weight;
    const device uchar* record;
};

struct Picture {
    metal::texture2d<float, metal::access::sample> texture;
    float2 extent;

    auto read(const Map_parameters map, const float2 point) const -> float4 {
        constexpr metal::sampler clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
        constexpr metal::sampler mirror(metal::coord::normalized, metal::filter::linear, metal::address::mirrored_repeat);
        constexpr metal::sampler repeat(metal::coord::normalized, metal::filter::linear, metal::address::repeat);
        const bool hardware = map.sampling == metal_sampling_code_linear && map.across == map.down && map.across != metal_wrap_mode_code_black;
        const auto filtered = [&] { return texture.sample(map.across == metal_wrap_mode_code_clamp ? clamp : map.across == metal_wrap_mode_code_mirror ? mirror : repeat, point / extent); };
        return !present(point) ? float4(0.0F) : hardware ? filtered() : sampled_associated(texture, point, map.sampling, map.reach, map.across, map.down);
    }

    template <typename Record>
    auto shaded(const Record, const Map_parameters map, const float3 at, const float2, const float) const -> float4 {
        return at.z > 0.0F ? at.z * read(map, at.xy) : float4(0.0F);
    }

    auto shaded(const Polar_map_parameters record, const Map_parameters map, const float3 at, const float2, const float share) const -> float4 {
        const auto joined = [&] { return record.inverse != 0U && record.feather > 0.0F && share > 0.0F; };
        const auto tap = [&](const float2 point) { return read(map, point); };
        return at.z <= 0.0F ? float4(0.0F) : at.z * (joined() ? polar_sample(at.xy, extent.x, record.feather * share, tap) : tap(at.xy));
    }

    auto shaded(const Gradient_map_parameters record, const Map_parameters map, const float3 at, const float2 still, const float share) const -> float4 {
        const bool lit = !metal::is_null_texture(record.light);
        const auto softened = [&](const float2 point) { return sampled_associated(record.light, point * float2(texture_extent(record.light)) / extent, map.sampling, map.reach, map.across, map.down); };
        const auto seen = [&](const float2 point) { return !lit ? read(map, point) : share >= 1.0F ? softened(point) : metal::mix(read(map, point), softened(point), metal::saturate(share)); };
        const auto bent = [&] {
            const float2 fringe = record.dispersion * (still - at.xy);
            const float4 color = metal::any(fringe != 0.0F) ? dispersed_along(seen, at.xy, fringe, 1.0F) : seen(at.xy);
            return lit ? metal::mix(read(map, still), color, metal::saturate(at.z)) : at.z * color;
        };
        return share > 0.0F && at.z > 0.0F ? bent() : lit || share == 0.0F ? read(map, still) : float4(0.0F);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto bounded_point(const float3 point, const float2 size, const Map_parameters map) -> float3 {
    const float2 across = bounded(map.across, map.sampling, point.x, size.x);
    const float2 down = bounded(map.down, map.sampling, point.y, size.y);
    return float3(across.x, down.x, point.z * across.y * down.y);
}

inline auto cyclic(const Map_parameters map) -> bool2 {
    return periodic_axes(map) && bool2(map.kind == coordinate_map_code_polar || map.kind == coordinate_map_code_reprojection || map.kind == coordinate_map_code_st_map);
}

[[gnu::noinline]] auto mapped(const device uchar* const first, const device uchar* const end, const float2 pixel, const Warp_frame frame, const float share) -> Mapped {
    struct Cursor {
        Mapped mapped;
        const device uchar* next;
    };
    const float2 still = pixel * (frame.source / frame.output);
    const auto step = [&](const uint, const Cursor held) {
        const auto record = held.next;
        const auto map = parameters_of<Map_parameters>(record);
        const auto next = next_record(record);
        const bool last = next >= end;
        const Warp_frame local{frame.output, last ? frame.source : frame.output};
        const float3 from = held.mapped.point;
        const auto trace = [&](const auto parameters) { return traced(parameters, from, local, payload_after<decltype(parameters)>(record)); };
        const float3 reached = from.z > 0.0F ? with_map(record, trace) : from;
        const float3 valid = present(reached) ? reached : float3(still, 0.0F);
        const auto blended = [&] {
            const float2 delta = valid.z > 0.0F ? shortest_way(valid.xy - still, frame.source, cyclic(map)) : float2(0.0F);
            return float3(still + share * delta, map.kind == coordinate_map_code_gradient ? valid.z : metal::mix(1.0F, valid.z, share));
        };
        return Cursor{{!last ? bounded_point(valid, frame.output, map) : share == 1.0F ? valid : blended(), record}, next};
    };
    return fold(Steps<uint(warp_map_limit)>(), Cursor{{float3(pixel, 1.0F), nullptr}, first}, step, [&](const Cursor held) { return held.next < end; }).mapped;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void warped(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::sample> input [[texture(1)]],
    const device uchar* const buffer [[buffer(0)]]) {
    const Warped_parameters record = *reinterpret_cast<const device Warped_parameters*>(buffer);
    const float2 pixel = float2(grid_position()) + 0.5F;
    const Warp_frame frame{float2(texture_extent(output)), float2(texture_extent(input))};
    const Picture picture{input, frame.source};
    const auto share_at = [&](const float2 at) { return varied(record.share, at / frame.output); };
    const auto contribution = [&](const device uchar* const sample) -> float4 {
        const device uchar* const first = payload_after<Warp_sample_parameters>(sample);
        const auto trace = [&](const float2 at) { return mapped(first, next_record(sample), at, frame, share_at(at)); };
        const Mapped center = trace(pixel);
        const auto filtered = [&] {
            const auto map = parameters_of<Map_parameters>(center.last);
            const auto shade = [&](const float3 at, const float2 tap) {
                return with_map(center.last, [&](const auto parameters) { return picture.shaded(parameters, map, at, tap * (frame.source / frame.output), share_at(tap)); });
            };
            const float most = metal::min(2.0F * float(metal::max(1, map.reach)) + 1.0F, float(warp_axis_limit));
            const auto spanned = [&](const float2 axis) {
                const float3 before = trace(pixel - 0.5F * axis).point;
                const float3 after = trace(pixel + 0.5F * axis).point;
                const float2 left = shortest_way(center.point.xy - before.xy, frame.source, cyclic(map));
                const float2 right = shortest_way(after.xy - center.point.xy, frame.source, cyclic(map));
                const float reach = 2.0F * metal::sqrt(metal::max(metal::length_squared(left), metal::length_squared(right)));
                const float edge = metal::max(metal::abs(before.z - center.point.z), metal::abs(after.z - center.point.z));
                return edge > metal::sqrt(FLT_EPSILON) ? metal::max(reach, 2.0F) : reach;
            };
            const uint2 taps = map.sampling == metal_sampling_code_nearest
                                   ? uint2(1U)
                                   : uint2(metal::clamp(metal::ceil(float2(spanned(float2(1.0F, 0.0F)), spanned(float2(0.0F, 1.0F))) - metal::sqrt(FLT_EPSILON)), 1.0F, most));
            const auto averaged = [&] {
                return fold(Steps<uint(warp_axis_limit * warp_axis_limit)>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 held) {
                    const float2 tap = pixel - 0.5F + (float2(uint2(index % taps.x, index / taps.x)) + 0.5F) / float2(taps);
                    return held + shade(trace(tap).point, tap);
                }) / float(taps.x * taps.y);
            };
            return metal::any(taps > 1U) ? averaged() : shade(center.point, pixel);
        };
        return center.last != nullptr ? filtered() : float4(0.0F);
    };
    const Samples start{float4(0.0F), float4(0.0F), step_after<Warped_parameters>(buffer)};
    const Samples total = fold(Steps<uint(warp_sample_limit)>(record.samples), start, [&](const uint, const Samples held) {
        const float4 gains(parameters_of<Warp_sample_parameters>(held.record).gains);
        const bool4 active = gains != 0.0F;
        return Samples{held.light + (metal::any(active) ? metal::select(float4(0.0F), gains * contribution(held.record), active) : float4(0.0F)), held.weight + gains, next_record(held.record)};
    });
    output.write(safe_div(total.light, total.weight), grid_position());
}

[[kernel]] void st_map(metal::texture2d<float, metal::access::write> output [[texture(0)]], const device uchar* const buffer [[buffer(0)]]) {
    const St_map_parameters record = *reinterpret_cast<const device St_map_parameters*>(buffer);
    const uint2 position = grid_position();
    const Warp_frame frame{float2(texture_extent(output)), float2(record.width, record.height)};
    const device uchar* const maps = step_after<St_map_parameters>(buffer);
    const Mapped sample = mapped(maps + sizeof(metal_step_header), next_record(maps), float2(position) + 0.5F, frame, 1.0F);
    const auto encoded = [&] {
        const float3 at = bounded_point(sample.point, frame.source, parameters_of<Map_parameters>(sample.last));
        return float4(at.x / frame.source.x, 1.0F - at.y / frame.source.y, at.zz);
    };
    output.write(sample.last != nullptr ? encoded() : float4(0.0F), position);
}

[[kernel]] void fitted_edges(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Fitted_edges& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const metal_projection_parameters lens = record.lens;
    const float2 extent = extent_of(lens);
    const float2 edge = float2(position.y & 1U) * extent;
    const float2 pixel = position.y < 2U ? float2(edge.x, float(position.x)) : float2(float(position.x), edge.y);
    const float2 seen = to_window(lens, window_of(lens), pixel) * image_to_view_axis;
    const float2 point = lens.has_distortion != 0U ? undistorted(lens.distortion, seen) : seen;
    output.write(metal::all(pixel <= extent) && present(point) ? float4(point, -point) : float4(INFINITY), position);
}
