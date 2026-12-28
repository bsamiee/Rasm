#pragma once

#include "coverage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/imaging/analysis/structure_tensor.h"
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_most_reads = 256 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct effect_placement {
    shader_limit limit MEANING("Where the effect applies, how strongly, and how it joins what it lies on");
    packed_float4 margin MEANING("Points the canvas runs on past the layer: left, top, right and bottom");
    packed_float4 picture MEANING("Part of the bound image the effect reads, as origin and size in shares of it");
    packed_float4 mask MEANING("Part of its bound image the limit reads, stated the same way");
    packed_float2 spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past the layer the effect draws, across and down");
    uint32_t reads PARAMETER(parameter_unit_one, 1U, effect_most_reads, "Most reads of the layer a pixel takes to soften it") USUAL(8, 64);
    uint32_t keeps_reach PARAMETER(parameter_unit_one, 0U, 1U, "1 to mix the finished picture by the limit, where the effect would scale its reach by it");
} effect_placement;

static_assert(sizeof(effect_placement) == 160U && alignof(effect_placement) == 16U);
static_assert(__builtin_offsetof(effect_placement, margin) == 96U && __builtin_offsetof(effect_placement, spread) == 144U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Lit_layer {
    float4 matter;
    float3 light;
};

struct Effect_picture {
    metal::texture2d<float> texture = {};
    metal::texture2d<half> packed = {};
    float4 part = float4(0.0F, 0.0F, 1.0F, 1.0F);

    Effect_picture() = default;

    Effect_picture(const metal::texture2d<float> image)
        : texture(image) {}

    Effect_picture(const metal::texture2d<half> image)
        : packed(image) {}

    auto held() const -> bool { return !metal::is_null_texture(texture) || !metal::is_null_texture(packed); }

    auto whole() const -> float2 { return float2(metal::is_null_texture(texture) ? texture_extent(packed) : texture_extent(texture)); }

    auto size() const -> float2 { return part.zw * whole(); }

    auto get_width() const -> uint { return uint(metal::rint(size().x)); }

    auto get_height() const -> uint { return uint(metal::rint(size().y)); }

    auto sample(const metal::sampler filter, const float2 uv) const -> float4 {
        const float2 inset = metal::min(0.5F / metal::max(size(), 1.0F), 0.5F);
        const float2 at = part.xy + part.zw * metal::clamp(uv, inset, 1.0F - inset);
        return metal::is_null_texture(texture) ? float4(packed.sample(filter, at)) : texture.sample(filter, at);
    }

    auto sample(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return sample(linear, uv);
    }

    auto read(const uint2 texel) const -> float4 {
        const uint2 at = uint2(metal::rint(part.xy * whole())) + texel;
        return metal::is_null_texture(texture) ? float4(packed.read(at)) : texture.read(at);
    }
};

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    shading_color_encoding encoding;
    Effect_picture image;
    float4 color = float4(0.0F);
    const device half4* colors = nullptr;
    const device uchar* payload = nullptr;
    uint reads = 24U;

    auto extent() const -> float2 { return metal::max(bounds.zw, float2(1e-4F)); }

    auto uv() const -> float2 { return (position - bounds.xy) / extent(); }

    auto middle() const -> float2 { return bounds.xy + 0.5F * bounds.zw; }

    auto centered() const -> float2 { return position - middle(); }

    auto half_size() const -> float2 { return 0.5F * extent(); }

    auto side() const -> float { return metal::min(extent().x, extent().y); }

    auto texel() const -> float2 { return (position - bounds.xy) / pixel; }

    auto contains(const float2 at) const -> bool { return metal::all(at >= bounds.xy && at < bounds.xy + bounds.zw); }

    auto touches(const float2 at, const float2 beyond) const -> bool {
        constexpr float most_of_half = 0.4375F;
        return metal::all(metal::abs(at - middle()) < 0.5F * bounds.zw + beyond + most_of_half * pixel);
    }

    auto within(const float2 at) const -> float2 {
        const float2 inset = 0.5F * metal::min(float2(pixel), bounds.zw);
        return metal::clamp(at, bounds.xy + inset, bounds.xy + bounds.zw - inset);
    }

    auto center() const -> float4 { return color; }

    auto draw() const -> float { return sample_sequence(as_type<uint2>(int2(metal::floor(texel()))), 0U, 0U)(0U).scalar(); }

    auto ink(const uint index) const -> float4 { return unpremultiply(linear(colors[index])); }

    template <typename T>
    auto linear(const metal::vec<T, 4> stored) const -> float4 {
        return display_decoded(float4(stored), encoding);
    }

    auto shown(const float4 light) const -> float4 { return display_encoded(light, encoding); }

    auto shown(const Lit_layer drawn) const -> float4;

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }
};

