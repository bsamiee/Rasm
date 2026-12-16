#include <metal_stdlib>

#include "blur/blur.h"
#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/optics.h"

// --- [CONSTANTS] -----------------------------------------------------------------------

namespace {

constexpr metal::sampler corner_clamp(metal::coord::normalized, metal::address::clamp_to_edge);
constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler mip_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
        const float4 corners = blur_corners(image, (field.extent.xy + corner + 1.0F) / float2(image.get_width(), image.get_height()), field.channel);
        const float value = metal::dot(corners, weights);
        const float covered = metal::dot(weights, float4(1.0F));
        const float edge = field.feather * 0.5F;
        return edge > 0.0F ? covered * metal::smoothstep(-edge, edge, -value / metal::max(covered, FLT_MIN)) : metal::saturate(value);
    };
    return metal::all(local > -1.0F) && metal::all(local < size) ? interpolated() : 0.0F;
}

static inline auto blur_linear_source(const float4 color, const rasm_metal_display_encoding encoding) -> float4 {
    return transferred(encoding) ? map_unpremultiplied(color, [](const float3 rgb) { return srgb_decoded(rgb); }) : color;
}

static inline auto blur_store_color(const float4 color, const bool p3, const rasm_metal_display_encoding encoding) -> float4 {
    const float3 native = wide_gamut(encoding) == p3 ? color.rgb : (p3 ? display_p3_to_srgb : srgb_to_display_p3) * color.rgb;
    const float4 associated(native, color.a);
    return transferred(encoding) ? map_unpremultiplied(associated, [](const float3 rgb) { return srgb_encoded(rgb); }) : associated;
}

// --- [SURFACES]

struct Blur_surface {
    metal::texture2d<float> input;
    metal::texture2d<float> source;
    metal::texture2d<float> radius_field;
    shader_surface_blur frame;
    uint2 pixel;
    float2 uv;

    auto position() const -> float2 { return uv * frame.extent; }

    auto bounds() const -> float4 { return float4(0.0F, 0.0F, frame.extent); }

    auto place() const -> Coverage_place {
        return {bounds(), position(), frame.pixel_length, p3() ? rasm_metal_display_encoding_linear_display_p3 : rasm_metal_display_encoding_linear_srgb, {}};
    }

    auto texel() const -> float2 { return frame.extent / float2(input.get_width(), input.get_height()); }

    auto p3() const -> bool { return wide_gamut(frame.source_encoding); }

    auto srgb(const float4 color) const -> float4 { return p3() ? float4(display_p3_to_srgb * color.rgb, color.a) : color; }

    auto raw() const -> float4 { return source.read(pixel + frame.origin); }

    auto original() const -> float4 { return frame.aligned != 0U ? blur_linear_source(raw(), frame.source_encoding) : blur_sample(source, uv); }

    auto copied() const -> float4 { return frame.aligned != 0U && frame.source_encoding == frame.destination_encoding ? raw() : blur_store_color(original(), p3(), frame.destination_encoding); }

    auto taps(const shader_blur_edge edge, const float lod = 0.0F) const {
        const auto sample = [image = input, extent = frame.extent, lod](const float2 point) __attribute__((always_inline)) { return blur_sample(image, point / extent, lod); };
        return blur_taps(sample, Blur_domain{bounds(), texel(), edge});
    }

    auto colors() const {
        return [tap = taps(shader_blur_edge_transparent)](const float2 point) __attribute__((always_inline)) { return tap(point, 1.0F)[0]; };
    }

    auto spiral(const float reach, const float taps_count, const shader_blur_edge edge, const float sigma, const float center_weight) const -> float4 {
        const float support = reach * metal::rsqrt(taps_count) / frame.pixel_length;
        const float lod = metal::min(frame.max_lod, metal::log2(metal::max(1.0F, support)));
        return blur_spiral(taps(edge, lod), Blur_footprint{position(), reach, taps_count, sigma, center_weight});
    }
};

// --- [METHODS]

struct Copied {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.25F;
    uint record;

    auto reach(const Blur_surface) const -> float { return 0.0F; }

    auto filtered(const Blur_surface surface, const float) const -> float4 { return surface.original(); }
};

struct Field {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.25F;
    shader_field_blur record;

    auto reach(const Blur_surface surface) const -> float {
        const shader_blur_raster raster = surface.frame.radius_field;
        const shader_varying radius = record.radius;
        const auto rastered = [&] { return coverage_value(radius.coverage, blur_raster_coverage(surface.radius_field, surface.uv, surface.frame.extent, raster)); };
        return metal::abs(raster.extent.z > 0.0F ? varied(radius.value, radius.least, rastered()) : varied(radius, surface.place(), [&] { return half4(surface.original()); }));
    }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 { return surface.spiral(radius, record.taps, record.edge, 0.5F, 1.0F); }
};

struct Squircle {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.25F;
    shader_mask_blur record;

    auto reach(const Blur_surface surface) const -> float { return record.radius * blur_mask_coverage(record, surface.position(), surface.bounds()); }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 { return surface.spiral(radius, record.taps, shader_blur_edge_transparent, 0.5F, 1.0F); }
};

struct Backdrop {
    static constexpr constant bool native = false;
    static constexpr constant float least = 0.0F;
    shader_backdrop_blur record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 {
        return blur_tint(surface.srgb(radius >= 0.25F ? surface.spiral(radius, record.taps, shader_blur_edge_transparent, 0.55F, 1.2F) : surface.original()), record.saturation, surface.frame.tint);
    }
};

struct Directional {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.0F;
    shader_directional_blur record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float) const -> float4 { return blur_directional(surface.colors(), record, surface.position(), surface.bounds()); }
};

