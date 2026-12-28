#pragma once

#include "coverage.h"
#include "fields.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/imaging/filters/blur.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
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

typedef struct effect_picture_part {
    packed_float4 area MEANING("Part of its image, as origin and size in shares of it");
    uint32_t texels
        MEANING("Bytes from the placement to a grid of floats that stands in for an image, row by row. Numbers pass through it as they are, where a view converts the colors of an image. 0 for none");
    uint32_t width MEANING("Texels across the grid");
    uint32_t height;
    uint32_t lanes PARAMETER(parameter_unit_one, 1U, 4U, "Floats of a texel. The lanes it leaves out read 0, and 1 for the fourth, as those of a texture do");
} effect_picture_part;

typedef struct effect_placement {
    float mix PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the effect in the result. A mask is a field this follows");
    uint32_t masked PARAMETER(parameter_unit_one, 0U, 1U, "1 where mix follows a field, so an effect that moves content reads it at each place it samples");
    uint32_t keeps_reach PARAMETER(parameter_unit_one, 0U, 1U, "1 to mix the finished picture by that share, where the effect would scale its reach by it");
    uint32_t reads PARAMETER(parameter_unit_one, 1U, effect_most_reads, "Most reads of the layer a pixel takes to soften it") USUAL(8, 64);
    Blending_parameters blending MEANING("How the effect joins what it lies on");
    packed_float4 margin MEANING("Points the canvas runs on past the layer: left, top, right and bottom");
    packed_float2 spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past the layer the effect draws, across and down");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of the picture, for fields that move");
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the picture is exposed, over which a moving field is averaged");
    float pixel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across a pixel of the canvas. A view measures its own") USUAL(0.25F, 1.0F);
    shading_color_encoding encoding MEANING("Form of the colors of the canvas. A view finds its own");
    uint32_t image
        MEANING("Place of the effect's own picture among the effect_picture_part rows after this record, counted from 1. 0 for none. The pictures its fields read come first, by their slots");
    uint32_t chain MEANING("Bytes from this record to the lowered fields, 0 where every control holds its number. They drive this record and that of the effect as one, the effect's right behind it");
} effect_placement;

