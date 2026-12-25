#include <metal_stdlib>

#include "graphics/imaging/lens/defocus.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float depth_tolerance = 1e-4F;
constexpr constant float2 wide_level_texels(1.5F, 2.5F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Layers {
    metal::float3x4 front;
    metal::float3x4 back;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto diopters(const float distance) -> float { return surface_depth(distance) ? 1.0F / distance : distance >= depth_background_limit ? 0.0F : NAN; }

inline auto known_radius(const float value) -> float { return metal::isfinite(value) ? value : 0.0F; }

template <typename Guide>
inline auto reduced(const metal::texture2d<float, metal::access::write> output,
    const metal::texture2d<float, metal::access::write> output_radius,
    const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radius,
    const Guide guide) -> float2 {
    const uint2 position = grid_position();
    const uint2 size = texture_extent(source);
    const float2 scale = float2(size) / float2(texture_extent(output));
    const Footprint covered((float2(position) + 0.5F) * scale, scale);
    const float sharpest = fold_footprint(covered, size, FLT_MAX, [&](const uint2 at, const float, const float held) {
        const float value = known_radius(radius.read(at).r);
        return metal::abs(value) < metal::abs(held) || (value == -held && value < held) ? value : held;
    });
    const metal::float2x4 sum = fold_footprint(covered, size, metal::float2x4(0.0F), [&](const uint2 at, const float share, const metal::float2x4 held) {
        const float value = known_radius(radius.read(at).r);
        const float weight = share / (1.0F + (value - sharpest) * (value - sharpest));
        const float inverse = guide(at);
        return held + weight * metal::float2x4(source.read(at), float4(value, 1.0F, metal::isfinite(inverse) ? float2(inverse, 1.0F) : float2(0.0F)));
    });
    const float4 guides = sum[1];
    output.write(sum[0] / guides.y, position);
    output_radius.write(float4(guides.x / (guides.y * scale.y)), position);
    return guides.zw;
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[stitchable]] auto defocus_radius(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Defocus_radius record = parameters_of<Defocus_radius>(step);
    const float scale = varied(record.scale, (float2(position) + 0.5F) / float2(extent)) * record.focus.radius(float(extent.y));
    return float4(float3(scale == 0.0F ? 0.0F : metal::clamp(scale * record.focus.relative(color.r), -record.limit, record.limit)), 1.0F);
}

[[kernel]] void defocus_magnitude(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> radius [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(metal::abs(radius.read(position)), position);
}

[[kernel]] void defocus_limited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> limit [[texture(2)]]) {
    const uint2 position = grid_position();
    const float signed_radius = known_radius(radius.read(position).r);
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), limit.read(position).r), signed_radius)), position);
}

[[kernel]] void defocus_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radius [[texture(3)]]) {
    static_cast<void>(reduced(output, output_radius, source, radius, [](const uint2) { return 0.0F; }));
}

[[kernel]] void defocus_reduce_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::write> output_depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]]) {
    const float2 inverse = reduced(output, output_radius, source, radius, [&](const uint2 at) { return diopters(depth.read(at).r); });
    output_depth.write(float4(inverse.x > 0.0F ? inverse.y / inverse.x : inverse.y > 0.0F ? INFINITY : NAN), grid_position());
}