struct Texture_layer {
    metal::texture2d<float> texture;
    metal::texture2d<float> levels;
    float4 canvas;

    auto sample(const float2 at) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        const float2 uv = (at - canvas.xy) / canvas.zw;
        const float2 shown = metal::saturate(0.5F + metal::min(uv, 1.0F - uv) * float2(texture_extent(texture)));
        return shown.x * shown.y * texture.sample(linear, uv);
    }

    auto softened() const -> bool { return !metal::is_null_texture(levels) && levels.get_num_mip_levels() > 1U; }

    auto soft(const float2 uv, const float variance) const -> float4 {
        constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        const float level = metal::min(cubic_bspline_level(variance, imaging_downsample_variance), float(levels.get_num_mip_levels() - 1U));
        const float2 size = float2(texture_extent(levels, uint(metal::ceil(level))));
        const auto read = [&](const float2 texel, const float weight) { return levels.sample(trilinear, texel / size, metal::level(level)) * weight; };
        return cubic_bspline_taps(read, uv * size - 0.5F, bool2(true));
    }
};

template <typename Layer>
struct Layer_site {
    Site site;
    Layer layer;

    operator Site() const { return site; }

    auto sample(const float2 at) const -> float4 { return layer.sample(at); }

    auto clamped(const float2 at) const -> float4 { return layer.sample(site.within(at)); }

    auto clamped_linear() const {
        return [at = site, source = layer](const float2 point) __attribute__((always_inline)) { return at.linear(source.sample(at.within(point))); };
    }

    auto tap(const float2 offset) const -> float4 { return sample(site.position + offset); }

    auto center() const -> float4 { return site.color; }

    auto soft(float2 at, metal::float2x2 spread) const -> float4;
};

template <typename Read>
struct Effect_mask {
    float amount;
    bool varies;
    Read read;

    auto operator()(const float2 at) const -> float { return varies ? read(at) : amount; }
};

template <typename Read>
Effect_mask(float, bool, Read) -> Effect_mask<Read>;

struct Altered {
    float4 color;
    float share;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LIGHT]

static inline auto lit(const shading_color_encoding encoding, const float4 matter, const float3 light) -> float4 {
    return display_encoded(float4(matter.rgb + attenuated(light, float3(matter.a)), matter.a), encoding);
}

static inline auto lit_matter(const shading_color_encoding encoding, const float4 matter, const float3 light) -> float4 {
    return lit(encoding, matter, light) + float4(attenuated(display_encoded(light, encoding), float3(1.0F - matter.a)), 0.0F);
}

static inline auto lit_surface(const shading_color_encoding encoding, const float4 base, const float3 light) -> float4 { return lit(encoding, display_decoded(base, encoding), light); }

inline auto Site::shown(const Lit_layer drawn) const -> float4 { return lit_matter(encoding, drawn.matter, drawn.light); }

static inline auto convert_display_encoding(const float4 color, const shading_color_encoding source, const shading_color_encoding destination) -> float4 {
    return source == destination ? color : display_encoded(display_decoded(color, source), destination);
}

// --- [SOFTENING]

