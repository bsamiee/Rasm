#include <metal_stdlib>

#include "graphics/imaging/lens/defocus.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float depth_tolerance = 1e-4F;
constexpr constant float2 wide_level_texels(1.5F, 2.5F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Gathered {
    float4 light;
    float4 weight;

    auto operator+(const Gathered other) const -> Gathered { return {light + other.light, weight + other.weight}; }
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
    const float2 size = float2(texture_extent(source));
    const float2 scale = size / float2(texture_extent(output));
    const float2 low = float2(position) * scale;
    const float2 high = metal::min(low + scale, size);
    const uint2 first = uint2(low);
    const uint2 count = uint2(metal::ceil(high)) - first;
    const Steps<uint(defocus_reduction_limit)> texels(count.x * count.y);
    const auto placed = [&](const uint index) { return first + uint2(index % count.x, index / count.x); };
    const float sharpest = fold(texels, FLT_MAX, [&](const uint index, const float held) {
        const float value = known_radius(radius.read(placed(index)).r);
        return metal::abs(value) < metal::abs(held) || (value == -held && value < held) ? value : held;
    });
    const auto [light, guides] = fold(texels, Gathered{}, [&](const uint index, const Gathered held) {
        const uint2 at = placed(index);
        const float2 overlap = metal::min(float2(at + 1U), high) - metal::max(float2(at), low);
        const float value = known_radius(radius.read(at).r);
        const float weight = overlap.x * overlap.y / (1.0F + (value - sharpest) * (value - sharpest));
        const float inverse = guide(at);
        return held + Gathered{weight * source.read(at), weight * float4(value, 1.0F, metal::isfinite(inverse) ? float2(inverse, 1.0F) : float2(0.0F))};
    });
    output.write(light / guides.y, position);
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
    const float own = known_radius(radii.read(position).r);
    const float own_radius = metal::min(metal::abs(own), record.limit);
    const float widest = metal::min(metal::max(metal::abs(own), -known_radius(extremes.read(uint2(0U)).r)), record.limit);
    const float4 scale = float4(record.channel_scale);
    const Lens_pupil pupil = record.pupil;
    const float2 stretch = float2(1.0F / pupil.iris.squeeze, 1.0F);
    const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
    const float extent = widest * metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w) * pupil.iris.circumradius;
    const int2 reach = metal::clamp(int2(metal::ceil(extent * axes + 0.5F)) - 1, 0, int(defocus_reach_limit));
    const auto gather = [&] {
        const float2 frame = float2(texture_extent(output));
        const auto opening = lens_opening(pupil, field_offset(pixel_offset(position, frame), frame));
        const bool guided = !metal::is_null_texture(record.depth);
        const auto border = record.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : record.border;
        const float own_diopter = guided ? diopters(record.depth.read(position).r) : NAN;
        const auto incoming = [&](const int2 at) -> float4 {
            const int2 tapped = int2(position) + at;
            const float value = known_radius(texel(radii, tapped, border, border).r);
            const float diopter = guided ? diopters(texel(record.depth, tapped, border, border).r) : NAN;
            const bool known = metal::isfinite(own_diopter) && metal::isfinite(diopter);
            const bool behind = known && diopter < own_diopter * (1.0F - depth_tolerance);
            const bool hidden = value >= 0.0F && (known ? behind && own <= 0.0F : own < 0.0F);
            const float spread = metal::min(behind ? metal::min(metal::abs(value), own_radius) : metal::abs(value), record.limit);
            return hidden || spread <= 0.0F ? float4(0.0F) : opening(-float2(at), spread * scale, metal::sign(value));
        };
        const auto weighed = [&](const int2 at, const float4 share) {
            const float4 color = texel(source, int2(position) + at, record.border, record.border);
            const float peak = metal::max3(color.r, color.g, color.b);
            const float4 weight = share * float4(float3(metal::exp2(record.highlights * metal::saturate(safe_div(peak, color.a, peak)))), 1.0F);
            return Gathered{weight * color, weight};
        };
        const uint2 span = uint2(2 * reach + 1);
        constexpr uint side = 2U * uint(defocus_reach_limit) + 1U;
        const float4 spread = own_radius * scale;
        const Gathered center = weighed(int2(0), metal::select(opening(float2(0.0F), spread, metal::sign(own)), float4(1.0F), spread * pupil.iris.circumradius < 1.0F));
        const Gathered total = fold(Steps<side * side>(span.x * span.y), center, [&](const uint index, const Gathered held) {
            const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
            const float4 share = metal::all(at == 0) ? float4(0.0F) : incoming(at);
            return metal::any(share > 0.0F) ? held + weighed(at, share) : held;
        });
        return safe_div(total.light, total.weight, source.read(position));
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
