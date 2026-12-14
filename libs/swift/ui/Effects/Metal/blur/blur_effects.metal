#include <metal_stdlib>

#include "blur/blur.h"
#include "blur/coverage_field.h"
#include "graphics/effects/blur_surface.h"
#include "graphics/effects/effects.h"
#include "graphics/shading/sampling.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler corner_clamp(metal::coord::normalized, metal::address::clamp_to_edge);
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

[[gnu::always_inline]] static inline auto blur_sample(const metal::texture2d<float> image, const float2 uv, const float lod = 0.0F) -> float4 {
    const bool manual = is_function_constant_defined(blur_manual_filtering) && blur_manual_filtering;
    const auto level_sample = [&](const uint level) __attribute__((always_inline)) {
        const Blur_mip mip{image, level};
        const float2 size(mip.get_width(), mip.get_height());
        return bilinear(mip, uv * size, rasm_metal_wrap_mode_code_clamp, rasm_metal_wrap_mode_code_clamp);
    };
    const auto filtered = [&]() __attribute__((always_inline)) {
        const float low = metal::floor(lod);
        const float share = lod - low;
        const float4 finer = level_sample(uint(low));
        return share > 0.0F ? metal::mix(finer, level_sample(uint(low) + 1U), share) : finer;
    };
    return manual ? filtered() : lod > 0.0F ? image.sample(mip_clamp, uv, metal::level(lod)) : image.sample(linear_clamp, uv);
}

static inline auto blur_corners(const metal::texture2d<float> image, const float2 uv, const uint channel) -> float4 {
    return channel == 0U   ? image.gather(corner_clamp, uv, int2(0), metal::component::x)
           : channel == 1U ? image.gather(corner_clamp, uv, int2(0), metal::component::y)
           : channel == 2U ? image.gather(corner_clamp, uv, int2(0), metal::component::z)
                           : image.gather(corner_clamp, uv, int2(0), metal::component::w);
}

