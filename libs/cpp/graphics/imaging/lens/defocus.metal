#include <metal_stdlib>

#include "graphics/imaging/lens/defocus.h"
#include "graphics/shading/grid.h"
#include "graphics/shading/instantiation.h"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float depth_tolerance = 1e-4F;
constexpr constant float2 coarse_blend_radii(1.5F, 2.5F);

// --- [TYPES] ---------------------------------------------------------------------------

struct Layer_accumulators {
    metal::float3x4 front;
    metal::float3x4 back;
};

struct Defocus_reduction {
    float4 image;
    float radius;
    float2 weighted_inverse_depth;
};

struct Defocus_layers {
    float4 image;
    float4 foreground;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto inverse_depth(const float distance) -> float { return surface_depth(distance) ? 1.0F / distance : distance >= depth_background_limit ? 0.0F : NAN; }

inline auto finite_radius(const float value) -> float { return metal::isfinite(value) ? value : 0.0F; }

inline auto tilted_circle_of_confusion(const Defocus_radius record, const float depth, const float2 uv, const float height) -> float {
#pragma METAL fp math_mode(safe)
    const float inverse = inverse_depth(depth);
    const auto tilted = [&] {
        const float3 normal = float3(record.normal);
        const Ray sight = ray(record.projection, window_of(record.projection), uv * extent_of(record.projection));
        const float anchor = metal::fma(-normal.z, record.focus.residual, -normal.z * record.focus.distance - metal::dot(sight.origin, normal));
        const float focus = metal::max(0.0F, safe_div(metal::dot(sight.direction, normal), anchor * view_depth(record.projection, sight.direction)));
        const float focal = record.focus.focal_length;
        const auto optical = [&] {
            const float falloff = focus - inverse;
            const float aperture = record.focus.f_number * record.focus.sensor_height;
            const float travel = metal::max(1.0F - focal * focus, 0.0F);
            return safe_div(0.5F * focal * focal * height * falloff, aperture * travel, falloff == 0.0F ? 0.0F : metal::copysign(FLT_MAX, falloff));
        };
        return focal > 0.0F ? optical() : focus > 0.0F ? 1.0F - inverse / focus : inverse > 0.0F ? -FLT_MAX : 1.0F;
    };
    return metal::isfinite(inverse) ? tilted() : 0.0F;
}

template <typename Guide>
inline auto downsample_defocus(const uint2 position,
    const uint2 extent,
    const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radius,
    const Guide guide) -> Defocus_reduction {
    const uint2 size = texture_extent(source);
    const float2 scale = float2(size) / float2(extent);
    const Footprint covered((float2(position) + 0.5F) * scale, scale);
    const float sharpest = fold_footprint(covered, size, FLT_MAX, [&](const uint2 at, const float, const float held) {
        const float value = finite_radius(radius.read(at).r);
        return metal::abs(value) < metal::abs(held) || (value == -held && value < held) ? value : held;
    });
    const metal::float2x4 sum = fold_footprint(covered, size, metal::float2x4(0.0F), [&](const uint2 at, const float share, const metal::float2x4 held) {
        const float value = finite_radius(radius.read(at).r);
        const float weight = share / (1.0F + (value - sharpest) * (value - sharpest));
        const float inverse = guide(at);
        return held + weight * metal::float2x4(source.read(at), float4(value, 1.0F, metal::isfinite(inverse) ? float2(inverse, 1.0F) : float2(0.0F)));
    });
    const float4 weights = sum[1];
    return {sum[0] / weights.y, weights.x / (weights.y * scale.y), weights.zw};
}

static inline auto gather_defocus_layers(const metal::texture2d<float, metal::access::read> source,
    const metal::texture2d<float, metal::access::read> radii,
    const metal::texture2d<float, metal::access::read> extremes,
    constant Defocus_gather& record) -> Defocus_layers {
    const uint2 position = grid_position();
    const auto limited = [&](const float4 stored) { return metal::clamp(finite_radius(stored.r), -record.limit, record.limit); };
    const float own = limited(radii.read(position));
    const float4 scale = float4(record.channel_scale);
    const Lens_pupil pupil = record.pupil;
    const float2 stretch = float2(1.0F / pupil.iris.squeeze, 1.0F);
    const float2 axes = pupil.swirl == 0.0F ? stretch : float2(metal::max(stretch.x, stretch.y));
    const float2 support = axes * (metal::max(metal::max3(scale.x, scale.y, scale.z), scale.w) * pupil.iris.circumradius);
    const auto radius_of = [&](const float radius) { return int2(metal::clamp(metal::ceil(radius * support + 0.5F) - 1.0F, 0.0F, float(defocus_reach_limit))); };
    const auto border = record.border == metal_wrap_mode_code_black ? metal_wrap_mode_code_clamp : record.border;
    constexpr uint side = 2U * uint(defocus_reach_limit) + 1U;
    const auto nearest_foreground_radius = [&] {
        const int2 cells = int2(texture_extent(extremes));
        const float2 shrink = float2(cells) / float2(texture_extent(source));
        const float2 middle = shading::sample_position(position);
        const float2 reach = float2(radius_of(record.limit));
        const int2 first = int2(metal::floor((middle - reach) * shrink));
        const int2 last = int2(metal::floor((middle + reach) * shrink));
        const int2 low = border == metal_wrap_mode_code_clamp ? metal::max(first, 0) : first;
        const int2 high = border == metal_wrap_mode_code_clamp ? metal::min(last, cells - 1) : last;
        const uint2 count = uint2(high - low + 1);
        return fold(Steps<side * side>(count.x * count.y), 0.0F, [&](const uint index, const float held) {
            const int2 at = low + int2(uint2(index % count.x, index / count.x));
            return metal::min(held, limited(texel(extremes, at, border, border)));
        });
    };
    const float nearest = metal::is_null_texture(extremes) ? 0.0F : nearest_foreground_radius();
    const int2 reach = radius_of(metal::max(metal::abs(own), -nearest));
    const auto gather = [&] {
        const float2 frame = float2(texture_extent(source));
        const auto opening = lens_opening(pupil, field_offset(pixel_offset(position, frame), frame));
        const bool guided = !metal::is_null_texture(record.depth);
        const auto distance = [&](const int2 at) { return inverse_depth(texel(record.depth, at, border, border).r); };
        const float center_inverse_depth = guided ? distance(int2(position)) : NAN;
        const float2 inverse = safe_div(float2(1.0F), support);
        const float4 original = source.read(position);
        const uint2 span = uint2(2 * reach + 1);
        const Layer_accumulators total = fold(Steps<side * side>(span.x * span.y), Layer_accumulators{}, [&](const uint index, const Layer_accumulators held) {
            const int2 at = int2(uint2(index % span.x, index / span.x)) - reach;
            const int2 tapped = int2(position) + at;
            const float value = limited(texel(radii, tapped, border, border));
            const float separation = metal::length_squared(metal::max(metal::abs(float2(at)) - 0.5F, 0.0F) * inverse);
            const auto gathered = [&] {
                const bool is_center = metal::all(at == 0);
                const float diopter = is_center ? center_inverse_depth : guided ? distance(tapped) : NAN;
                const bool has_depth = present(float2(center_inverse_depth, diopter));
                const bool is_background = has_depth && diopter < center_inverse_depth * (1.0F - depth_tolerance);
                const bool is_occluded = value >= 0.0F && own <= 0.0F && (has_depth ? is_background : value > own);
                const float blur = metal::abs(value);
                const float spread = is_background ? metal::min(blur, metal::abs(own)) : blur;
                const float4 share = !is_occluded && separation <= spread * spread ? opening(-float2(at), spread * scale, metal::sign(value)) : float4(0.0F);
                const auto weighted_sample = [&] {
                    const float4 color = is_center ? original : texel(source, tapped, record.border, record.border);
                    const float4 weight = record.highlights == 0.0F ? share : share * highlight_weight(color, record.highlights);
                    return metal::float3x4(weight * color, weight, share);
                };
                return !metal::any(share > 0.0F) ? held : value < 0.0F ? Layer_accumulators{held.front + weighted_sample(), held.back} : Layer_accumulators{held.front, held.back + weighted_sample()};
            };
            return separation <= value * value ? gathered() : held;
        });
        const float4 front = safe_div(total.front[0], total.front[1], original);
        const float4 coverage = metal::saturate(total.front[2]);
        return Defocus_layers{metal::mix(safe_div(total.back[0], total.back[1], front), front, coverage), coverage.a * front};
    };
    return metal::any(reach > 0) ? gather() : Defocus_layers{source.read(position), float4(0.0F)};
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

// --- [RADIUS]

[[stitchable]] auto defocus_radius(const float4 color, const uint2 position, const uint2 extent, const device uchar* const step) -> float4 {
    const Defocus_radius record = parameters_of<Defocus_radius>(step);
    const float2 uv = shading::sample_position(position) / float2(extent);
    const float scale = varied(record.scale, uv);
    const auto relative = [&] {
        return metal::any(float3(record.normal) != 0.0F) ? tilted_circle_of_confusion(record, color.r, uv, float(extent.y)) : record.focus.radius(float(extent.y)) * record.focus.relative(color.r);
    };
    return float4(float3(scale != 0.0F ? metal::clamp(scale * relative(), -record.limit, record.limit) : 0.0F), 1.0F);
}

[[kernel]] void defocus_magnitude(metal::texture2d<float, metal::access::write> output [[texture(0)]], metal::texture2d<float, metal::access::read> radius [[texture(1)]]) {
    const uint2 position = grid_position();
    output.write(metal::abs(radius.read(position)), position);
}

[[kernel]] void defocus_limited(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> limit [[texture(2)]]) {
    const uint2 position = grid_position();
    const float signed_radius = finite_radius(radius.read(position).r);
    output.write(float4(metal::copysign(metal::min(metal::abs(signed_radius), limit.read(position).r), signed_radius)), position);
}

// --- [DOWNSAMPLING]

[[kernel]] void defocus_reduce(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radius [[texture(3)]]) {
    const uint2 position = grid_position();
    const Defocus_reduction sample = downsample_defocus(position, texture_extent(output), source, radius, [](const uint2) { return 0.0F; });
    output.write(sample.image, position);
    output_radius.write(float4(sample.radius), position);
}

[[kernel]] void defocus_reduce_guided(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> output_radius [[texture(1)]],
    metal::texture2d<float, metal::access::write> output_depth [[texture(2)]],
    metal::texture2d<float, metal::access::read> source [[texture(3)]],
    metal::texture2d<float, metal::access::read> radius [[texture(4)]],
    metal::texture2d<float, metal::access::read> depth [[texture(5)]]) {
    const uint2 position = grid_position();
    const Defocus_reduction sample = downsample_defocus(position, texture_extent(output), source, radius, [&](const uint2 at) { return inverse_depth(depth.read(at).r); });
    const float2 inverse = sample.weighted_inverse_depth;
    output.write(sample.image, position);
    output_radius.write(float4(sample.radius), position);
    output_depth.write(float4(inverse.x > 0.0F ? inverse.y / inverse.x : inverse.y > 0.0F ? INFINITY : NAN), position);
}

// --- [GATHER]

[[kernel]] void defocus_gather(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radii [[texture(2)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(3)]],
    constant Defocus_gather& record [[buffer(0)]]) {
    output.write(gather_defocus_layers(source, radii, extremes, record).image, grid_position());
}

[[kernel]] void defocus_layers(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> foreground [[texture(1)]],
    metal::texture2d<float, metal::access::read> source [[texture(2)]],
    metal::texture2d<float, metal::access::read> radii [[texture(3)]],
    metal::texture2d<float, metal::access::read> extremes [[texture(4)]],
    constant Defocus_gather& record [[buffer(0)]]) {
    const Defocus_layers layers = gather_defocus_layers(source, radii, extremes, record);
    output.write(layers.image, grid_position());
    foreground.write(layers.foreground, grid_position());
}

// --- [RESOLUTION]

[[kernel]] void defocus_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d<float, metal::access::read> radius [[texture(2)]],
    metal::texture2d<float, metal::access::sample> fine [[texture(3)]],
    metal::texture2d<float, metal::access::sample> wide [[texture(4)]],
    metal::texture2d<float, metal::access::sample> foreground [[texture(5)]],
    constant float4& channel_scale [[buffer(0)]]) {
    const uint2 position = grid_position();
    const float2 size = float2(texture_extent(output));
    const float2 uv = shading::sample_position(position) / size;
    const float own = finite_radius(radius.read(position).r);
    const float4 spread = metal::abs(own) * channel_scale / size.y;
    const float4 half_texels = 2.0F * spread * float(fine.get_height());
    const float4 sharp = metal::exp2(-half_texels * half_texels);
    const auto focused = [&] {
        const float4 front = own >= 0.0F && !metal::is_null_texture(foreground) ? cubic_bspline(foreground, uv) : float4(0.0F);
        return front + (1.0F - front.a) * source.read(position);
    };
    const auto blurred = [&] {
        const float4 broad = fine.get_height() == wide.get_height() ? float4(1.0F) : metal::smoothstep(float4(coarse_blend_radii.x), float4(coarse_blend_radii.y), spread * float(wide.get_height()));
        const float4 near_level = metal::any(broad < 1.0F) ? cubic_bspline(fine, uv) : float4(0.0F);
        const float4 far_level = metal::any(broad > 0.0F) ? cubic_bspline(wide, uv) : float4(0.0F);
        return metal::mix(near_level, far_level, broad);
    };
    const float4 detail = metal::any(sharp > 0.0F) ? focused() : float4(0.0F);
    output.write(metal::any(sharp < 1.0F) ? metal::mix(blurred(), detail, sharp) : detail, position);
}