template <typename Layer>
[[gnu::always_inline]] static inline auto gathered(const Layer_site<Layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    const Steps<effect_most_reads> steps(metal::max(at.site.reads, 1U));
    const float evened = metal::rsqrt(1.0F - 0.5F * M_LN2_F / float(steps.count));
    const metal::float2x2 turned = spread * rotation(math_tau * at.site.draw());
    const auto tap = at.clamped_linear();
    const auto spot = [&](const uint index) { return evened * fibonacci_point(index, steps.count).gaussian(); };
    return fold(steps, float4(0.0F), [&](const uint index, const float4 held) { return held + tap(place + turned * spot(index)); }) / float(steps.count);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto softened(const Layer_site<Layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    return gathered(at, place, spread);
}

[[gnu::always_inline]] static inline auto softened(const Layer_site<Texture_layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    constexpr float deviations = 6.0F;
    constexpr float spline = 1.0F / 3.0F;
    const auto measured = [&] {
        const metal::float2x2 squared = spread * metal::transpose(spread);
        const float total = squared[0].x + squared[1].y;
        const Orientation axis = Orientation::of(float2(squared[0].x - squared[1].y, 2.0F * squared[1].x) / total);
        const float longest = metal::sqrt(0.5F * total * (1.0F + axis.coherence));
        const float narrow = metal::abs(metal::determinant(spread)) / longest;
        const float remaining = metal::sqrt(metal::max(longest * longest - narrow * narrow, 0.0F));
        const float texel = at.site.bounds.z / float(at.layer.levels.get_width());
        const float variance = (narrow / texel) * (narrow / texel);
        const float length = deviations * remaining;
        const float grain = metal::max(narrow, texel);
        const Steps<effect_most_reads> steps(metal::clamp(metal::ceil(length / grain), 1.0F, float(metal::max(at.site.reads, 1U))));
        const float shift = (at.site.draw() - 0.5F) * metal::saturate(1.0F - grain * float(steps.count) / metal::max(length, grain));
        const auto tap = at.clamped_linear();
        const auto smooth = [&](const float2 point) {
            const float4 color = at.layer.soft((at.site.within(point) - at.site.bounds.xy) / at.site.bounds.zw, variance);
            return float4(gamut_converted(color.rgb, at.site.encoding, {}), color.a);
        };
        const auto read = [&](const float2 point) { return variance < spline ? metal::mix(tap(point), smooth(point), variance / spline) : smooth(point); };
        const metal::float2x4 sum = fold(steps, metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const float step = deviations * ((float(index) + 0.5F + shift) / float(steps.count) - 0.5F);
            return held + metal::exp(-0.5F * step * step) * metal::float2x4(read(place + (step * remaining) * axis.along), float4(1.0F));
        });
        return sum[0] / sum[1];
    };
    return at.layer.softened() ? measured() : gathered(at, place, spread);
}

template <typename Layer>
inline auto Layer_site<Layer>::soft(const float2 at, const metal::float2x2 spread) const -> float4 {
    return metal::any(spread[0] != 0.0F) || metal::any(spread[1] != 0.0F) ? softened(*this, at, spread) : clamped_linear()(at);
}

// --- [COVERAGE]

