#include <metal_stdlib>

#include "coverage.h"
#include "graphics/effects/blur.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr metal::sampler linear_clamp(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
constexpr metal::sampler mip_clamp(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);

}

// --- [TYPES] ---------------------------------------------------------------------------

enum class Blur_pass { filtered, downsample, upsample };

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto blur_linear_source(const float4 color, const metal_display_encoding encoding) -> float4 {
    return transferred(encoding) ? map_unpremultiplied(color, [](const float3 rgb) { return srgb_decoded(rgb); }) : color;
}

static inline auto blur_store_color(const float4 color, const metal_display_encoding source, const metal_display_encoding target) -> float4 {
    const float4 associated(gamut_converted(color.rgb, source, target), color.a);
    return transferred(target) ? map_unpremultiplied(associated, [](const float3 rgb) { return srgb_encoded(rgb); }) : associated;
}

[[gnu::always_inline]] static inline auto blur_sample(const metal::texture2d<float> image, const float2 uv, const float lod = 0.0F) -> float4 {
    return lod > 0.0F ? image.sample(mip_clamp, uv, metal::level(lod)) : image.sample(linear_clamp, uv);
}

struct Blur_surface {
    shader_surface_blur frame;
    metal::texture2d<float> input;
    metal::texture2d<float> source;
    metal::texture2d<float> radius_field;
    uint2 place;
    float2 uv;
    float mask;

    auto position() const -> float2 { return uv * frame.extent; }

    auto bounds() const -> float4 { return float4(0.0F, 0.0F, frame.extent); }

    auto pixel() const -> float { return frame.pixel_length; }

    auto texel(const uint level = 0U) const -> float2 { return frame.extent / float2(texture_extent(input, level)); }

    auto step(const float2 direction) const -> float { return 1.0F / metal::max(metal::length(direction / texel()), FLT_MIN); }

    auto stride() const -> float { return 2.0F; }

    auto gamut() const -> metal_working_gamut { return gamut_of(frame.source_encoding); }

    auto srgb(const float4 color) const -> float4 { return float4(gamut_decoded(color.rgb, frame.source_encoding), color.a); }

    auto raw() const -> float4 { return source.read(place + frame.origin); }

    auto original() const -> float4 { return frame.aligned != 0U ? blur_linear_source(raw(), frame.source_encoding) : blur_sample(source, uv); }

    auto copied() const -> float4 {
        return frame.aligned != 0U && frame.source_encoding == frame.destination_encoding ? raw() : blur_store_color(original(), frame.source_encoding, frame.destination_encoding);
    }

    template <typename Color>
    auto resolved(const bool active, const Color color) const -> float4 {
        const auto rendered = [&] { return blur_store_color(mask >= 1.0F ? color() : metal::mix(original(), color(), mask), frame.source_encoding, frame.destination_encoding); };
        return active ? rendered() : copied();
    }

    auto taps(const shader_blur_edge edge, const uint level = 0U) const {
        const auto sample = [image = input, extent = frame.extent, level](const float2 point) __attribute__((always_inline)) { return blur_sample(image, point / extent, float(level)); };
        return blur_taps(sample, Blur_domain{bounds(), texel(level), edge});
    }