static_assert(sizeof(effect_picture_part) == 32U && alignof(effect_picture_part) == 4U);
static_assert(sizeof(effect_placement) == 96U && alignof(effect_placement) == 4U);
static_assert(__builtin_offsetof(effect_placement, blending) == 16U && __builtin_offsetof(effect_placement, margin) == 48U && __builtin_offsetof(effect_placement, image) == 88U);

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
    const device effect_picture_part* part = nullptr;
    const device float* texels = nullptr;

    Effect_picture() = default;

    Effect_picture(const metal::texture2d<float> image)
        : texture(image) {}

    Effect_picture(const metal::texture2d<half> image)
        : packed(image) {}

    auto numbers() const -> bool { return texels != nullptr; }

    auto held() const -> bool { return numbers() || !metal::is_null_texture(texture) || !metal::is_null_texture(packed); }

    auto area() const -> float4 { return part != nullptr ? float4(part->area) : float4(0.0F, 0.0F, 1.0F, 1.0F); }

    auto whole() const -> float2 { return float2(metal::is_null_texture(texture) ? texture_extent(packed) : texture_extent(texture)); }

    auto size() const -> float2 { return numbers() ? float2(part->width, part->height) : area().zw * whole(); }

    auto entire() const -> bool { return !numbers() && !metal::is_null_texture(texture) && metal::all(area() == float4(0.0F, 0.0F, 1.0F, 1.0F)); }

    auto get_width(const uint level = 0U) const -> uint { return held() ? metal::max(uint(metal::rint(size().x)) >> level, 1U) : 0U; }

    auto get_height(const uint level = 0U) const -> uint { return held() ? metal::max(uint(metal::rint(size().y)) >> level, 1U) : 0U; }

    auto get_num_mip_levels() const -> uint { return entire() ? texture.get_num_mip_levels() : uint(held()); }

    auto sample(const metal::sampler filter, const float2 uv) const -> float4 {
        const auto imaged = [&] {
            const float4 shown = area();
            const float2 inset = metal::min(0.5F / metal::max(size(), 1.0F), 0.5F);
            const float2 at = shown.xy + shown.zw * metal::clamp(uv, inset, 1.0F - inset);
            return metal::is_null_texture(texture) ? float4(packed.sample(filter, at)) : texture.sample(filter, at);
        };
        return numbers() ? bilinear(*this, uv * size()) : imaged();
    }

    auto sample(const float2 uv) const -> float4 {
        constexpr metal::sampler linear(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
        return sample(linear, uv);
    }

    auto read(const uint2 texel, const uint level = 0U) const -> float4 {
        const auto imaged = [&] {
            const uint2 at = uint2(metal::rint(area().xy * whole())) + texel;
            return metal::is_null_texture(texture) ? float4(packed.read(at)) : texture.read(at, level);
        };
        const auto numbered = [&] {
            const device float* const first = texels + part->lanes * (texel.y * part->width + texel.x);
            return lanes_of<4, float>([&](const int lane) { return uint(lane) < part->lanes ? first[lane] : float(lane == 3); });
        };
        return numbers() ? numbered() : imaged();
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

struct Placed_rows {
    const device uchar* bytes;

    explicit Placed_rows(const device void* const placement)
        : bytes(static_cast<const device uchar*>(placement)) {}

    auto chain(const uint offset) const -> const device uchar* { return offset != 0U ? bytes + offset : nullptr; }

    auto picture(const Effect_picture image, const uint index) const -> Effect_picture {
        const device auto* const part = reinterpret_cast<const device effect_picture_part*>(bytes + sizeof(effect_placement)) + index;
        return with<&Effect_picture::part, &Effect_picture::texels>(image, part, reinterpret_cast<const device float*>(chain(part->texels)));
    }
};

template <typename Read>
struct Effect_mask {
    float amount;
    bool varies;
    Read read;

    auto operator()(const float2 at) const -> float { return varies ? read(at) : amount; }

    auto kept(const bool reach) const -> Effect_mask { return {reach ? 1.0F : amount, !reach && varies, read}; }
};

template <typename Read>
Effect_mask(float, bool, Read) -> Effect_mask<Read>;

template <typename Read>
struct Effect_elements {
    Read read;

    [[gnu::always_inline]] auto operator()(const float2 at) const { return read(at); }

    template <uint Most>
    [[gnu::always_inline]] auto rows(const float2 at, const uint first = 0U, const uint size = ~0U) const -> Field_answers<Most> {
        return read.template rows<Most>(at, first, size);
    }

    [[gnu::always_inline]] auto scatter(const uint first, const float2 center, const metal::float2x2 axes) const { return read.scatter(first, center, axes); }

    [[gnu::always_inline]] auto scatter(const uint first, const float2 center, const float2 scale) const {
        return scatter(first, center, metal::float2x2(float2(scale.x, 0.0F), float2(0.0F, scale.y)));
    }
};

template <typename Read>
Effect_elements(Read) -> Effect_elements<Read>;

template <typename Effect, bool Varied, typename Fields>
struct Followed_effect {
    const thread Fields& fields;
    const device uchar* chain;
    const thread effect_placement& placed;
    const thread Effect& effect;

    [[gnu::always_inline]] auto operator()(const float2 place) const -> Effect {
        if constexpr (Varied) {
            return fields.driven(chain, place, Placed_effect<effect_placement, Effect>{placed, effect}, field_reach_element).effect;
        } else {
            return effect;
        }
    }

    template <uint Most>
    [[gnu::always_inline]] auto rows(const float2 place, const uint first, const uint size) const -> Field_answers<Most> {
        constexpr uint row = sizeof(metal_step_header);
        if constexpr (Varied) {
            return fields.template answered<Most>(chain, place, sizeof(effect_placement) + (sizeof(Effect) + row - 1U) / row * row + first, size);
        } else {
            return {};
        }
    }

    [[gnu::always_inline]] auto scatter(const uint first, const float2 center, const metal::float2x2 axes) const {
        if constexpr (Varied) {
            return fields.scattered(chain, center, axes, sizeof(effect_placement) + first);
        } else {
            return Scatter_plain{};
        }
    }
};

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
[[gnu::always_inline]] static inline auto softened(const Layer_site<Layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    return blurs::gathered(at.clamped_linear(), place, spread, at.site.reads, at.site.draw());
}

[[gnu::always_inline]] static inline auto softened(const Layer_site<Texture_layer> at, const float2 place, const metal::float2x2 spread) -> float4 {
    const auto measured = [&] {
        const blurs::Overlapping_levels levels{at.layer.levels, at.site.bounds.zw};
        const float4 color = blurs::softened(levels, at.site.within(place) - at.site.bounds.xy, blurs::spread_of(spread), at.site.reads, imaging_blur_edge_clamp);
        return float4(gamut_converted(color.rgb, at.site.encoding, {}), color.a);
    };
    return !metal::is_null_texture(at.layer.levels) && at.layer.levels.get_num_mip_levels() > 1U ? measured() : blurs::gathered(at.clamped_linear(), place, spread, at.site.reads, at.site.draw());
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
            return sum + octave.weight * octave.amplitude * float2(perlin_noise(place * octave.frequency, branch(branch(0U, octave.index), field.seed)), 1.0F);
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

// --- [SCATTER]

template <typename Color>
struct Scatter_reader {
    Site frame;
    shader_scatter placement;
    packed_float2 center;
    packed_float2 scale;
    [[no_unique_address]] Color color;

    [[gnu::always_inline]] auto at(const shader_coverage coverage, const float most, const float least, const float2 site) const -> float {
        const float2 position = metal::fma(site, float2(scale), float2(center));
        return least == 1.0F ? most : varied(most, least, covered(coverage, with<&Site::position>(frame, position), [sample = color, position] { return sample(position); }));
    }

    [[gnu::always_inline]] auto operator()(const thread metal_scatter_parameters& scatter, const float2 site) const -> Scatter_numbers {
        const float4 least(placement.least);
        return {
            at(placement.density, scatter.density, least.x, site),
            at(placement.size, scatter.size, least.y, site),
            at(placement.gain, scatter.gain, least.z, site),
            at(placement.attractor, scatter.attractor, least.w, site)
        };
    }

    auto operator()(const metal_table_texture, const float2) const -> float2 { return float2(0.0F); }
};

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color, const float2 center, const float2 scale) -> Scatter_reader<Color> {
    return {frame, placement, packed_float2(center), packed_float2(scale), color};
}

template <typename Color>
[[gnu::always_inline]] static inline auto scatter_reader(const shader_scatter placement, const Site frame, const Color color) -> Scatter_reader<Color> {
    return scatter_reader(placement, frame, color, frame.middle(), float2(metal::min(frame.bounds.z, frame.bounds.w)));
}

// --- [MASKING]

static inline auto dissolved_share(const Site site, const Blending_parameters blending, const float share) -> float {
    const auto threshold = [&] { return dissolve_threshold(as_type<uint2>(int2(metal::floor(site.texel()))), 0U); };
    return blending.mode == blending_mode_code_dissolve ? float(threshold() < share) : share;
}

static inline auto effect_mixed(const shading_color_encoding encoding, const Blending_parameters blending, const float4 under, const float4 over, const float share) -> float4 {
    const bool stored = blending.space == blending_space_code_signal;
    const auto entered = [&](const float4 color) { return stored ? color : display_decoded(color, encoding); };
    const float4 backdrop = entered(under);
    const float4 source = entered(over);
    const float4 joined(blended_emission(blending, backdrop, packed_layer(source)), source.a);
    const float4 color = crossfaded(backdrop, joined, share);
    return stored ? color : display_encoded(color, encoding);
}

template <typename T>
static inline auto stored(const Site, const metal::vec<T, 4> color) -> float4 {
    return float4(color);
}

static inline auto stored(const Site at, const Lit_layer drawn) -> float4 { return at.shown(drawn); }

template <typename Effect,
    typename At,
    typename Read,
    typename Element,
    typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<At>(), metal::declval<Effect_mask<Read>>(), metal::declval<Effect_elements<Element>>()))>