static inline auto blur_raster_coverage(const metal::texture2d<float> image, const float2 uv, const float2 extent, const shader_blur_image_field field) -> float {
    const float2 size = field.extent.zw;
    const float2 local = fitted_coverage_uv(uv, extent, size, float(field.fit)) * size - 0.5F;
    const auto interpolated = [&]() {
        const float2 corner = metal::floor(local);
        const float2 share = local - corner;
        const float2 low = (1.0F - share) * float2(corner >= 0.0F);
        const float2 high = share * float2(corner + 1.0F < size);
        const float4 weights = float4(low.x, high.x, high.x, low.x) * float4(high.y, high.y, low.y, low.y);
        const float4 corners = blur_corners(image, (field.extent.xy + corner + 1.0F) / float2(image.get_width(), image.get_height()), field.channel);
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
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

// --- [SURFACES]

struct Blur_surface {
    metal::texture2d<float> input;
    metal::texture2d<float> source;
    metal::texture2d<float> radius_field;
    shader_surface_blur_uniforms uniforms;
    uint4 aligned_crop;
    uint2 pixel;
    float2 uv;

    auto position() const -> float2 { return uv * uniforms.extent; }

    auto bounds() const -> float4 { return float4(0.0F, 0.0F, uniforms.extent); }

    auto texel() const -> float2 { return uniforms.extent / float2(input.get_width(), input.get_height()); }

    auto p3() const -> bool { return blur_p3(uniforms.source_encoding); }

    auto srgb(const float4 color) const -> float4 { return p3() ? float4(display_p3_to_srgb * color.rgb, color.a) : color; }

    auto raw() const -> float4 { return source.read(pixel + aligned_crop.xy); }

    auto original() const -> float4 { return aligned_crop.z != 0U ? blur_linear_source(raw(), uniforms.source_encoding) : blur_sample(source, uv); }

    auto copied() const -> float4 {
        return aligned_crop.z != 0U && uniforms.source_encoding == uniforms.destination_encoding ? raw() : blur_store_color(original(), p3(), uniforms.destination_encoding);
    }

    auto taps(const float lod = 0.0F) const {
        const auto sample = [image = input, extent = uniforms.extent, lod](const float2 point) __attribute__((always_inline)) { return blur_sample(image, point / extent, lod); };
        return blur_taps(sample, Blur_domain{bounds(), texel(), Blur_edge(uniforms.edge)});
    }

    auto spiral(const float reach, const float sigma, const float center_weight) const -> float4 {
        const float support = reach * metal::rsqrt(uniforms.taps) / uniforms.pixel_length;
        const float lod = metal::min(uniforms.max_lod, metal::log2(metal::max(1.0F, support)));
        return blur_spiral(taps(lod), Blur_footprint{position(), reach, uniforms.taps, sigma, center_weight});
    }
};

// --- [RADII]

struct Blur_unmasked_radius {
    static constexpr constant float least = 0.0F;

    static auto coverage(const Blur_surface) -> float { return 1.0F; }
};

struct Blur_zero_radius {
    static constexpr constant float least = 0.25F;

    static auto coverage(const Blur_surface) -> float { return 0.0F; }
};

struct Blur_field_radius {
    static constexpr constant float least = 0.25F;

    static auto coverage(const Blur_surface surface) -> float {
        const shader_surface_blur_uniforms uniforms = surface.uniforms;
        return uniforms.radius_field.extent.z > 0.0F ? coverage_value(blur_raster_coverage(surface.radius_field, surface.uv, uniforms.extent, uniforms.radius_field), uniforms.coverage.y)
                                                     : analytic_coverage(surface.position(), surface.bounds(), uniforms.geometry, uniforms.coverage);
    }
};

struct Blur_squircle_radius {
    static constexpr constant float least = 0.25F;

    static auto coverage(const Blur_surface surface) -> float {
        const shader_surface_blur_uniforms uniforms = surface.uniforms;
        return blur_mask_coverage(surface.position() - uniforms.parameters.yz * uniforms.extent, uniforms.extent, uniforms.geometry, uniforms.coverage.y > 0.5F);
    }
};

// --- [FILTERS]

struct Blur_spiral_filter {
    static constexpr constant bool p3 = true;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 { return surface.spiral(reach, 0.5F, 1.0F); }
};

struct Blur_backdrop_filter {
    static constexpr constant bool p3 = false;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 {
        return blur_tint(surface.srgb(reach >= 0.25F ? surface.spiral(reach, 0.55F, 1.2F) : surface.original()), surface.uniforms.parameters.y, surface.uniforms.tint);
    }
};

struct Blur_directional_filter {
    static constexpr constant bool p3 = true;

    static auto filtered(const Blur_surface surface, const float) -> float4 {
        const auto tap = [taps = surface.taps()](const float2 point) __attribute__((always_inline)) { return taps(point, 1.0F)[0]; };
        return blur_directional(tap, surface.position(), surface.bounds(), surface.uniforms.parameters, surface.uniforms.mode, surface.uniforms.taps);
    }
};

struct Blur_spectral_filter {
    static constexpr constant bool p3 = false;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 {
        const auto tap = [&, taps = surface.taps()](const float2 point) __attribute__((always_inline)) { return surface.srgb(taps(point, 1.0F)[0]); };
        return blur_spectral(tap, surface.position(), reach * bearing(surface.uniforms.parameters.y));
    }
};

struct Blur_gaussian_filter {
    static constexpr constant bool p3 = true;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 {
        const float2 direction = surface.uniforms.parameters.yz;
        const float texel = 1.0F / metal::max(metal::fast::length(direction / surface.texel()), FLT_MIN);
        return blur_gaussian(surface.taps(), Blur_footprint{surface.position(), reach, surface.uniforms.taps, surface.uniforms.parameters.w, 1.0F}, Blur_axis{direction, texel, 2.0F});
    }
};

struct Blur_karis_filter {
    static constexpr constant bool p3 = true;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 {
        const auto response = [&](const float4 color) { return surface.uniforms.mode != 0U ? karis_weight(surface.srgb(color)) : 1.0F; };
        return blur_karis(surface.taps(), surface.position(), float2(reach), response);
    }
};

template <bool Upsample>
struct Blur_kawase_filter {
    static constexpr constant bool p3 = true;

    static auto filtered(const Blur_surface surface, const float reach) -> float4 { return blur_kawase<Upsample>(surface.taps(), surface.position(), float2(reach)); }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <uint Taps>
[[kernel]] void blur_pyramid(metal::texture2d<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_uniforms& uniforms [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const auto sample = [&](const float2 point, const float weight) { return metal::float2x4(weight * float4(input.sample(linear_clamp, point)), float4(weight)); };
    const auto response = [&](const float4 color) { return (uniforms.flags & shader_blur_flags_no_karis) == 0U ? karis_weight(color) : 1.0F; };
    const float4 sampled = Taps == 13U ? blur_karis(sample, uv, texel_size, response) : blur_kawase<Taps == 8U>(sample, uv, (1.0F + uniforms.radius) * texel_size);
    output.write(half4(sampled), gid);
}

template [[host_name("blur_karis_downsample")]] [[kernel]] decltype(blur_pyramid<13U>) blur_pyramid<13U>;
template [[host_name("blur_kawase_downsample")]] [[kernel]] decltype(blur_pyramid<5U>) blur_pyramid<5U>;
template [[host_name("blur_kawase_upsample")]] [[kernel]] decltype(blur_pyramid<8U>) blur_pyramid<8U>;

[[kernel]] void blur_import_source(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant uint4& crop_transfer [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(blur_linear_source(input.read(gid + crop_transfer.xy), crop_transfer.z), gid);
}

template <typename Filter, typename Radius>
[[kernel]] void blur_surface(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float> input [[texture(1)]],
    metal::texture2d<float> radius_field [[texture(2)]],
    metal::texture2d<float> application_mask [[texture(3)]],
    metal::texture2d<float> source_image [[texture(4)]],
    constant shader_surface_blur_uniforms& uniforms [[buffer(0)]],
    constant uint4& aligned_crop [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const Blur_surface surface{input, source_image, radius_field, uniforms, aligned_crop, gid, uv};
    const float mask = uniforms.application_mask.extent.z > 0.0F ? blur_raster_coverage(application_mask, uv, uniforms.extent, uniforms.application_mask) : 1.0F;
    const float reach = mask > 0.0F ? uniforms.parameters.x * Radius::coverage(surface) : 0.0F;
    const auto masked = [&](const float4 filtered) { return mask >= 1.0F ? filtered : metal::mix(Filter::p3 ? surface.original() : surface.srgb(surface.original()), filtered, mask); };
    const auto rendered = [&]() { return blur_store_color(masked(Filter::filtered(surface, reach)), Filter::p3 && surface.p3(), uniforms.destination_encoding); };
    output.write(mask > 0.0F && reach >= Radius::least ? rendered() : surface.copied(), gid);
}

template [[host_name("blur_surface_copy")]] [[kernel]] decltype(blur_surface<Blur_spiral_filter, Blur_zero_radius>) blur_surface<Blur_spiral_filter, Blur_zero_radius>;
template [[host_name("blur_surface_field")]] [[kernel]] decltype(blur_surface<Blur_spiral_filter, Blur_field_radius>) blur_surface<Blur_spiral_filter, Blur_field_radius>;
template [[host_name("blur_surface_squircle")]] [[kernel]] decltype(blur_surface<Blur_spiral_filter, Blur_squircle_radius>) blur_surface<Blur_spiral_filter, Blur_squircle_radius>;
template [[host_name("blur_surface_backdrop")]] [[kernel]] decltype(blur_surface<Blur_backdrop_filter, Blur_unmasked_radius>) blur_surface<Blur_backdrop_filter, Blur_unmasked_radius>;
template [[host_name("blur_surface_directional")]] [[kernel]] decltype(blur_surface<Blur_directional_filter, Blur_unmasked_radius>) blur_surface<Blur_directional_filter, Blur_unmasked_radius>;
template [[host_name("blur_surface_spectral")]] [[kernel]] decltype(blur_surface<Blur_spectral_filter, Blur_unmasked_radius>) blur_surface<Blur_spectral_filter, Blur_unmasked_radius>;
template [[host_name("blur_surface_gaussian")]] [[kernel]] decltype(blur_surface<Blur_gaussian_filter, Blur_unmasked_radius>) blur_surface<Blur_gaussian_filter, Blur_unmasked_radius>;
template [[host_name("blur_surface_karis")]] [[kernel]] decltype(blur_surface<Blur_karis_filter, Blur_unmasked_radius>) blur_surface<Blur_karis_filter, Blur_unmasked_radius>;
template [[host_name("blur_surface_downsample")]] [[kernel]] decltype(blur_surface<Blur_kawase_filter<false>, Blur_unmasked_radius>) blur_surface<Blur_kawase_filter<false>, Blur_unmasked_radius>;
template [[host_name("blur_surface_upsample")]] [[kernel]] decltype(blur_surface<Blur_kawase_filter<true>, Blur_unmasked_radius>) blur_surface<Blur_kawase_filter<true>, Blur_unmasked_radius>;
