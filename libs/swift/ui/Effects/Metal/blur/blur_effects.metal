#include <metal_stdlib>

#include "blur/blur.h"
#include "coverage.h"
#include "fft.h"
#include "graphics/effects/blur.h"
#include "graphics/shading/color.h"
#include "graphics/shading/filter.h"
#include "graphics/shading/hash.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/optics.h"
#include "graphics/shading/sampling.h"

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

template <typename Tap>
[[gnu::always_inline]] static inline auto blur_cubic(const Tap tap, const float2 grid, const float2 interval) -> float4 {
    const float2 center = metal::floor(grid) + 0.5F;
    const float2 share = metal::fract(grid);
    const float2 rest = 1.0F - share;
    const float2 a = rest * rest * rest;
    const float2 b = 4.0F + share * share * (3.0F * share - 6.0F);
    const float2 c = 4.0F + rest * rest * (3.0F * rest - 6.0F);
    const float2 d = share * share * share;
    const float2 near = a + b;
    const float2 far = c + d;
    const float2 first = (center - 1.0F + b / near) * interval;
    const float2 last = (center + 1.0F + d / far) * interval;
    return blur_average(tap(first, near.x * near.y) + tap(float2(last.x, first.y), far.x * near.y) + tap(float2(first.x, last.y), near.x * far.y) + tap(last, far.x * far.y));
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
    metal::texture2d<float> input;
    metal::texture2d<float> source;
    metal::texture2d<float> radius_field;
    shader_surface_blur frame;
    uint2 pixel;
    float2 uv;

    auto position() const -> float2 { return uv * frame.extent; }

    auto bounds() const -> float4 { return float4(0.0F, 0.0F, frame.extent); }

    auto place() const -> Coverage_place { return {bounds(), position(), frame.pixel_length, p3() ? metal_display_encoding_linear_display_p3 : metal_display_encoding_linear_srgb, {}}; }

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

    auto smoothed(const float sigma, const shader_blur_edge edge) const -> float4 {
        const float radius = sigma / frame.pixel_length;
        const float variance = radius * radius;
        const float lod = metal::min(frame.max_lod, 0.5F * metal::log2(metal::max(1.0F, (12.0F * variance + 1.0F) / 5.0F)));
        const uint lower = uint(metal::floor(lod));
        const auto reconstructed = [&](const uint level) __attribute__((always_inline)) {
            const float2 extent(input.get_width(level), input.get_height(level));
            const float2 interval = frame.extent / extent;
            const auto sample = [&](const float2 point) __attribute__((always_inline)) { return blur_sample(input, point / frame.extent, float(level)); };
            return blur_cubic(blur_taps(sample, Blur_domain{bounds(), interval, edge}), uv * extent - 0.5F, interval);
        };
        const float4 smooth = reconstructed(lower);
        const float blend = (metal::exp2(2.0F * metal::fract(lod)) - 1.0F) / 3.0F;
        return variance < 1.0F / 3.0F ? metal::mix(original(), smooth, 3.0F * variance) : blend > 0.0F ? metal::mix(smooth, reconstructed(lower + 1U), blend) : smooth;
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

    auto filtered(const Blur_surface surface, const float radius) const -> float4 { return surface.smoothed(radius * 0.5F, record.edge); }
};

struct Backdrop {
    static constexpr constant bool native = false;
    static constexpr constant float least = 0.0F;
    shader_backdrop_blur record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float radius) const -> float4 {
        return blur_tint(surface.srgb(radius >= 0.25F ? surface.smoothed(radius * record.falloff, shader_blur_edge_normalize) : surface.original()), record, surface.frame.tint);
    }
};

struct Directional {
    static constexpr constant bool native = true;
    static constexpr constant float least = 0.0F;
    shader_directional_blur record;

    auto reach(const Blur_surface) const -> float { return record.radius; }