[[gnu::always_inline]] static inline auto altered(
    const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Effect_elements<Element> elements, const bool keeps_reach, int, int, int) -> Altered {
    return {stored(at, drawn(effect, at, mask.kept(keeps_reach), elements)), keeps_reach ? mask.amount : 1.0F};
}

template <typename Effect, typename At, typename Read, typename Element, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<At>(), metal::declval<Effect_mask<Read>>()))>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Effect_elements<Element>, const bool keeps_reach, int, int, long)
    -> Altered {
    return {stored(at, drawn(effect, at, mask.kept(keeps_reach))), keeps_reach ? mask.amount : 1.0F};
}

template <typename Effect,
    typename At,
    typename Read,
    typename Element,
    typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<At>(), metal::declval<Effect_elements<Element>>()))>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Effect_elements<Element> elements, const bool, int, long, long)
    -> Altered {
    return {stored(at, drawn(effect, at, elements)), mask.amount};
}

template <typename Effect, typename At, typename Read, typename Element>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Effect_elements<Element>, const bool, long, long, long) -> Altered {
    return {stored(at, drawn(effect, at)), mask.amount};
}

template <typename Effect, typename At, typename Read, typename Element>
[[gnu::always_inline]] static inline auto effect_masked(
    const thread Effect& effect, const At at, const Effect_mask<Read> mask, const Effect_elements<Element> elements, const Blending_parameters blending, const bool keeps_reach) -> float4 {
    const Site site(at);
    const bool applies = mask.amount > 0.0F;
    const auto in_quad = [&]() __attribute__((always_inline)) {
        const Altered found = altered(effect, at, mask, elements, keeps_reach, 0, 0, 0);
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

template <typename Effect, bool Varied, typename At, typename Pictures>
[[gnu::always_inline]] static inline auto applied(
    const At at, const device void* const record, const int size, const thread effect_placement& placed, const device uchar* const chain, const Field_textures textures, const Pictures pictures)
    -> float4 {
    const Site site(at);
    const auto content = [&](const float2 place) __attribute__((always_inline)) { return unpremultiply(site.linear(content_at(at, place))); };
    const Effect_fields fields{site.bounds, site.pixel, placed.time, placed.shutter, textures, content, pictures};
    const auto share = [&](const float2 place) __attribute__((always_inline)) -> float {
        if constexpr (Varied) {
            return metal::saturate(fields.driven(chain, place, placed).mix);
        } else {
            return metal::saturate(placed.mix);
        }
    };
    const auto laid = [&](const thread effect_placement& here, const thread Effect& effect) __attribute__((always_inline)) {
        const float amount = site.touches(site.position, float2(here.spread)) ? metal::saturate(here.mix) : 0.0F;
        const Followed_effect<Effect, Varied, decltype(fields)> element{fields, chain, placed, effect};
        return effect_masked(effect, at, Effect_mask{amount, Varied && placed.masked != 0U, share}, Effect_elements{element}, here.blending, placed.keeps_reach != 0U);
    };
    const auto held = [&](const thread Effect& effect) __attribute__((always_inline)) -> float4 {
        if constexpr (Varied) {
            const auto driven = fields.driven(chain, site.position, Placed_effect<effect_placement, Effect>{placed, effect});
            return laid(driven.placement, driven.effect);
        } else {
            return laid(placed, effect);
        }
    };
    return load_record<Effect>(record, size, [&] { return at.center(); }, held);
}

// --- [PLACES]

template <typename Layer>
[[gnu::always_inline]] static inline auto layered(const Site site, const Layer layer) -> Layer_site<Layer> {
    return {with<&Site::color>(site, layer.sample(site.position)), layer};
}

template <typename Effect, typename Layer, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Site>()))>
static inline auto effect_site(const Layer_site<Layer> at, int, int, int, int) -> Site {
    return at.site;
}