struct Spectral {
    static constexpr constant bool native = false;
    static constexpr constant float least = 0.0F;
    shader_spectral_blur record;

    auto reach(const Blur_surface) const -> float { return metal::length(record.axis); }

    auto filtered(const Blur_surface surface, const float) const -> float4 {
        return blur_spectral([&, tap = surface.colors()](const float2 point) __attribute__((always_inline)) { return surface.srgb(tap(point)); }, surface.position(), record.axis);
    }
};

struct Gaussian {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.0F;
    shader_gaussian_blur record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 {
        const float texel = 1.0F / metal::max(metal::fast::length(record.direction / surface.texel()), FLT_MIN);
        return blur_gaussian(surface.taps(record.edge), Blur_footprint{surface.position(), radius, record.taps, record.sigma, 1.0F}, Blur_axis{record.direction, texel, 2.0F});
    }
};

struct Karis {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.0F;
    shader_blur_stage record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 {
        return blur_karis(surface.taps(surface.frame.edge), surface.position(), float2(radius), [&](const float4 color) { return record.karis != 0U ? karis_weight(surface.srgb(color)) : 1.0F; });
    }
};

template <bool Upsample>
struct Kawase {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.0F;
    shader_blur_stage record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 { return blur_kawase<Upsample>(surface.taps(surface.frame.edge), surface.position(), float2(radius)); }
};

// --- [COMPOSITION] ---------------------------------------------------------------------

template <uint Taps>
[[kernel]] void blur_pyramid(const metal::texture2d<half, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half> input [[texture(1)]],
    constant shader_blur_stage& stage [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const float2 texel_size = 1.0F / float2(input.get_width(), input.get_height());
    const auto sample = [&](const float2 point, const float weight) { return metal::float2x4(weight * float4(input.sample(linear_clamp, point)), float4(weight)); };
    const auto response = [&](const float4 color) { return stage.karis != 0U ? karis_weight(color) : 1.0F; };
    const float4 sampled = Taps == 13U ? blur_karis(sample, uv, texel_size, response) : blur_kawase<Taps == 8U>(sample, uv, (1.0F + stage.radius) * texel_size);
    output.write(half4(sampled), gid);
}

template [[host_name("blur_karis_downsample")]] [[kernel]] decltype(blur_pyramid<13U>) blur_pyramid<13U>;
template [[host_name("blur_kawase_downsample")]] [[kernel]] decltype(blur_pyramid<5U>) blur_pyramid<5U>;
template [[host_name("blur_kawase_upsample")]] [[kernel]] decltype(blur_pyramid<8U>) blur_pyramid<8U>;

[[kernel]] void blur_import_source(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float, metal::access::read> input [[texture(1)]],
    constant shader_blur_import& source [[buffer(0)]],
    const uint2 gid [[thread_position_in_grid]]) {
    output.write(blur_linear_source(input.read(gid + source.origin), source.encoding), gid);
}

template <typename Method>
[[kernel]] void blur_surface(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> input [[texture(1)]],
    const metal::texture2d<float> radius_field [[texture(2)]],
    const metal::texture2d<float> application_mask [[texture(3)]],
    const metal::texture2d<float> source_image [[texture(4)]],
    constant shader_surface_blur& frame [[buffer(0)]],
    const device Method* const record [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 uv = (float2(gid) + 0.5F) / float2(output.get_width(), output.get_height());
    const Blur_surface surface{input, source_image, radius_field, frame, gid, uv};
    const float mask = frame.application_mask.extent.z > 0.0F ? blur_raster_coverage(application_mask, uv, frame.extent, frame.application_mask) : 1.0F;
    const auto drawn = [&](const Method method) -> float4 {
        const float reach = mask > 0.0F ? method.reach(surface) : 0.0F;
        const auto masked = [&](const float4 filtered) { return mask >= 1.0F ? filtered : metal::mix(Method::native ? surface.original() : surface.srgb(surface.original()), filtered, mask); };
        const auto rendered = [&]() { return blur_store_color(masked(method.filtered(surface, reach)), Method::native && surface.p3(), frame.destination_encoding); };
        return mask > 0.0F && reach >= Method::least ? rendered() : surface.copied();
    };
    output.write(load_record<Method>(record, frame.size, [&] { return surface.copied(); }, drawn), gid);
}

template [[host_name("blur_surface_copy")]] [[kernel]] decltype(blur_surface<Copied>) blur_surface<Copied>;
template [[host_name("blur_surface_field")]] [[kernel]] decltype(blur_surface<Field>) blur_surface<Field>;
template [[host_name("blur_surface_squircle")]] [[kernel]] decltype(blur_surface<Squircle>) blur_surface<Squircle>;
template [[host_name("blur_surface_backdrop")]] [[kernel]] decltype(blur_surface<Backdrop>) blur_surface<Backdrop>;
template [[host_name("blur_surface_directional")]] [[kernel]] decltype(blur_surface<Directional>) blur_surface<Directional>;
template [[host_name("blur_surface_spectral")]] [[kernel]] decltype(blur_surface<Spectral>) blur_surface<Spectral>;
template [[host_name("blur_surface_gaussian")]] [[kernel]] decltype(blur_surface<Gaussian>) blur_surface<Gaussian>;
template [[host_name("blur_surface_karis")]] [[kernel]] decltype(blur_surface<Karis>) blur_surface<Karis>;
template [[host_name("blur_surface_downsample")]] [[kernel]] decltype(blur_surface<Kawase<false>>) blur_surface<Kawase<false>>;
template [[host_name("blur_surface_upsample")]] [[kernel]] decltype(blur_surface<Kawase<true>>) blur_surface<Kawase<true>>;