    auto filtered(const Blur_surface surface, const float) const -> float4 {
        const float2 position = surface.position();
        return blur_streak(surface.taps(shader_blur_edge_clamp), position, blur_direction(record, position, surface.bounds()), surface.frame.pixel_length, record.taper, record.taps);
    }
};

struct Spectral {
    static constexpr constant bool native = false;
    static constexpr constant float least = 0.0F;
    shader_spectral_blur record;

    auto reach(const Blur_surface) const -> float { return metal::length(record.axis); }

    auto filtered(const Blur_surface surface, const float) const -> float4 {
        const auto sample = surface.taps(shader_blur_edge_clamp);
        return blur_spectral([&](const float2 point) __attribute__((always_inline)) { return surface.srgb(sample(point, 1.0F)[0]); }, surface.position(), record.axis, surface.frame.pixel_length, record.taps);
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

INSTANTIATE_KERNEL("blur_karis_downsample", blur_pyramid, 13U);
INSTANTIATE_KERNEL("blur_kawase_downsample", blur_pyramid, 5U);
INSTANTIATE_KERNEL("blur_kawase_upsample", blur_pyramid, 8U);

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
    const float2 extent = float2(output.get_width(), output.get_height()) * frame.pixel;
    const Coverage_place at{float4(0.0F, 0.0F, extent), point, frame.pixel, frame.encoding, image};
    const float spread = metal::abs(varied(radius, at, [&] { return source.read(gid); })) / frame.pixel;
    output.write(float4(spread), gid);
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

INSTANTIATE_KERNEL("blur_surface_copy", blur_surface, Copied);
INSTANTIATE_KERNEL("blur_surface_field", blur_surface, Field);
INSTANTIATE_KERNEL("blur_surface_backdrop", blur_surface, Backdrop);
INSTANTIATE_KERNEL("blur_surface_directional", blur_surface, Directional);
INSTANTIATE_KERNEL("blur_surface_spectral", blur_surface, Spectral);
INSTANTIATE_KERNEL("blur_surface_gaussian", blur_surface, Gaussian);
INSTANTIATE_KERNEL("blur_surface_karis", blur_surface, Karis);
INSTANTIATE_KERNEL("blur_surface_downsample", blur_surface, Kawase<false>);
INSTANTIATE_KERNEL("blur_surface_upsample", blur_surface, Kawase<true>);

// --- [DIFFRACTION_FFT]

constexpr constant uint diffraction_tile = 256U;
constexpr constant uint diffraction_lines = fft_lines(diffraction_tile);
constexpr constant float diffraction_stage_scale = 1.0F / 16.0F;

[[kernel]] void diffraction_pupil_rows(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> pupil [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    const auto read = [&](const uint column) { return float4(pupil.read(uint2(column, element.y)).r, 0.0F, 0.0F, 0.0F); };
    const auto store = [&](const uint column, const float4 value) { output.write(float4(value.xy, 0.0F, 0.0F), uint2(column, element.y)); };
    fft_line<false, diffraction_tile, 1U>(local.x, lines + local.y * diffraction_tile, read, store, metal::false_type{});
}

[[kernel]] void diffraction_pupil_energy(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    const uint column = metal::min(element.y, diffraction_tile / 2U);
    const auto read = [&](const uint row) { return float4(rows.read(uint2(column, row)).xy, 0.0F, 0.0F); };
    const auto store = [&](const uint row, const float4 value) {
        const auto write_bin = [&] {
            output.write(float4(metal::dot(value.xy, value.xy), 0.0F, 0.0F, 0.0F), uint2(element.y, row));
            return 0;
        };
        static_cast<void>(element.y <= diffraction_tile / 2U ? write_bin() : 0);
    };
    fft_line<false, diffraction_tile, 1U>(local.x, lines + local.y * diffraction_tile, read, store, metal::false_type{});
}

[[kernel]] void diffraction_psf_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> psf [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    const int half_psf = int(psf.get_width() / 2U);
    const float3 center_peak = psf.read(uint2(uint(half_psf), uint(half_psf))).rgb;
    const float3 norm = 1.0F / metal::max(1.0F - center_peak, float3(1e-4F));
    const int dy = int(element.y) <= int(diffraction_tile / 2U) ? int(element.y) : int(element.y) - int(diffraction_tile);
    const auto read = [&](const uint column) {
        const int dx = int(column) <= int(diffraction_tile / 2U) ? int(column) : int(column) - int(diffraction_tile);
        const bool inside = metal::abs(dx) <= half_psf && metal::abs(dy) <= half_psf && (dx != 0 || dy != 0);
        const float3 rgb = inside ? psf.read(uint2(uint(dx + half_psf), uint(dy + half_psf))).rgb * norm : float3(0.0F);
        return element.z == 0U ? float4(rgb.r, 0.0F, rgb.g, 0.0F) : float4(rgb.b, 0.0F, 0.0F, 0.0F);
    };
    const auto store = [&](const uint column, const float4 value) { output.write(value, uint2(column, element.y), element.z); };
    fft_line<false, diffraction_tile, 1U>(local.x, lines + local.y * diffraction_tile, read, store, metal::false_type{});
}

[[kernel]] void diffraction_psf_columns(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<float, metal::access::read> rows [[texture(1)]],
    const uint3 element [[thread_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    const auto read = [&](const uint row) { return rows.read(uint2(element.y, row), element.z); };
    const auto store = [&](const uint row, const float4 value) { output.write(value, uint2(element.y, row), element.z); };
    fft_line<false, diffraction_tile, 1U>(local.x, lines + local.y * diffraction_tile, read, store, metal::false_type{});
}

[[kernel]] void diffraction_image_rows(metal::texture2d_array<half, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    constant uint4& layout [[buffer(0)]],
    constant float4& optics [[buffer(1)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    const uint tile_x = group.x;
    const uint tile_y = group.y / (diffraction_tile / diffraction_lines);
    const uint row_in_tile = (group.y % (diffraction_tile / diffraction_lines)) * diffraction_lines + local.y;
    const int half_psf = int(layout.z);
    const int step = int(layout.w);
    const int y_in = int(tile_y) * step + int(row_in_tile) - half_psf;
    const int2 extent(int(source.get_width()), int(source.get_height()));
    const auto read = [&](const uint column) {
        const int x_in = int(tile_x) * step + int(column) - half_psf;
        const bool inside = x_in >= 0 && x_in < extent.x && y_in >= 0 && y_in < extent.y;
        const float4 light = inside ? source.read(uint2(uint(x_in), uint(y_in))) : float4(0.0F);
        const float3 exposed = bright_light(light.rgb, optics.x * light.a, 0.0F);
        return group.z == 0U ? float4(exposed.r, 0.0F, exposed.g, 0.0F) : float4(exposed.b, 0.0F, 0.0F, 0.0F);
    };
    const auto store = [&](const uint column, const float4 value) {
        output.write(half4(value * diffraction_stage_scale), uint2(tile_x * diffraction_tile + column, tile_y * diffraction_tile + row_in_tile), group.z);
    };
    fft_line<false, diffraction_tile, 1U>(local.x, lines + local.y * diffraction_tile, read, store, metal::false_type{});
}

[[kernel]] void diffraction_convolve_columns(metal::texture2d_array<half, metal::access::write> output [[texture(0)]],
    metal::texture2d_array<half, metal::access::read> input [[texture(1)]],
    metal::texture2d_array<float, metal::access::read> spectrum [[texture(2)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    threadgroup float4* const line = lines + local.y * diffraction_tile;
    const uint tile_x = group.x / (diffraction_tile / diffraction_lines);
    const uint col_in_tile = (group.x % (diffraction_tile / diffraction_lines)) * diffraction_lines + local.y;
    const uint tile_y = group.y;
    const uint slice = group.z;
    const uint atlas_x = tile_x * diffraction_tile + col_in_tile;
    const uint atlas_y0 = tile_y * diffraction_tile;
    const auto read_in = [&](const uint row) { return float4(input.read(uint2(atlas_x, atlas_y0 + row), slice)); };
    const auto keep_freq = [&](const uint row, const float4 value) { line[row] = value * diffraction_stage_scale; };
    fft_line<false, diffraction_tile, 1U>(local.x, line, read_in, keep_freq, metal::false_type{});
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const auto mul_freq = [&](const uint row) { return fft_complex_mul(line[row], spectrum.read(uint2(col_in_tile, row), slice)); };
    const auto store_out = [&](const uint row, const float4 value) { output.write(half4(value * diffraction_stage_scale), uint2(atlas_x, atlas_y0 + row), slice); };
    fft_line<true, diffraction_tile, 1U>(local.x, line, mul_freq, store_out, metal::false_type{});
}

[[kernel]] void diffraction_image_finish(metal::texture2d<float, metal::access::write> destination [[texture(0)]],
    metal::texture2d<float, metal::access::read> source [[texture(1)]],
    metal::texture2d_array<half, metal::access::read> convolved [[texture(2)]],
    constant uint4& layout [[buffer(0)]],
    constant float4& optics [[buffer(1)]],
    const uint3 group [[threadgroup_position_in_grid]],
    const uint3 local [[thread_position_in_threadgroup]]) {
    threadgroup float4 lines[diffraction_tile * diffraction_lines];
    threadgroup float2 rg_store[diffraction_tile * diffraction_lines];
    threadgroup float4* const line = lines + local.y * diffraction_tile;
    threadgroup float2* const rg_line = rg_store + local.y * diffraction_tile;
    const uint half_psf = layout.z;
    const uint step = layout.w;
    const uint row_groups = (step + diffraction_lines - 1U) / diffraction_lines;
    const uint tile_x = group.x;
    const uint tile_y = group.y / row_groups;
    const uint row_offset = (group.y % row_groups) * diffraction_lines + local.y;
    const uint row_in_tile = metal::min(half_psf + row_offset, diffraction_tile - 1U);
    const uint atlas_x0 = tile_x * diffraction_tile;
    const uint atlas_y = tile_y * diffraction_tile + row_in_tile;
    const auto read_rg = [&](const uint column) { return float4(convolved.read(uint2(atlas_x0 + column, atlas_y), 0U)); };
    const auto keep_rg = [&](const uint column, const float4 value) { rg_line[column] = float2(value.x, value.z) * diffraction_stage_scale; };
    fft_line<true, diffraction_tile, 1U>(local.x, line, read_rg, keep_rg, metal::false_type{});
    metal::threadgroup_barrier(metal::mem_flags::mem_threadgroup);
    const uint2 extent(destination.get_width(), destination.get_height());
    const uint y_out = tile_y * step + row_offset;
    const auto read_b = [&](const uint column) { return float4(convolved.read(uint2(atlas_x0 + column, atlas_y), 1U)); };
    const auto finish = [&](const uint column, const float4 value) {
        const uint x_out = tile_x * step + (column - half_psf);
        const bool valid = row_offset < step && column >= half_psf && column < half_psf + step && x_out < extent.x && y_out < extent.y;
        const auto write_pixel = [&] {
            const float4 center = source.read(uint2(x_out, y_out));
            const float3 halo = metal::max(float3(rg_line[column], value.x * diffraction_stage_scale), 0.0F);
            const float3 direct = bright_light(center.rgb, optics.x * center.a, 0.0F);
            const float3 radiance = metal::fma(halo - direct, optics.y, center.rgb);
            destination.write(float4(center.a > 0.0F ? radiance : float3(0.0F), center.a), uint2(x_out, y_out));
            return 0;
        };
        static_cast<void>(valid ? write_pixel() : 0);
    };
    fft_line<true, diffraction_tile, 1U>(local.x, line, read_b, finish, metal::false_type{});
}