    auto soft(const float radius, const float sigma, const float budget, const shader_blur_edge edge) const -> float4 {
        constexpr float box_variance = 1.0F / 12.0F;
        constexpr float spline_variance = 1.0F / 3.0F;
        const float reach = radius * sigma / frame.pixel_length;
        const float variance = reach * reach;
        const float lod = metal::min(frame.max_lod, 0.5F * metal::log2(metal::max(1.0F, (variance + box_variance) / (spline_variance + box_variance))));
        const uint lower = uint(lod);
        const float2 interval = texel();
        const float2 axis = metal::select(float2(0.0F), float2(1.0F), interval < interval.yx);
        const float ratio = metal::min(interval.x, interval.y) / frame.pixel_length;
        const float residual = radius * metal::sqrt(metal::saturate(1.0F - ratio * ratio));
        const bool stretched = interval.x != interval.y && residual > 0.0F && metal::all(texture_extent(input) > 1U);
        const auto across = [&](const auto tap, const float2 spacing) {
            return blur_gaussian(tap, Blur_footprint{position(), residual, budget, residual * sigma}, Blur_axis{axis, metal::dot(axis, spacing), stride()});
        };
        const auto reconstructed = [&](const uint level) {
            const float2 spacing = texel(level);
            const auto tap = taps(edge, level);
            const auto cubic = [&](const float2 point, const float weight) {
                return cubic_bspline_taps([&](const float2 grid, const float share) { return tap(grid * spacing, share * weight); }, point / spacing - 0.5F, bool2(true));
            };
            return stretched ? across(cubic, spacing) : blur_cubic(tap, uv * float2(texture_extent(input, level)) - 0.5F, spacing);
        };
        const float4 smooth = reconstructed(lower);
        const float blend = (metal::exp2(2.0F * (lod - float(lower))) - 1.0F) / 3.0F;
        const auto base = [&] { return stretched ? across(taps(edge), interval) : original(); };
        return variance < spline_variance ? metal::mix(base(), smooth, variance / spline_variance) : blend > 0.0F ? metal::mix(smooth, reconstructed(lower + 1U), blend) : smooth;
    }

    auto measured(const shader_varying radius) const -> float {
        const Site at{bounds(), position(), frame.pixel_length, linear_encoding(frame.source_encoding), {}};
        const auto rastered = [&] { return varied(radius.value, radius.least, coverage_value(radius.coverage, blur_raster_coverage(radius_field, uv, frame.extent, frame.radius_field))); };
        return frame.radius_field.extent.z > 0.0F ? rastered() : varied(radius, at, [&] { return half4(original()); });
    }

    auto tinted(const float4 color, const shader_backdrop_blur record) const -> float4 {
        const float4 toned = blur_tint(srgb(color), record, frame.tint);
        return float4(gamut_encoded(toned.rgb, frame.source_encoding), toned.a);
    }

    auto drawn(const uint, const Blur_pass) const -> float4 { return copied(); }

    template <typename Record>
    auto drawn(const Record record, const Blur_pass) const -> float4 {
        return blurred(record, *this);
    }

    auto drawn(const shader_blur_stage record, const Blur_pass pass) const -> float4 {
        const auto response = [&](const float4 color) { return record.karis != 0U ? karis_weight(srgb(color)) : 1.0F; };
        return resolved(record.radius >= 0.0F, [&] {
            const auto tap = taps(frame.edge);
            const auto beside = [&](const float2 offset, const float weight) { return tap(position() + offset, weight); };
            return pass == Blur_pass::upsample ? blur_average(kawase_ring(beside, float2(-record.radius))) : restrained_mean(tap, position(), float2(record.radius), response, record.outer);
        });
    }
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
    output.write(blur_store_color(input.read(gid), source, target), gid);
}

[[kernel]] void bokeh_radius(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<half, metal::access::read> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    constant shader_varying& radius [[buffer(1)]],
    const uint2 gid [[thread_position_in_grid]]) {
    const float2 point = (float2(gid) + 0.5F) * frame.pixel;
    const float2 extent = float2(texture_extent(output)) * frame.pixel;
    const Site at{float4(0.0F, 0.0F, extent), point, frame.pixel, frame.encoding, image};
    const float spread = metal::abs(varied(radius, at, [&] { return source.read(gid); })) / frame.pixel;
    output.write(float4(spread), gid);
}

template <typename Record, Blur_pass Pass = Blur_pass::filtered>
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
    const auto drawn = [&](const Record value) { return surface.drawn(value, Pass); };
    output.write(mask > 0.0F ? load_record<Record>(record, frame.size, copied, drawn) : copied(), gid);
}

INSTANTIATE("blur_surface_copy", kernel, blur_surface, uint);
INSTANTIATE("blur_surface_field", kernel, blur_surface, shader_field_blur);
INSTANTIATE("blur_surface_backdrop", kernel, blur_surface, shader_backdrop_blur);
INSTANTIATE("blur_surface_directional", kernel, blur_surface, shader_directional_blur);
INSTANTIATE("blur_surface_downsample", kernel, blur_surface, shader_blur_stage, Blur_pass::downsample);
INSTANTIATE("blur_surface_upsample", kernel, blur_surface, shader_blur_stage, Blur_pass::upsample);
