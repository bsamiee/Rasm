#include <metal_stdlib>

#include "blur/blur.h"
#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler corner_clamp(metal::coord::normalized, metal::address::clamp_to_edge);
constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler mip_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

}

// --- [TYPES] ---------------------------------------------------------------------------

enum class Blur_pass { karis, downsample, upsample };

// --- [OPERATIONS] ----------------------------------------------------------------------

template <typename Tap, typename Response>
[[gnu::always_inline]] static inline auto blur_stage(const Blur_pass pass, const Tap tap, const float2 position, const float2 spacing, const Response response) -> float4 {
    switch (pass) {
    case Blur_pass::karis:
        return blur_karis(tap, position, spacing, response);
    case Blur_pass::downsample:
        return blur_kawase<false>(tap, position, spacing);
    case Blur_pass::upsample:
        return blur_kawase<true>(tap, position, spacing);
    }
}

[[gnu::always_inline]] static inline auto blur_sample(const metal::texture2d<float> image, const float2 uv, const float lod = 0.0F) -> float4 {
    return lod > 0.0F ? image.sample(mip_clamp, uv, metal::level(lod)) : image.sample(linear_clamp, uv);
}

static inline auto blur_corners(const metal::texture2d<float> image, const float2 uv, const shader_texture_channel channel) -> float4 {
    switch (channel) {
    case shader_texture_channel_red:
        return image.gather(corner_clamp, uv, int2(0), metal::component::x);
    case shader_texture_channel_green:
        return image.gather(corner_clamp, uv, int2(0), metal::component::y);
    case shader_texture_channel_blue:
        return image.gather(corner_clamp, uv, int2(0), metal::component::z);
    case shader_texture_channel_alpha:
        return image.gather(corner_clamp, uv, int2(0), metal::component::w);
    }
}

static inline auto blur_raster_coverage(const metal::texture2d<float> image, const float2 uv, const float2 extent, const shader_blur_raster field) -> float {
    const float2 size = field.extent.zw;
    const float2 local = fitted_coverage_uv(field.fit, uv, extent, size) * size - 0.5F;
    const auto interpolated = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const float2 low = (1.0F - share) * float2(corner >= 0.0F);
        const float2 high = share * float2(corner + 1.0F < size);
        const float4 weights = float4(low.x, high.x, high.x, low.x) * float4(high.y, high.y, low.y, low.y);
        const float4 corners = blur_corners(image, (field.extent.xy + corner + 1.0F) / float2(texture_extent(image)), field.channel);
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
}

static inline auto blur_linear_source(const float4 color, const metal_display_encoding encoding) -> float4 {
    return transferred(encoding) ? map_unpremultiplied(color, [](const float3 rgb) { return srgb_decoded(rgb); }) : color;
}

static inline auto blur_store_color(const float4 color, const bool p3, const metal_display_encoding encoding) -> float4 {
    const float3 native = wide_gamut(encoding) == p3 ? color.rgb : (p3 ? display_p3_to_srgb : srgb_to_display_p3) * color.rgb;
    const float4 associated(native, color.a);
    return transferred(encoding) ? map_unpremultiplied(associated, [](const float3 rgb) { return srgb_encoded(rgb); }) : associated;
}

// --- [SURFACES]

struct Blur_surface {
    shader_surface_blur frame;
    metal::texture2d<float> input;
    metal::texture2d<float> source;
    metal::texture2d<float> radius_field;
    uint2 pixel;
    float2 uv;
    float mask;

    auto position() const -> float2 { return uv * frame.extent; }

    auto bounds() const -> float4 { return float4(0.0F, 0.0F, frame.extent); }

    auto place() const -> Coverage_place { return {bounds(), position(), frame.pixel_length, p3() ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb, {}}; }

    auto texel(const uint level = 0U) const -> float2 { return frame.extent / float2(texture_extent(input, level)); }

    auto p3() const -> bool { return wide_gamut(frame.source_encoding); }

    auto srgb(const float4 color) const -> float4 { return p3() ? float4(display_p3_to_srgb * color.rgb, color.a) : color; }

