#include <metal_stdlib>

#include "blur.h"
#include "blur_surface.h"
#include "coverage_field.h"
#include "effects.h"
#include "graphics/shading/sampling.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum class Blur_operation {
    copy,
    field,
    squircle,
    backdrop,
    directional,
    spectral,
    gaussian,
    karis,
    downsample,
    upsample,
};

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler mip_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

constant bool blur_manual_filtering [[function_constant(0)]];

}

// --- [MODELS] --------------------------------------------------------------------------

struct Blur_mip {
    metal::texture2d<float> image;
    uint level;

    auto get_width() const -> uint { return image.get_width(level); }

    auto get_height() const -> uint { return image.get_height(level); }

    auto read(const uint2 point) const -> float4 { return image.read(point, level); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto blur_sample(const metal::texture2d<float> image, const float2 uv, const float lod = 0.0F) -> float4 {
    const bool manual = is_function_constant_defined(blur_manual_filtering) && blur_manual_filtering;
    const auto level_sample = [&](const uint level) {
        const Blur_mip mip{image, level};
        const float2 size(mip.get_width(), mip.get_height());
        return bilinear(mip, uv * size, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
    };
    const auto filtered = [&]() {
        const float low = metal::floor(lod);
        const float share = lod - low;
        const float4 finer = level_sample(uint(low));
        return share > 0.0F ? metal::mix(finer, level_sample(uint(low) + 1U), share) : finer;
    };
    return manual ? filtered() : lod > 0.0F ? image.sample(mip_clamp, uv, metal::level(lod)) : image.sample(linear_clamp, uv);
}

static inline auto blur_raster_coverage(const metal::texture2d<float, metal::access::read> image, const float2 uv, const float2 extent, const shader_blur_image_field field) -> float {
    const float2 local = fitted_coverage_uv(uv, extent, field.extent.zw, float(field.fit)) * field.extent.zw - 0.5F;
    const auto interpolate = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const auto tap = [&](const float2 offset) {
            const float2 point = corner + offset;
            const bool inside = metal::all(point >= 0.0F) && metal::all(point < field.extent.zw);
            return inside ? float2(image.read(uint2(field.extent.xy + point))[field.channel], 1.0F) : float2(0.0F);
        };
        const float2 sample = metal::mix(metal::mix(tap(float2(0.0F)), tap(float2(1.0F, 0.0F)), share.x), metal::mix(tap(float2(0.0F, 1.0F)), tap(float2(1.0F)), share.x), share.y);
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? sample.y * metal::smoothstep(-edge, edge, -sample.x / metal::max(sample.y, FLT_MIN)) : metal::saturate(sample.x);
    };
    return metal::all(local > -1.0F) && metal::all(local < field.extent.zw) ? interpolate() : 0.0F;
}

static inline auto blur_p3(const uint encoding) -> bool { return encoding == 1U || encoding == 2U; }

static inline auto blur_linear_source(const float4 color, const uint encoding) -> float4 {
    return encoding >= 2U ? premultiply(float4(display_decoded(unpremultiply(color).rgb, 3U), color.a)) : color;
}

static inline auto blur_store_color(const float4 color, const bool p3, const uint encoding) -> float4 {
    const float3 native = blur_p3(encoding) == p3 ? color.rgb : (p3 ? display_p3_to_srgb : srgb_to_display_p3) * color.rgb;
    const float4 associated(native, color.a);
    return encoding >= 2U ? premultiply(float4(display_encoded(unpremultiply(associated).rgb, 3U), color.a)) : associated;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

template <uint Taps>
[[kernel]] void blur_pyramid(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
#pragma METAL fp math_mode(fast)
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const auto sample = [&](const float2 point, const float weight) { return metal::float2x4(weight * float4(input.sample(linear_clamp, point)), float4(weight)); };
    const auto response = [&](const float4 color) { return (uniforms.flags & shader_blur_flags_no_karis) == 0U ? karis_weight(color) : 1.0F; };
    const float4 sampled = Taps == 13U ? blur_karis(sample, uv, texel_size, response) : blur_kawase<Taps == 8U>(sample, uv, (1.0F + uniforms.radius) * texel_size);
    output.write(half4(sampled), gid);
}

template [[host_name("blur_karis_downsample")]] [[kernel]] void blur_pyramid<13U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);
template [[host_name("blur_kawase_downsample")]] [[kernel]] void blur_pyramid<5U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);
template [[host_name("blur_kawase_upsample")]] [[kernel]] void blur_pyramid<8U>(metal::texture2d<half, metal::access::write>, metal::texture2d<half>, constant shader_blur_uniforms&, uint2);

[[kernel]] void blur_import_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint4& crop_transfer [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(blur_linear_source(input.read(gid + crop_transfer.xy), crop_transfer.z), gid);
}

template <Blur_operation Operation>
[[kernel]] void blur_surface(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float, metal::access::read> radius_field [[texture(2)]],
    metal::texture2d<float, metal::access::read> application_mask [[texture(3)]],
    metal::texture2d<float> source_image [[texture(4)]],
    constant shader_surface_blur_uniforms& uniforms [[buffer(0)]],
    constant uint4& aligned_crop [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const uint2 dimensions(output.get_width(), output.get_height());
    const float2 extent = uniforms.extent;
    const float2 uv = (float2(gid) + 0.5F) / float2(dimensions);
    const float2 position = uv * extent;
    const float4 bounds(0.0F, 0.0F, extent.x, extent.y);
    const Blur_domain domain{bounds, Blur_edge(uniforms.edge)};
    const auto sample = [&](const float2 point) __attribute__((always_inline)) { return blur_sample(input, point / extent); };
    const bool aligned = aligned_crop.z != 0U;
    const auto raw = [&]() { return source_image.read(gid + aligned_crop.xy); };
    const auto original = [&]() { return aligned ? blur_linear_source(raw(), uniforms.source_encoding) : blur_sample(source_image, uv); };
    const float mask = Operation != Blur_operation::copy && uniforms.application_mask.extent.z > 0.0F ? blur_raster_coverage(application_mask, uv, extent, uniforms.application_mask) : 1.0F;
    constexpr bool variable = Operation == Blur_operation::field || Operation == Blur_operation::squircle;
    const auto radius_coverage = [&]() {
        if constexpr (Operation == Blur_operation::field) {
            const auto raster = [&]() { return coverage_value(blur_raster_coverage(radius_field, uv, extent, uniforms.radius_field), uniforms.coverage.y); };
            return uniforms.radius_field.extent.z > 0.0F ? raster() : analytic_coverage(position, bounds, uniforms.geometry, uniforms.coverage);
        } else if constexpr (Operation == Blur_operation::squircle) {
            return blur_mask_coverage(position - uniforms.parameters.yz * extent, extent, uniforms.geometry, uniforms.coverage.y > 0.5F);
        } else {
            return 1.0F;
        }
    };
    const float reach = mask > 0.0F ? uniforms.parameters.x * radius_coverage() : 0.0F;
    const bool identity = Operation == Blur_operation::copy || mask <= 0.0F || (variable && reach < 0.25F);
    const bool source_p3 = blur_p3(uniforms.source_encoding);
    constexpr bool uses_srgb = Operation == Blur_operation::backdrop || Operation == Blur_operation::spectral;
    const auto to_working = [&](const float4 color) { return uses_srgb && source_p3 ? float4(display_p3_to_srgb * color.rgb, color.a) : color; };
    const auto evaluated = [&]() -> float4 {
        if constexpr (Operation == Blur_operation::copy) {
            return original();
        } else if constexpr (Operation == Blur_operation::gaussian) {
            const float2 direction = uniforms.parameters.yz;
            const float2 grid = float2(input.get_width(), input.get_height()) / extent;
            const float spacing = 1.0F / metal::max(metal::fast::length(grid * direction), FLT_MIN);
            const Blur_footprint footprint{position, reach, uniforms.taps, uniforms.parameters.w, 1.0F};
            return blur_gaussian(blur_taps(sample, domain), footprint, float3(direction, spacing));
        } else if constexpr (Operation == Blur_operation::karis || Operation == Blur_operation::downsample || Operation == Blur_operation::upsample) {
            const auto tap = blur_taps(sample, domain);
            const float2 spacing(uniforms.parameters.x);
            if constexpr (Operation == Blur_operation::karis) {
                const auto response = [&](const float4 color) {
                    const float3 rgb = source_p3 ? display_p3_to_srgb * color.rgb : color.rgb;
                    return uniforms.mode != 0U ? karis_weight(float4(rgb, color.a)) : 1.0F;
                };
                return blur_karis(tap, position, spacing, response);
            } else {
                return blur_kawase<Operation == Blur_operation::upsample>(tap, position, spacing);
            }
        } else if constexpr (Operation == Blur_operation::directional || Operation == Blur_operation::spectral) {
            const auto bounded = blur_taps(sample, domain);
            const auto tap = [&](const float2 point) { return to_working(bounded(point, 1.0F)[0]); };
            if constexpr (Operation == Blur_operation::directional) {
                return blur_directional(tap, position, bounds, uniforms.parameters, uniforms.mode, uniforms.taps);
            } else {
                return blur_spectral(tap, position, reach * bearing(uniforms.parameters.y));
            }
        } else {
            const auto blurred = [&]() {
                const float support = reach * metal::rsqrt(uniforms.taps) / uniforms.pixel_length;
                const float lod = metal::min(uniforms.max_lod, metal::log2(metal::max(1.0F, support)));
                const auto mip = [&](const float2 point) __attribute__((always_inline)) { return blur_sample(input, point / extent, lod); };
                const bool backdrop = Operation == Blur_operation::backdrop;
                return blur_spiral(blur_taps(mip, domain), Blur_footprint{position, reach, uniforms.taps, backdrop ? 0.55F : 0.5F, backdrop ? 1.2F : 1.0F});
            };
            const float4 color = to_working(reach >= 0.25F ? blurred() : original());
            return Operation == Blur_operation::backdrop ? blur_tint(color, uniforms.parameters.y, uniforms.tint) : color;
        }
    };
    const auto render = [&]() {
        const float4 color = identity ? original() : mask >= 1.0F ? evaluated() : metal::mix(to_working(original()), evaluated(), mask);
        return blur_store_color(color, source_p3 && (identity || !uses_srgb), uniforms.destination_encoding);
    };
    const bool exact = identity && aligned && uniforms.source_encoding == uniforms.destination_encoding;
    output.write(exact ? raw() : render(), gid);
}

template [[host_name("blur_surface_copy")]] [[kernel]] decltype(blur_surface<Blur_operation::copy>) blur_surface<Blur_operation::copy>;
template [[host_name("blur_surface_field")]] [[kernel]] decltype(blur_surface<Blur_operation::field>) blur_surface<Blur_operation::field>;
template [[host_name("blur_surface_squircle")]] [[kernel]] decltype(blur_surface<Blur_operation::squircle>) blur_surface<Blur_operation::squircle>;
template [[host_name("blur_surface_backdrop")]] [[kernel]] decltype(blur_surface<Blur_operation::backdrop>) blur_surface<Blur_operation::backdrop>;
template [[host_name("blur_surface_directional")]] [[kernel]] decltype(blur_surface<Blur_operation::directional>) blur_surface<Blur_operation::directional>;
template [[host_name("blur_surface_spectral")]] [[kernel]] decltype(blur_surface<Blur_operation::spectral>) blur_surface<Blur_operation::spectral>;
template [[host_name("blur_surface_gaussian")]] [[kernel]] decltype(blur_surface<Blur_operation::gaussian>) blur_surface<Blur_operation::gaussian>;
template [[host_name("blur_surface_karis")]] [[kernel]] decltype(blur_surface<Blur_operation::karis>) blur_surface<Blur_operation::karis>;
template [[host_name("blur_surface_downsample")]] [[kernel]] decltype(blur_surface<Blur_operation::downsample>) blur_surface<Blur_operation::downsample>;
template [[host_name("blur_surface_upsample")]] [[kernel]] decltype(blur_surface<Blur_operation::upsample>) blur_surface<Blur_operation::upsample>;
