#pragma once

#ifdef __METAL_VERSION__

#include <metal_stdlib>

#include "coverage.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/instantiation.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#include "graphics/shading/varying.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint effect_most_reads = 256U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Lit_layer {
    float4 matter;
    float3 light;
};

struct Site {
    float4 bounds;
    float2 position;
    float pixel;
    metal_display_encoding encoding;
    metal::texture2d<half> image;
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

    auto within(const float2 at) const -> float2 {
        const float2 inset = 0.5F * metal::min(float2(pixel), bounds.zw);
        return metal::clamp(at, bounds.xy + inset, bounds.xy + bounds.zw - inset);
    }

    auto center() const -> float4 { return color; }

    auto straight(const uint index) const -> float4 { return unpremultiply(float4(colors[index])); }

    auto light(const uint index) const -> float3 { return display_decoded(straight(index).rgb, encoding); }

    auto ink(const uint index) const -> float4 { return unpremultiply(linear(colors[index])); }

    template <typename T>
    auto linear(const metal::vec<T, 4> stored) const -> float4 {
        return display_decoded_premultiplied(float4(stored), encoding);
    }

    auto shown(const float4 light) const -> float4 { return display_encoded_premultiplied(light, encoding); }

    auto shown(const Lit_layer drawn) const -> float4;

    template <typename T>
    auto items() const -> const device T* {
        return reinterpret_cast<const device T*>(payload);
    }
};

struct Texture_layer {
    metal::texture2d<float> texture;
    metal::texture2d<float> levels;
    float2 scale;

    auto sample(const float2 position) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return texture.sample(linear, position * scale);
    }

    auto softened() const -> bool { return !metal::is_null_texture(levels) && levels.get_num_mip_levels() > 1U; }

    auto soft(const float2 position, const float texels) const -> float4 {
        constexpr metal::sampler trilinear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        constexpr float box_variance = 1.0F / 12.0F;
        constexpr float spline_variance = 1.0F / 3.0F;
        const float wanted = 0.5F * metal::log2(metal::max((texels * texels + box_variance) / (spline_variance + box_variance), 1.0F));
        const float level = metal::min(wanted, float(levels.get_num_mip_levels() - 1U));
        const float2 size = float2(texture_extent(levels, uint(metal::ceil(level))));
        const auto read = [&](const float2 texel, const float weight) { return levels.sample(trilinear, texel / size, metal::level(level)) * weight; };
        return cubic_bspline_taps(read, position * scale * size - 0.5F, bool2(true));
    }
};

template <typename Layer>
struct Layer_site {
    Site site;
    Layer layer;

    operator Site() const { return site; }

    auto sample(const float2 at) const -> float4 { return site.contains(at) ? float4(layer.sample(at)) : float4(0.0F); }

    auto clamped(const float2 at) const -> float4 { return float4(layer.sample(site.within(at))); }

    auto clamped_linear() const {
        return [at = site, source = layer](const float2 point) __attribute__((always_inline)) { return at.linear(source.sample(at.within(point))); };
    }

    auto tap(const float2 offset) const -> float4 { return sample(site.position + offset); }