template <typename Effect, typename Layer, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Site>(), metal::declval<Effect_mask<Layer>>()))>
static inline auto effect_site(const Layer_site<Layer> at, int, int, int, long) -> Site {
    return at.site;
}

template <typename Effect, typename Layer, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Site>(), metal::declval<Effect_elements<Layer>>()))>
static inline auto effect_site(const Layer_site<Layer> at, int, int, long, long) -> Site {
    return at.site;
}

template <typename Effect,
    typename Layer,
    typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Site>(), metal::declval<Effect_mask<Layer>>(), metal::declval<Effect_elements<Layer>>()))>
static inline auto effect_site(const Layer_site<Layer> at, int, long, long, long) -> Site {
    return at.site;
}

template <typename Effect, typename Layer>
static inline auto effect_site(const Layer_site<Layer> at, long, long, long, long) -> Layer_site<Layer> {
    return at;
}

static inline auto texture_site(const uint2 pixel, const uint2 extent, const float width, const shading_color_encoding encoding, const Effect_picture image = {}, const float4 margin = float4(0.0F))
    -> Site {
    return {float4(float2(0.0F), float2(extent) * width - margin.xy - margin.zw), shading::sample_position(pixel) * width - margin.xy, width, encoding, image};
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect, bool Varied>
[[kernel]] void effect_drawn(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> source [[texture(1)]],
    const metal::texture2d<float> levels [[texture(2)]],
    const device effect_placement* const placement [[buffer(0)]],
    const device Effect* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device Texture_picture* const images [[buffer(3)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const effect_placement placed = *placement;
    const Placed_rows rows(placement);
    const float4 margin(placed.margin);
    const auto picture = [&](const uint index) { return rows.picture(images[index].texture, index); };
    const Site place = texture_site(pixel, extent, placed.pixel, placed.encoding, placed.image != 0U ? picture(placed.image - 1U) : Effect_picture{}, margin);
    const float4 color = metal::is_null_texture(source) ? float4(1.0F) : source.read(pixel);
    const Site site = with<&Site::color, &Site::colors, &Site::payload, &Site::reads>(place, color, colors, step_after<Effect>(record), placed.reads);
    const Texture_layer layer{source, levels, float4(-margin.xy, float2(extent) * placed.pixel)};
    const auto at = effect_site<Effect>(Layer_site<Texture_layer>{site, layer}, 0, 0, 0, 0);
    output.write(applied<Effect, Varied>(at, record, int(sizeof(Effect)), placed, rows.chain(placed.chain), Field_textures{images, place.bounds.zw}, picture), pixel);
}

#define INSTANTIATE_NAMED_EFFECT(name, ...) \
    INSTANTIATE(name, kernel, effect_drawn, __VA_ARGS__, false); \
    INSTANTIATE(name "_varied", kernel, effect_drawn, __VA_ARGS__, true)

#define INSTANTIATE_EFFECT(record) INSTANTIATE_NAMED_EFFECT(#record, record)

#endif