static inline auto coverage_value(const shader_coverage field, const float value) -> float { return field.inverted != 0U ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto coverage_scale(const shader_coverage_kind fit, const float2 extent, const float2 size) -> float2 {
    return fitted_scale(picture_fit(uint(fit) - uint(shader_coverage_kind_stretched)), extent, metal::max(size, 1.0F));
}

template <typename Color>
[[gnu::always_inline]] static inline auto covered(const shader_coverage field, const Site at, const Color color) -> float {
    const float2 uv = at.uv();
    const float2 local = at.position - at.bounds.xy;
    const float side = metal::max(metal::min(at.bounds.z, at.bounds.w), 1e-4F);
    const float2 point = (local - 0.5F * at.bounds.zw) / side;
    const auto ramped = [&] {
        const float2 axis = field.shape.zw - field.shape.xy;
        return safe_div(metal::dot(uv - field.shape.xy, axis), metal::length_squared(axis), 0.0F);
    };
    const auto rounded = [&] {
        const float2 offset = local - field.shape.xy * at.bounds.zw;
        const float distance = Rounded_rectangle{field.shape.zw * at.bounds.zw, float4(field.radius * side), 1.0F}(offset.x, offset.y).distance;
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max3(field.feather * side, at.pixel, 1e-4F));
    };
    const auto clouded = [&] {
        constexpr uint most_octaves = 8U;
        const float2 place = (point - field.shape.zw) / field.shape.x;
        const float2 level = octave_fold<most_octaves>(float2(0.0F), {.detail = field.shape.y - 1.0F, .roughness = 0.5F, .lacunarity = 2.0F}, [&](const float2 sum, const Octave octave) {
            return sum + octave.weight * octave.amplitude * float2(gradient_noise(place * octave.frequency, branch(branch(0U, octave.index), field.seed)), 1.0F);
        });
        return metal::smoothstep(-0.16F, 0.16F, safe_div(level.x, level.y));
    };
    const auto clustered = [&] {
        constexpr uint across = 4U;
        constexpr float smallest_share = 0.25F;
        const uint seed = seeded({as_type<int>(field.seed), 0U, 0U});
        const float2 place = point / field.shape.x + unit_draws(int4(0), branch(seed, 0U)).xy;
        const float2 finest_widest = float2(2.0F * at.pixel / side, field.shape.y * metal::rsqrt(smallest_share)) / field.shape.x;
        const int2 first = int2(metal::floor(place - metal::max(finest_widest.x, finest_widest.y)));
        const uint4 columns = as_type<uint>(first.x) + uint4(0U, 1U, 2U, 3U);
        const uint4 seeds = mixed_word(cell_root(branch(seed, 1U)) + columns);
        return fold(Steps<across>(), 0.0F, [&](const uint index, const float held) {
            const uint row = as_type<uint>(first.y) + index;
            const uint4 mixed = mixed_word(mixed_word(mixed_word(seeds + row)));
            const auto draw = [&](const int axis) { return unit_draws(cell_word(mixed, axis)); };
            const float4 x = place.x - (float4(as_type<int4>(columns)) + draw(0));
            const float4 y = place.y - (float(as_type<int>(row)) + draw(1));
            const float4 radius = finest_widest.y * metal::sqrt(smallest_share / metal::mix(float4(smallest_share), float4(1.0F), draw(3)));
            const float4 seen = metal::max(radius, finest_widest.x);
            const float4 cover = (radius * radius) / (seen * seen) * (1.0F - metal::smoothstep(float4(0.0F), seen, metal::sqrt(x * x + y * y)));
            const float4 shares = metal::select(float4(0.0F), cover, draw(2) < field.shape.z);
            return unrolled<0, 4>(held, [&](const int lane, const float sum) { return sum + (1.0F - sum) * shares[lane]; });
        });
    };
    const auto imaged = [&] {
        const float2 scale = coverage_scale(field.kind, at.extent(), at.image.size());
        const float2 placed = 0.5F + (uv - 0.5F) * scale;
        const float2 inside = metal::saturate(0.5F + metal::min(placed, 1.0F - placed) * at.extent() / metal::max(scale * at.pixel, 1e-4F));
        return inside.x * inside.y * at.image.sample(placed).a;
    };
    const auto shared = [&]() -> float {
        switch (field.kind) {
        case shader_coverage_kind_constant:
            return field.shape.x;
        case shader_coverage_kind_linear:
            return ramped();
        case shader_coverage_kind_focal: {
            const float2 offset = (local - field.shape.xy * at.bounds.zw) / side;
            const float distance =
                field.shape.z > 0.0F && field.radius > 0.0F ? superellipse(float2(field.radius / field.shape.z, field.radius), 2.0F)(offset.x, offset.y).distance : metal::abs(offset.y) - field.radius;
            return defocus_fraction(distance, field.feather, field.shape.w);
        }
        case shader_coverage_kind_rounded:
            return rounded();
        case shader_coverage_kind_clouds:
            return clouded();
        case shader_coverage_kind_clusters:
            return clustered();
        case shader_coverage_kind_light:
            return light_coverage(field, display_decoded(float4(color()), at.encoding));
        case shader_coverage_kind_stretched:
        case shader_coverage_kind_contained:
        case shader_coverage_kind_covering:
            return imaged();
        }
    };
    return coverage_value(field, shared());
}

template <typename Color>
[[gnu::always_inline]] static inline auto varied(const shader_varying number, const Site at, const Color color) -> float {
    return varied(number.value, number.least, covered(number.coverage, at, color));
}