    auto center() const -> float4 { return sample(site.position); }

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

static inline auto lit(const metal_display_encoding encoding, const float4 matter, const float3 light) -> float4 {
    return display_encoded_premultiplied(float4(matter.rgb + attenuated(light, float3(matter.a)), matter.a), encoding);
}

static inline auto lit_matter(const metal_display_encoding encoding, const float4 matter, const float3 light) -> float4 {
    return lit(encoding, matter, light) + float4(attenuated(display_encoded(light, encoding), float3(1.0F - matter.a)), 0.0F);
}

static inline auto lit_surface(const metal_display_encoding encoding, const float4 base, const float3 light) -> float4 { return lit(encoding, display_decoded_premultiplied(base, encoding), light); }

static inline auto lit_space(const metal_display_encoding encoding, const float4 base, const float3 light) -> float4 {
    return lit_matter(encoding, display_decoded_premultiplied(base, encoding), light);
}

inline auto Site::shown(const Lit_layer drawn) const -> float4 { return lit_matter(encoding, drawn.matter, drawn.light); }

template <typename Map>
static inline auto map_straight(const float4 color, const Map map) -> float4 {
    return color.a < 1e-4F ? color : premultiply(float4(map(color.rgb / color.a), color.a));
}

static inline auto convert_display_encoding(const float4 color, const metal_display_encoding source, const metal_display_encoding destination) -> float4 {
    return source == destination ? color : display_encoded_premultiplied(display_decoded_premultiplied(color, source), destination);
}

// --- [SOFTENING]

template <typename Layer>
[[gnu::always_inline]] static inline auto gathered(const Layer_site<Layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    const Steps<effect_most_reads> steps(metal::max(at.site.reads, 1U));
    const auto turned = spread * rotation(math_tau * sample_sequence(as_type<uint2>(int2(metal::floor(at.site.texel()))), 0U, 0U)(0U).scalar());
    const float evened = metal::rsqrt(1.0F - 0.5F * M_LN2_F / float(steps.count));
    const auto taps = disc_taps(steps, [=](const float share) { return evened * metal::sqrt(-2.0F * metal::log(1.0F - share)); });
    const auto tap = at.clamped_linear();
    return taps(float4(0.0F), [&](const float2 offset, const float4 held) { return held + tap(place + turned * offset); }) / float(steps.count);
}

template <typename Layer>
[[gnu::always_inline]] static inline auto softened(const Layer_site<Layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    return gathered(at, place, spread);
}

[[gnu::always_inline]] static inline auto softened(const Layer_site<Texture_layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    constexpr float reach = 5.0F;
    const auto measured = [&] {
        const float2 lengths(metal::length(spread[0]), metal::length(spread[1]));
        const bool first = lengths.x >= lengths.y;
        const float longest = first ? lengths.x : lengths.y;
        const float narrow = metal::max3(first ? lengths.y : lengths.x, reach * longest / float(metal::max(at.site.reads, 1U)), FLT_MIN);
        const float remaining = metal::sqrt(metal::max(longest * longest - narrow * narrow, 0.0F));
        const float2 axis = (first ? spread[0] : spread[1]) * (remaining / longest);
        const Steps<effect_most_reads> steps(metal::max(metal::ceil(reach * remaining / narrow), 1.0F));
        const metal::float2x4 sum = fold(steps, metal::float2x4(0.0F), [&](const uint index, const metal::float2x4 held) {
            const float step = steps.count > 1U ? reach * ((float(index) + 0.5F) / float(steps.count) - 0.5F) : 0.0F;
            return held + metal::exp(-0.5F * step * step) * metal::float2x4(at.layer.soft(at.site.within(place + step * axis), narrow / at.site.pixel), float4(1.0F));
        });
        const float4 color = sum[0] / sum[1];
        return float4(gamut_decoded(color.rgb, at.site.encoding), color.a);
    };
    return at.layer.softened() ? measured() : gathered(at, place, spread);
}

template <typename Layer>
inline auto Layer_site<Layer>::soft(const float2 at, const metal::float2x2 spread) const -> float4 {
    return metal::any(spread[0] != 0.0F) || metal::any(spread[1] != 0.0F) ? softened(*this, at, spread) : clamped_linear()(at);
}

// --- [COVERAGE]

static inline auto coverage_value(const shader_coverage field, const float value) -> float { return field.inverted != 0U ? 1.0F - metal::saturate(value) : metal::saturate(value); }

static inline auto fitted_coverage_uv(const shader_coverage_kind fit, const float2 uv, const float2 extent, const float2 size) -> float2 {
    const float2 target = metal::max(extent, float2(1e-4F));
    const float2 scales = target / metal::max(size, 1.0F);
    const float2 filled = fit == shader_coverage_kind_stretched ? target : size * (fit == shader_coverage_kind_contained ? metal::min(scales.x, scales.y) : metal::max(scales.x, scales.y));
    return 0.5F + (uv - 0.5F) * target / metal::max(filled, 1e-4F);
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
        return 1.0F - metal::smoothstep(-0.5F, 0.5F, distance / metal::max(field.feather * side, 1e-4F));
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
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_zero, metal::filter::linear);
        return float(at.image.sample(linear, fitted_coverage_uv(field.kind, uv, at.bounds.zw, float2(at.image.get_width(), at.image.get_height()))).a);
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
            return light_coverage(field, display_decoded_premultiplied(float4(color()), at.encoding));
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

static inline auto effect_mixed(const metal_display_encoding encoding, const Blending_parameters blending, const float4 under, const float4 over, const float share) -> float4 {
    const bool replacing = replaces(blending.mode);
    const bool displayed = !replacing && blending.space == blending_space_code_display && blending.white == 1.0F && transferred(encoding);
    const bool stored = displayed || blending.space == blending_space_code_signal;
    const auto entered = [&](const float4 color) { return stored ? color : display_decoded_premultiplied(color, encoding); };
    const float4 backdrop = entered(under);
    const float4 source = entered(over);
    const auto joined = [&] { return float4(blended_emission(stored ? signal_blending(blending.mode, blending.white) : blending, backdrop, packed_layer(source)), source.a); };
    const float4 color = crossfaded(backdrop, replacing ? source : joined(), share);
    return stored ? color : display_encoded_premultiplied(color, encoding);
}

static inline auto stored(const Site, const float4 color) -> float4 { return color; }

static inline auto stored(const Site at, const Lit_layer drawn) -> float4 { return at.shown(drawn); }

template <typename Effect, typename At, typename Read>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, int) -> decltype(void(drawn(effect, at, mask)), Altered{}) {
    return {stored(at, drawn(effect, at, mask)), 1.0F};
}