    auto raw() const -> float4 { return source.read(pixel + frame.origin); }

    auto original() const -> float4 { return frame.aligned != 0U ? blur_linear_source(raw(), frame.source_encoding) : blur_sample(source, uv); }

    auto copied() const -> float4 { return frame.aligned != 0U && frame.source_encoding == frame.destination_encoding ? raw() : blur_store_color(original(), p3(), frame.destination_encoding); }

    auto rendered(const float4 color, const bool native = true) const -> float4 {
        const float4 masked = mask >= 1.0F ? color : metal::mix(native ? original() : srgb(original()), color, mask);
        return blur_store_color(masked, native && p3(), frame.destination_encoding);
    }

    auto taps(const shader_blur_edge edge, const uint level = 0U) const {
        const auto sample = [image = input, extent = frame.extent, level](const float2 point) __attribute__((always_inline)) { return blur_sample(image, point / extent, float(level)); };
        return blur_taps(sample, Blur_domain{bounds(), texel(level), edge});
    }

    auto smoothed(const float sigma, const shader_blur_edge edge) const -> float4 {
        const float radius = sigma / frame.pixel_length;
        const float variance = radius * radius;
        const float lod = metal::min(frame.max_lod, 0.5F * metal::fast::log2(metal::max(1.0F, (12.0F * variance + 1.0F) / 5.0F)));
        const uint lower = uint(metal::floor(lod));
        const auto reconstructed = [&](const uint level) __attribute__((always_inline)) { return blur_cubic(taps(edge, level), uv * float2(texture_extent(input, level)) - 0.5F, texel(level)); };
        const float4 smooth = reconstructed(lower);
        const float blend = (metal::fast::exp2(2.0F * (lod - float(lower))) - 1.0F) / 3.0F;
        return variance < 1.0F / 3.0F ? metal::mix(original(), smooth, 3.0F * variance) : blend > 0.0F ? metal::mix(smooth, reconstructed(lower + 1U), blend) : smooth;
    }

    auto draw(const uint) const -> float4 { return copied(); }

    auto draw(const shader_field_blur record) const -> float4 {
        const shader_blur_raster raster = frame.radius_field;
        const shader_varying radius = record.radius;
        const auto rastered = [&] { return coverage_value(radius.coverage, blur_raster_coverage(radius_field, uv, frame.extent, raster)); };
        const float reach = metal::abs(raster.extent.z > 0.0F ? varied(radius.value, radius.least, rastered()) : varied(radius, place(), [&] { return half4(original()); }));
        return reach >= 0.25F ? rendered(smoothed(reach * 0.5F, record.edge)) : copied();
    }

    auto draw(const shader_backdrop_blur record) const -> float4 {
        const auto filtered = [&] { return record.radius >= 0.25F ? smoothed(record.radius * record.falloff, shader_blur_edge_normalize) : original(); };
        return record.radius >= 0.0F ? rendered(blur_tint(srgb(filtered()), record, frame.tint), false) : copied();
    }

    auto draw(const shader_directional_blur record) const -> float4 {
        const float2 axis = blur_direction(record, position(), bounds());
        return record.radius >= 0.0F ? rendered(blur_streak(taps(record.edge), position(), axis, frame.pixel_length, record.taper, record.taps)) : copied();
    }

    auto draw(const shader_spectral_blur record) const -> float4 {
        const auto sample = taps(record.edge);
        const auto converted = [&](const float2 point, const float weight) __attribute__((always_inline)) {
            const auto pair = sample(point, weight);
            return metal::float2x4(srgb(pair[0]), pair[1]);
        };
        return present(record.axis) ? rendered(blur_spectral(converted, position(), record.axis, frame.pixel_length, record.taps), false) : copied();
    }

    auto draw(const shader_gaussian_blur record) const -> float4 {
        const float step = 1.0F / metal::max(metal::fast::length(record.direction / texel()), FLT_MIN);
        const Blur_footprint footprint{position(), record.radius, record.taps, record.sigma};
        return record.radius >= 0.0F ? rendered(blur_gaussian(taps(record.edge), footprint, Blur_axis{record.direction, step, 2.0F})) : copied();
    }