template <typename Color>
[[gnu::always_inline]] static inline auto limit_amount(const shader_limit limit, const Site site, const Color color) -> float {
    return limit.least == 1.0F || limit.mix == 0.0F ? limit.mix : varied(limit.mix, limit.least, covered(limit.coverage, site, color));
}

// --- [SCATTER]

template <typename Color>
struct Scatter_reader {
    Site frame;
    shader_scatter placement;
    packed_float2 center;
    packed_float2 scale;
    [[no_unique_address]] Color color;

    [[gnu::always_inline]] auto at(const shader_coverage coverage, const metal_varying_parameters number, const float2 site) const -> float {
        const float2 position = metal::fma(site, float2(scale), float2(center));
        return number.least == 1.0F ? number.value
                                    : varied(number.value, number.least, covered(coverage, with<&Site::position>(frame, position), [sample = color, position] { return sample(position); }));
    }
};

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color, const float2 center, const float2 scale) -> Scatter_reader<Color> {
    return {frame, placement, packed_float2(center), packed_float2(scale), color};
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color) -> Scatter_reader<Color> {
    return scatter_reader(placement, frame, color, frame.middle(), float2(metal::min(frame.bounds.z, frame.bounds.w)));
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_density(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> float {
    return read.at(read.placement.density, scatter.density, site);
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_values(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> float2 {
    return float2(read.at(read.placement.size, scatter.size, site), read.at(read.placement.gain, scatter.gain, site));
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_drive(const metal_scatter_parameters scatter, const Scatter_reader<Color> read, const float2 site) -> metal::float2x2 {
    const auto attractor = [&](const metal_varying_parameters number, const float2 at) { return read.at(read.placement.attractor, number, at); };
    return metal::float2x2(scatter_pull(scatter, attractor, site), scatter_stream(scatter, read, site));
}

// --- [MASKING]

static inline auto dissolved_share(const Site site, const Blending_parameters blending, const float share) -> float {
    const auto threshold = [&] { return dissolve_threshold(as_type<uint2>(int2(metal::floor(site.texel()))), 0U); };
    return blending.mode == blending_mode_code_dissolve ? float(threshold() < share) : share;
}

static inline auto effect_mixed(const shading_color_encoding encoding, const Blending_parameters blending, const float4 under, const float4 over, const float share) -> float4 {
    const bool replacing = replaces(blending.mode);
    const bool displayed =
        !replacing && blending.space == blending_space_code_display && blending.white == 1.0F && encoding == shading_color_encoding{shading_color_primaries_rec709, shading_color_transfer_srgb};
    const bool stored = displayed || blending.space == blending_space_code_signal;
    const auto entered = [&](const float4 color) { return stored ? color : display_decoded(color, encoding); };
    const float4 backdrop = entered(under);
    const float4 source = entered(over);
    const auto joined = [&] { return float4(blended_emission(stored ? signal_blending(blending.mode, blending.white) : blending, backdrop, packed_layer(source)), source.a); };
    const float4 color = crossfaded(backdrop, replacing ? source : joined(), share);
    return stored ? color : display_encoded(color, encoding);
}

template <typename T>
static inline auto stored(const Site, const metal::vec<T, 4> color) -> float4 {
    return float4(color);
}

static inline auto stored(const Site at, const Lit_layer drawn) -> float4 { return at.shown(drawn); }

template <typename Effect, typename At, typename Read, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<At>(), metal::declval<Effect_mask<Read>>()))>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const bool keeps_reach, int) -> Altered {
    const Effect_mask<Read> reach{keeps_reach ? 1.0F : mask.amount, !keeps_reach && mask.varies, mask.read};
    return {stored(at, drawn(effect, at, reach)), keeps_reach ? mask.amount : 1.0F};
}

template <typename Effect, typename At, typename Read>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const bool, long) -> Altered {
    return {stored(at, drawn(effect, at)), mask.amount};
}

template <typename Effect, typename At, typename Read>
[[gnu::always_inline]] static inline auto effect_masked(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Blending_parameters blending, const bool keeps_reach) -> float4 {
    const Site site(at);
    const bool applies = mask.amount > 0.0F;
    const auto in_quad = [&]() __attribute__((always_inline)) {
        const Altered found = altered(effect, at, mask, keeps_reach, 0);
        const float share = dissolved_share(site, blending, found.share);
        const auto joined = [&] { return effect_mixed(site.encoding, blending, at.center(), found.color, share); };
        return !applies ? at.center() : share >= 1.0F && replaces(blending.mode) ? found.color : joined();
    };
    return metal::quad_any(applies) ? in_quad() : at.center();
}

static inline auto content_at(const Site at, const float2) -> float4 { return at.color; }

template <typename Layer>
[[gnu::always_inline]] static inline auto content_at(const Layer_site<Layer> at, const float2 place) -> float4 {
    return at.clamped(place);
}

template <typename Effect, typename At>
[[gnu::always_inline]] static inline auto applied(const At at, const device void* const record, const int size, const Effect_picture mask, const thread effect_placement& placed) -> float4 {
    const Site site(at);
    const shader_limit limit = placed.limit;
    const bool varies = limit.least != 1.0F && limit.mix != 0.0F && limit.coverage.kind != shader_coverage_kind_constant;
    const auto read = [&](const float2 place)
                          __attribute__((always_inline)) { return limit_amount(limit, with<&Site::image, &Site::position>(site, mask, place), [&] { return content_at(at, place); }); };
    const auto held = [&](const thread Effect& effect) __attribute__((always_inline)) {
        const float amount = site.touches(site.position, float2(placed.spread)) ? read(site.position) : 0.0F;
        return effect_masked(effect, at, Effect_mask{amount, varies, read}, limit.blending, placed.keeps_reach != 0U);
    };
    return load_record<Effect>(record, size, [&] { return at.center(); }, held);
}

// --- [PLACES]

template <typename Layer>
[[gnu::always_inline]] static inline auto layered(const Site site, const Layer layer) -> Layer_site<Layer> {
    return {with<&Site::color>(site, layer.sample(site.position)), layer};
}

template <typename Effect, typename Layer, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Site>()))>
static inline auto effect_site(const Layer_site<Layer> at, int) -> Site {
    return at.site;
}