template <typename Effect, typename At, typename Read>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, long) -> Altered {
    return {stored(at, drawn(effect, at)), mask.amount};
}

template <typename Effect, typename At, typename Read>
[[gnu::always_inline]] static inline auto effect_masked(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Blending_parameters blending) -> float4 {
    const Site site(at);
    const bool applies = mask.amount > 0.0F;
    const auto in_quad = [&]() __attribute__((always_inline)) {
        const Altered found = altered(effect, at, mask, 0);
        const float share = dissolved_share(site, blending, found.share);
        const auto joined = [&] { return effect_mixed(site.encoding, blending, at.center(), found.color, share); };
        return !applies ? at.center() : share >= 1.0F && replaces(blending.mode) ? found.color : joined();
    };
    return metal::quad_any(applies) ? in_quad() : at.center();
}

template <typename Effect, typename At, typename Content>
[[gnu::always_inline]] static inline auto applied(
    const At at, const device void* const record, const int size, const metal::texture2d<half> image, const device void* const limit, const int limit_size, const Content content) -> float4 {
    const auto missing = [&] { return at.center(); };
    const auto held = [&](const thread Effect& effect) {
        return load_record<shader_limit>(limit, limit_size, missing, [&](const shader_limit found) {
            const Site seen = with<&Site::image>(Site(at), image);
            const bool varies = found.least != 1.0F && found.mix != 0.0F && found.coverage.kind != shader_coverage_kind_constant;
            const auto read = [&](const float2 place) { return limit_amount(found, with<&Site::position>(seen, place), [&] { return content(place); }); };
            return effect_masked(effect, at, Effect_mask{read(seen.position), varies, read}, found.blending);
        });
    };
    return load_record<Effect>(record, size, missing, held);
}

// --- [PLACES]

template <typename Effect, typename Layer>
static inline auto effect_site(const Layer_site<Layer> at, int) -> decltype(void(drawn(metal::declval<const Effect>(), metal::declval<Site>())), Site{}) {
    return at.site;
}

template <typename Effect, typename Layer>
static inline auto effect_site(const Layer_site<Layer> at, long) -> Layer_site<Layer> {
    return at;
}

static inline auto texture_site(const uint2 pixel, const uint2 extent, const shader_effect_frame frame, const metal::texture2d<half> image = {}) -> Site {
    return {float4(float2(0.0F), float2(extent) * frame.pixel), shading::sample_position(pixel) * frame.pixel, frame.pixel, frame.encoding, image};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect>
[[kernel]] void effect_drawn(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> source [[texture(1)]],
    const metal::texture2d<half> image [[texture(2)]],
    const metal::texture2d<half> mask [[texture(3)]],
    const metal::texture2d<float> levels [[texture(4)]],
    const metal::texture2d<float> given [[texture(5)]],
    constant shader_effect_frame& frame [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device shader_limit* const limit [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const Site place = texture_site(pixel, texture_extent(output), frame, image);
    const Texture_layer layer{source, levels, 1.0F / place.bounds.zw};
    const Texture_layer content{given, levels, layer.scale};
    const float4 color = metal::is_null_texture(source) ? float4(1.0F) : layer.sample(place.position);
    const Site site = with<&Site::color, &Site::colors, &Site::payload>(place, color, colors, step_after<Effect>(record));
    const auto seen = [&](const float2 at) { return metal::is_null_texture(source) ? color : metal::is_null_texture(given) ? layer.sample(at) : content.sample(at); };
    output.write(applied<Effect>(effect_site<Effect>(Layer_site<Texture_layer>{site, layer}, 0), record, frame.size, mask, limit, int(sizeof(shader_limit)), seen), pixel);
}

#define INSTANTIATE_NAMED_EFFECT(name, ...) INSTANTIATE_KERNEL(name, effect_drawn, __VA_ARGS__)

#define INSTANTIATE_EFFECT(record) INSTANTIATE_NAMED_EFFECT(#record, record)

#endif