    auto draw(const shader_blur_stage record, const Blur_pass pass) const -> float4 {
        const auto response = [&](const float4 color) { return record.karis != 0U ? karis_weight(srgb(color)) : 1.0F; };
        return record.radius >= 0.0F ? rendered(blur_stage(pass, taps(frame.edge), position(), float2(record.radius), response)) : copied();
    }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <Blur_pass Pass>
[[kernel]] void blur_pyramid(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_stage& stage [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const float2 texel_size = 1.0F / float2(texture_extent(input));
    const auto sample = [&](const float2 point, const float weight) { return metal::float2x4(weight * float4(input.sample(linear_clamp, point)), float4(weight)); };
    const auto response = [&](const float4 color) { return stage.karis != 0U ? karis_weight(color) : 1.0F; };
    const float2 spacing = Pass == Blur_pass::karis ? texel_size : (1.0F + stage.radius) * texel_size;
    output.write(half4(blur_stage(Pass, sample, uv, spacing, response)), gid);
}

INSTANTIATE_KERNEL("blur_karis_downsample", blur_pyramid, Blur_pass::karis);
INSTANTIATE_KERNEL("blur_kawase_downsample", blur_pyramid, Blur_pass::downsample);
INSTANTIATE_KERNEL("blur_kawase_upsample", blur_pyramid, Blur_pass::upsample);

[[kernel]] void blur_import_source(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_blur_import& source [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(blur_linear_source(input.read(gid + source.origin), source.encoding), gid);
}

[[kernel]] void blur_resolve(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant metal_display_encoding& source [[buffer(0)]],
    constant metal_display_encoding& target [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(blur_store_color(input.read(gid), wide_gamut(source), target), gid);
}

[[kernel]] void bokeh_radius(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& radius [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 point = (float2(gid) + 0.5F) * frame.pixel;
    const float2 extent = float2(texture_extent(output)) * frame.pixel;
    const Coverage_place at{float4(0.0F, 0.0F, extent), point, frame.pixel, frame.encoding, image};
    const float spread = metal::abs(varied(radius, at, [&] { return source.read(gid); })) / frame.pixel;
    output.write(float4(spread), gid);
}

template <typename Record, Blur_pass... Pass>
[[kernel]] void blur_surface(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> input [[texture(1)]],
    const metal::texture2d<float> radius_field [[texture(2)]],
    const metal::texture2d<float> application_mask [[texture(3)]],
    const metal::texture2d<float> source_image [[texture(4)]],
    constant shader_surface_blur& frame [[buffer(0)]],
    const device Record* const record [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(texture_extent(output));
    const float mask = frame.application_mask.extent.z > 0.0F ? blur_raster_coverage(application_mask, uv, frame.extent, frame.application_mask) : 1.0F;
    const Blur_surface surface{frame, input, source_image, radius_field, gid, uv, mask};
    const auto copied = [&] { return surface.copied(); };
    const auto drawn = [&](const Record value) { return surface.draw(value, Pass...); };
    output.write(mask > 0.0F ? load_record<Record>(record, frame.size, copied, drawn) : copied(), gid);
}

INSTANTIATE_KERNEL("blur_surface_copy", blur_surface, uint);
INSTANTIATE_KERNEL("blur_surface_field", blur_surface, shader_field_blur);
INSTANTIATE_KERNEL("blur_surface_backdrop", blur_surface, shader_backdrop_blur);
INSTANTIATE_KERNEL("blur_surface_directional", blur_surface, shader_directional_blur);
INSTANTIATE_KERNEL("blur_surface_spectral", blur_surface, shader_spectral_blur);
INSTANTIATE_KERNEL("blur_surface_gaussian", blur_surface, shader_gaussian_blur);
INSTANTIATE_KERNEL("blur_surface_karis", blur_surface, shader_blur_stage, Blur_pass::karis);
INSTANTIATE_KERNEL("blur_surface_downsample", blur_surface, shader_blur_stage, Blur_pass::downsample);
INSTANTIATE_KERNEL("blur_surface_upsample", blur_surface, shader_blur_stage, Blur_pass::upsample);