template <typename Effect, typename Layer>
static inline auto effect_site(const Layer_site<Layer> at, long) -> Layer_site<Layer> {
    return at;
}

static inline auto part_of(Effect_picture image, const packed_float4 part) -> Effect_picture { return with<&Effect_picture::part>(image, float4(part)); }

static inline auto texture_site(const uint2 pixel, const uint2 extent, const shader_effect_frame frame, const Effect_picture image = {}, const float4 margin = float4(0.0F)) -> Site {
    return {float4(float2(0.0F), float2(extent) * frame.pixel - margin.xy - margin.zw), shading::sample_position(pixel) * frame.pixel - margin.xy, frame.pixel, frame.encoding, image};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect>
[[kernel]] void effect_drawn(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> source [[texture(1)]],
    const metal::texture2d<float> picture [[texture(2)]],
    const metal::texture2d<float> mask [[texture(3)]],
    const metal::texture2d<float> levels [[texture(4)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device effect_placement* const placement [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const effect_placement placed = *placement;
    const float4 margin(placed.margin);
    const Site place = texture_site(pixel, extent, frame, part_of(picture, placed.picture), margin);
    const float4 color = metal::is_null_texture(source) ? float4(1.0F) : source.read(pixel);
    const Site site = with<&Site::color, &Site::colors, &Site::payload, &Site::reads>(place, color, colors, step_after<Effect>(record), placed.reads);
    const Texture_layer layer{source, levels, float4(-margin.xy, float2(extent) * frame.pixel)};
    output.write(applied<Effect>(effect_site<Effect>(Layer_site<Texture_layer>{site, layer}, 0), record, frame.size, part_of(mask, placed.mask), placed), pixel);
}

#define INSTANTIATE_NAMED_EFFECT(name, ...) INSTANTIATE_KERNEL(name, effect_drawn, __VA_ARGS__)

#define INSTANTIATE_EFFECT(record) INSTANTIATE_NAMED_EFFECT(#record, record)

#endif