[[kernel]] void defocus_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(3)]],
    constant Defocus_gather& record [[buffer(0)]]) {
    const uint2 position = grid_position();
    const auto limited = [&](const float4 stored) { return metal::clamp(known_radius(stored.r), -record.limit, record.limit); };
    const float own = limited(radii.read(position));
    const float4 scale = float4(record.channel_scale);
    const Lens_pupil pupil = record.pupil;
    const float2 stretch = float2(1.0F / pupil.iris.squeeze, 1.0F);
    const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
    const float2 support = axes * (metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w) * pupil.iris.circumradius);
    const auto nearest_around = [&] {
        const uint2 cells = texture_extent(extremes);
        const float2 shrink = float2(cells) / float2(texture_extent(output));
        const Footprint around(shading::sample_position(position) * shrink, 2.0F * (record.limit * support + 1.0F) * shrink);
        return fold_footprint(around, cells, 0.0F, [&](const uint2 at, const float, const float held) { return metal::min(held, limited(extremes.read(at))); });
    };
    const float widest = metal::max(metal::abs(own), -(extremes.get_height() > 1U ? nearest_around() : limited(extremes.read(uint2(0U)))));
    const int2 reach = metal::clamp(int2(metal::ceil(widest * support + 0.5F)) - 1, 0, int(defocus_reach_limit));
    const auto gather = [&] {
        const float2 frame = float2(texture_extent(output));
        const auto opening = lens_opening(pupil, field_offset(pixel_offset(position, frame), frame));
        const auto border = record.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : record.border;
        const auto distance = [&](const int2 at) { return metal::is_null_texture(record.depth) ? NAN : diopters(texel(record.depth, at, border, border).r); };
        const float own_diopter = distance(int2(position));
        const uint2 span = uint2(2 * reach + 1);
        constexpr uint side = 2U * uint(defocus_reach_limit) + 1U;
        const Layers total = fold(Steps<side * side>(span.x * span.y), Layers{}, [&](const uint index, const Layers held) {
            const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
            const int2 tapped = int2(position) + at;
            const float value = limited(texel(radii, tapped, border, border));
            const float diopter = distance(tapped);
            const bool known = present(float2(own_diopter, diopter));
            const bool behind = known && diopter < own_diopter * (1.0F - depth_tolerance);
            const bool hidden = value >= 0.0F && own <= 0.0F && (known ? behind : value > own);
            const float spread = behind ? metal::min(metal::abs(value), metal::abs(own)) : metal::abs(value);
            const bool reached = !hidden && metal::length(metal::max(metal::abs(float2(at)) - 0.5F, 0.0F) / support) <= spread;
            const float4 share = reached ? opening(-float2(at), spread * scale, metal::sign(value)) : float4(0.0F);
            const auto seen = [&] {
                const float4 color = texel(source, tapped, record.border, record.border);
                const float4 weight = share * highlight_weight(color, record.highlights);
                return metal::float3x4(weight * color, weight, share);
            };
            return !metal::any(share > 0.0F) ? held : value < 0.0F ? Layers{held.front + seen(), held.back} : Layers{held.front, held.back + seen()};
        });
        const float4 front = safe_div(total.front[0], total.front[1], source.read(position));
        return metal::mix(safe_div(total.back[0], total.back[1], front), front, metal::saturate(total.front[2]));
    };
    output.write(metal::any(reach > 0) ? gather() : source.read(position), position);
}

[[kernel]] void defocus_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radius [[texture(2)]],
    metal::texture2d<float, metal::access::sample> fine [[texture(3)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(4)]],
    constant float4& channel_scale [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 size = float2(texture_extent(output));
    const float2 uv = (float2(position) + 0.5F) / size;
    const float4 spread = metal::abs(radius.read(position).r) * channel_scale / size.y;
    const float4 half_texels = 2.0F * spread * float(fine.get_height());
    const float4 sharp = metal::exp2(-half_texels * half_texels);
    const auto resolved = [&] {
        const float4 broad = fine.get_height() == wide.get_height() ? float4(1.0F) : metal::smoothstep(float4(wide_level_texels.x), float4(wide_level_texels.y), spread * float(wide.get_height()));
        const float4 near_level = metal::any(broad < 1.0F) ? cubic_bspline(fine, uv) : float4(0.0F);
        const float4 far_level = metal::any(broad > 0.0F) ? cubic_bspline(wide, uv) : float4(0.0F);
        return metal::mix(metal::mix(near_level, far_level, broad), source.read(position), sharp);
    };
    output.write(metal::any(sharp < 1.0F) ? resolved() : source.read(position), position);
}
