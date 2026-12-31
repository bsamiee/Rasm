#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/blending.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include <metal_stdlib>

#include "graphics/imaging/filters/blur.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/scatter.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"

#include "fields.h"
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

typedef enum __attribute__((enum_extensibility(closed))) effect_backing : uint32_t {
    effect_backing_white MEANING("Opaque white, as a view fills its shape before an effect colors it"),
    effect_backing_black MEANING("Opaque black, on which light alone shows"),
    effect_backing_clear MEANING("Nothing, for elements that are laid over something later")
} effect_backing;

typedef struct effect_placement {
    float mix PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the effect in the result. A mask is a field this follows");
    uint16_t masked PARAMETER(parameter_unit_one, 0U, 1U, "1 where mix follows a field, so an effect that moves content reads it at each place it samples");
    uint16_t keeps_reach PARAMETER(parameter_unit_one, 0U, 1U, "1 to mix the finished picture by that share, where the effect would scale its reach by it");
    uint32_t reads PARAMETER(parameter_unit_one, 1U, effect_most_reads, "Most reads of the layer a pixel takes to soften it") USUAL(8, 64);
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the picture is exposed, over which a moving field is averaged");
    shading_blend_settings blending MEANING("How the effect joins what it lies on");
    packed_float4 margin MEANING("Points the canvas runs on past the layer: left, top, right and bottom");
    packed_float2 spread PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Points past the layer the effect draws, across and down");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time of the picture, for fields that move");
    packed_float2 texel PARAMETER(parameter_unit_drawing, 0x1p-10F, 1024.0F, "Points across and down a pixel of the canvas. A view measures its own") USUAL(0.25F, 1.0F);
    shading_color_encoding encoding MEANING("Form of the colors of the canvas. A view finds its own");
    uint32_t image
        MEANING("Place of the effect's own picture among the effect_picture_part rows after this record, counted from 1. 0 for none. The pictures its fields read come first, by their slots");
    uint32_t chain MEANING("Bytes from this record to the lowered fields, 0 where every control holds its number. They drive this record and that of the effect as one, the effect's right behind it");
    shading_texture_wrap across MEANING("What the effect reads to the left and right of its picture, which ends where the layer does, or the canvas where that ends first. A view holds its own "
                                        "content alone and reads its last pixel");
    shading_texture_wrap down MEANING("The same above and below it");
    effect_backing backing MEANING("What the effect lies on where no picture is given");
    uint32_t apart MEANING("1 where the controls count from the record of the effect, so none drives this one. 0 where they count from this record on");
} effect_placement;

#ifndef __METAL_VERSION__

typedef struct effect_canvas {
    shading_kernel_origin origin SUPPLIED("First pixel of the picture in the whole one, for a part of it. The drawing and the pictures of its fields lie over the whole");
    shading_kernel_origin whole SUPPLIED("Pixels of the whole picture, 0 where the picture is all of it");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Time its fields are read at");
    float shutter PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the picture is exposed, over which a moving field is averaged");
    float reach SUPPLIED("Pixels from its point any field reads what lies under the drawing, as field_lowered.reach answers it. 0 where none does");
    shading_color_encoding encoding MEANING("Form of the colors of the picture, of those below and of what lies under it");
    uint32_t color_count COUNTS("colors");
    const simd_half4* _Nullable COUNTED_BY(color_count) colors MEANING("Colors the record names by their place, premultiplied");
    const void* _Nullable fields MEANING("Chain field_graph_lower wrote for controls of the record, which count from it alone. Null where nothing follows");
} effect_canvas;

#endif

static_assert(sizeof(effect_picture_part) == 32U && alignof(effect_picture_part) == 4U);
static_assert(sizeof(effect_placement) == 112U && alignof(effect_placement) == 4U);
static_assert(__builtin_offsetof(effect_placement, blending) == 16U && __builtin_offsetof(effect_placement, texel) == 76U && __builtin_offsetof(effect_placement, image) == 88U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("The wider pixel dimension as a share of the shorter side of the canvas") static inline float effect_pixel_share(const packed_float2 extent, const packed_float2 texel) {
    return __builtin_fmaxf(texel.x, texel.y) / __builtin_fmaxf(__builtin_fminf(extent.x, extent.y), 1.0e-4F);
}

MEANING("Bytes from a placement to the fields behind this many effect_picture_part rows, 0 for more than one placement can address")
MEMBER(effect_placement, chainOffset(pictures:)) static inline uint32_t
effect_placement_chain_offset(const uint32_t pictures) {
    const uint64_t offset = sizeof(effect_placement) + STATIC_CAST(uint64_t, pictures) * sizeof(effect_picture_part);
    return offset <= ~0U ? STATIC_CAST(uint32_t, offset) : 0U;
}

static_assert(sizeof(effect_placement) % field_alignment == 0U && sizeof(effect_picture_part) % field_alignment == 0U);

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PICTURES]

struct Lit_layer {
    float4 matter;
    float3 light;
};

struct Effect_picture {
    metal::texture2d<float> texture = {};
    metal::texture2d<half> packed = {};
    const device effect_picture_part* part = nullptr;
    const device float* texels = nullptr;
    shading_color_encoding encoding MEANING("Form of the colors of its image, which it hands on as light. Linear Rec.709 for one read as it is stored") = {};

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

    auto sample(const float2 uv, const metal::sampler filter = unit_linear) const -> float4 {
        const auto imaged = [&] {
            const float4 shown = area();
            const float2 inset = metal::min(0.5F / metal::max(size(), 1.0F), 0.5F);
            const float2 at = shown.xy + shown.zw * metal::clamp(uv, inset, 1.0F - inset);
            return display_decoded(metal::is_null_texture(texture) ? float4(packed.sample(filter, at)) : texture.sample(filter, at), encoding);
        };
        return numbers() ? bilinear(*this, uv * size()) : imaged();
    }

    auto read(const uint2 texel, const uint level = 0U) const -> float4 {
        const auto imaged = [&] {
            const uint2 at = uint2(metal::rint(area().xy * whole())) + texel;
            return display_decoded(metal::is_null_texture(texture) ? float4(packed.read(at)) : texture.read(at, level), encoding);
        };
        const auto numbered = [&] {
            const uint2 at = metal::min(texel, uint2(part->width, part->height) - 1U);
            const device float* const first = texels + part->lanes * (at.y * part->width + at.x);
            return lanes_of<4, float>([&](const int lane) { return uint(lane) < part->lanes ? first[lane] : float(lane == 3); });
        };
        return numbers() ? numbered() : imaged();
    }
};

template <typename T>
struct Stored_rows {
    const device T* first;
    uint count;

    MEANING("Zero past the last") [[gnu::always_inline]] auto operator[](const uint index) const -> T { return index < count ? T(first[index]) : T{}; }
};

struct Site {
    float4 bounds;
    float2 position;
    float2 pitch MEANING("Points across and down a pixel");
    shading_color_encoding encoding;
    Effect_picture image;
    float4 color = float4(0.0F);
    const device half4* colors = nullptr;
    const device uchar* payload = nullptr;
    uint reads = 24U;
    uint color_count = 0U;
    uint payload_size MEANING("Bytes of the payload, the greatest number where whoever binds it does not state them") = ~0U;

    MEANING("Points across the wider side of a pixel, for filters of one radius") auto pixel() const -> float { return metal::max(pitch.x, pitch.y); }

    auto extent() const -> float2 { return metal::max(bounds.zw, float2(1e-4F)); }

    auto local() const -> float2 { return position - bounds.xy; }

    auto uv() const -> float2 { return local() / extent(); }

    auto middle() const -> float2 { return bounds.xy + 0.5F * bounds.zw; }

    auto centered() const -> float2 { return position - middle(); }

    auto half_size() const -> float2 { return 0.5F * extent(); }

    auto side() const -> float { return metal::min(extent().x, extent().y); }

    auto texel() const -> float2 { return local() / pitch; }

    auto contains(const float2 at) const -> bool { return metal::all(at >= bounds.xy && at < bounds.xy + bounds.zw); }

    auto touches(const float2 at, const float2 beyond) const -> bool {
        constexpr float most_of_half = 0.4375F;
        return metal::all(metal::abs(at - middle()) < 0.5F * bounds.zw + beyond + most_of_half * pitch);
    }

    auto within(const float2 at) const -> float2 {
        const float2 inset = 0.5F * metal::min(pitch, bounds.zw);
        return metal::clamp(at, bounds.xy + inset, bounds.xy + bounds.zw - inset);
    }

    auto clamped(const float2) const -> float4 { return color; }

    auto draw() const -> float { return sample_sequence(as_type<uint2>(int2(metal::floor(texel()))), 0U, 0U)(0U).scalar(); }

    MEANING("Premultiplied light of a stated color, clear past the last") auto light(const uint index) const -> float4 { return index < color_count ? linear(colors[index]) : float4(0.0F); }

    auto ink(const uint index) const -> float4 { return unpremultiply(light(index)); }

    template <typename T>
    auto linear(const metal::vec<T, 4> stored) const -> float4 {
        return display_decoded(float4(stored), encoding);
    }

    auto shown(const float4 light) const -> float4 { return display_encoded(light, encoding); }

    auto shown(const Lit_layer drawn) const -> float4;

    MEANING("Premultiplied light a share of the way through stated colors that stand evenly apart") auto blended(const uint first, const uint count, const float share) const -> float4 {
        const auto mixed = [&] {
            const float place = metal::saturate(share) * float(count - 1U);
            const uint low = uint(place);
            return metal::mix(light(first + low), light(first + metal::min(low + 1U, count - 1U)), place - float(low));
        };
        return count != 0U && first < color_count && count <= color_count - first ? mixed() : float4(0.0F);
    }

    MEANING("Rows of the payload behind this many of another kind") template <typename T, typename Before = T>
    auto items(const uint before = 0U) const -> Stored_rows<T> {
        const uint offset = before * uint(sizeof(Before));
        return before <= payload_size / uint(sizeof(Before)) ? Stored_rows<T>{reinterpret_cast<const device T*>(payload + offset), (payload_size - offset) / uint(sizeof(T))} : Stored_rows<T>{};
    }
};

struct Texture_layer {
    metal::texture2d<float> texture;
    metal::texture2d<float> levels;
    float4 canvas MEANING("Rectangle the picture is laid over, as origin and size in points");
    float2 pitch MEANING("Points across and down a pixel of what it is drawn on");
    shading_texture_wrap across;
    shading_texture_wrap down;
    float share = 1.0F;

    auto present() const -> bool { return !metal::is_null_texture(texture); }

    [[gnu::noinline]] static auto minified(const metal::texture2d<float> picture, const float2 point, const float2 texels, const shading_texture_wrap beside, const shading_texture_wrap below)
        -> float4 {
        return anisotropic(picture, point, metal::float2x2(float2(texels.x, 0.0F), float2(0.0F, texels.y)), beside, below);
    }

    auto read(const metal::texture2d<float> picture, const float2 at, const float2 spacing, const uint level, const shading_texture_wrap beside, const shading_texture_wrap below) const -> float4 {
        constexpr float even = 1.0F + 0x1p-10F;
        const float2 size = float2(texture_extent(picture));
        const float2 texels = pitch * size / canvas.zw;
        const float2 point = (at - canvas.xy) / canvas.zw * size;
        const float2 covered = metal::saturate(0.5F + metal::min(at - canvas.xy, canvas.xy + canvas.zw - at) / spacing);
        const bool2 ends(beside == shading_texture_wrap_transparent_black, below == shading_texture_wrap_transparent_black);
        const float2 shown = metal::select(float2(1.0F), covered, ends);
        const shading_texture_wrap aside = ends.x ? shading_texture_wrap_clamp : beside;
        const shading_texture_wrap under = ends.y ? shading_texture_wrap_clamp : below;
        const auto filtered = [&] { return level > 0U || metal::all(texels <= even) ? trilinear(picture, point, float(level), aside, under) : minified(picture, point, texels, aside, under); };
        return share > 0.0F ? share * shown.x * shown.y * filtered() : float4(0.0F);
    }

    auto sample(const float2 at) const -> float4 { return present() ? read(texture, at, pitch, 0U, shading_texture_wrap_transparent_black, shading_texture_wrap_transparent_black) : float4(0.0F); }

    auto held(const metal::texture2d<float> picture, const Site& site, const float2 at, const uint level = 0U) const -> float4 {
        const float2 first = metal::max(site.bounds.xy, canvas.xy);
        const float2 last = metal::min(site.bounds.xy + site.bounds.zw, canvas.xy + canvas.zw);
        const auto within = [&] {
            const Site part = with<&Site::bounds>(site, float4(first, last - first));
            const float3 place = wrapped_point(across, down, (at - first) / site.pitch, (last - first) / site.pitch);
            return place.z * read(picture, part.within(first + site.pitch * place.xy), site.pitch, level, shading_texture_wrap_clamp, shading_texture_wrap_clamp);
        };
        const bool whole = metal::all(first <= canvas.xy) && metal::all(last >= canvas.xy + canvas.zw);
        return metal::any(first >= last) ? float4(0.0F) : whole ? read(picture, at, site.pitch, level, across, down) : within();
    }
};

template <typename Layer>
static inline auto held(const Site& site, const Layer layer, const float2 at) -> float4 {
    return layer.sample(site.within(at));
}

static inline auto held(const Site& site, const Texture_layer layer, const float2 at) -> float4 { return layer.present() ? layer.held(layer.texture, site, at) : site.color; }

template <typename Layer>
struct Layer_site {
    Site site;
    Layer layer;

    operator Site() const { return site; }

    auto sample(const float2 at) const -> float4 { return layer.sample(at); }

    auto clamped(const float2 at) const -> float4 { return held(site, layer, at); }

    [[gnu::always_inline]] auto clamped_linear() const {
        return [at = site, source = layer](const float2 point) { return at.linear(held(at, source, point)); };
    }

    auto tap(const float2 offset) const -> float4 { return sample(site.position + offset); }

    auto center() const -> float4 { return site.color; }

    auto soft(float2 at, metal::float2x2 spread) const -> float4;
};

// --- [PLACEMENT]

struct Placed_rows {
    const device uchar* bytes;
    uint size;

    Placed_rows(const device void* const placement, const uint length)
        : bytes(static_cast<const device uchar*>(placement)), size(length) {}

    MEANING("Whether the image and the fields a placement names lie in these bytes, and the pictures they read among this many bound") auto fits(
        const thread effect_placement& placed, const uint images = ~0U) const -> bool {
        const uint rows = effect_placement_chain_offset(placed.image);
        const auto chained = [&] {
            const device auto* const header = reinterpret_cast<const device field_chain_header*>(bytes + placed.chain);
            const auto step = [&](const uint offset) { return field_step(*reinterpret_cast<const device field_step*>(bytes + placed.chain + offset)); };
            const auto follower = [&](const uint offset) { return field_follower(*reinterpret_cast<const device field_follower*>(bytes + placed.chain + offset)); };
            return header->bytes >= sizeof(field_chain_header) && header->bytes <= size - placed.chain && header->steps <= field_steps_limit
                   && header->steps <= (header->bytes - sizeof(field_chain_header)) / sizeof(field_step) && header->pictures <= images
                   && header->pictures <= (placed.chain - sizeof(effect_placement)) / sizeof(effect_picture_part) && field_chain_fits(*header, step, follower);
        };
        return rows != 0U && rows <= size && placed.image <= images
               && (placed.chain == 0U || (placed.chain >= rows && placed.chain % field_alignment == 0U && placed.chain <= size - sizeof(field_chain_header) && chained()));
    }

    auto chain(const uint offset) const -> const device uchar* { return offset != 0U ? bytes + offset : nullptr; }

    auto picture(const Effect_picture image, const uint index) const -> Effect_picture {
        const device auto* const part = reinterpret_cast<const device effect_picture_part*>(bytes + sizeof(effect_placement)) + index;
        const auto grid = [&] {
            return part->texels % alignof(float) == 0U && part->texels < size && part->lanes > 0U && part->lanes <= 4U && part->width > 0U && part->height > 0U
                   && ulong(part->width) * part->height <= (size - part->texels) / uint(sizeof(float)) / part->lanes;
        };
        return part->texels == 0U || grid() ? with<&Effect_picture::part, &Effect_picture::texels>(image, part, reinterpret_cast<const device float*>(chain(part->texels))) : Effect_picture{};
    }

    auto pictures(const device Texture_picture* const images) const {
        return [rows = *this, images](const uint index) { return rows.picture(images[index].texture, index); };
    }

    auto pictures(const metal::texture2d<half> image, const shading_color_encoding encoding) const {
        return [rows = *this, image, encoding](const uint index) { return with<&Effect_picture::encoding>(rows.picture(image, index), encoding); };
    }
};

static inline auto controls_before(const thread effect_placement& placed) -> uint { return placed.apart != 0U ? 0U - uint(sizeof(effect_placement)) : 0U; }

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

template <typename Effect, bool Varied, typename Fields>
struct Effect_elements {
    const thread Fields& fields;
    const device uchar* chain;
    const thread effect_placement& placed;
    const thread Effect& effect;

    [[gnu::always_inline]] auto operator()(const float2 place) const -> Effect {
        if constexpr (Varied) {
            return fields.driven(chain, place, Placed_effect<effect_placement, Effect>{placed, effect}, field_reach_element, controls_before(placed)).effect;
        } else {
            return effect;
        }
    }

    template <uint Most>
    [[gnu::always_inline]] auto rows(const float2 place, const uint first = 0U, const uint size = ~0U) const -> Field_answers<Most> {
        constexpr uint row = sizeof(parameter_step);
        if constexpr (Varied) {
            constexpr uint after = sizeof(effect_placement) + (sizeof(Effect) + row - 1U) / row * row;
            return fields.template answered<Most>(chain, place, controls_before(placed) + after + first, size);
        } else {
            return {};
        }
    }

    [[gnu::always_inline]] auto scatter(const uint first, const float2 center, const metal::float2x2 axes) const {
        if constexpr (Varied) {
            return fields.scattered(chain, center, axes, controls_before(placed) + uint(sizeof(effect_placement)) + first);
        } else {
            return Scatter_plain{};
        }
    }

    [[gnu::always_inline]] auto scatter(const uint first, const float2 center, const float2 scale) const {
        return scatter(first, center, metal::float2x2(float2(scale.x, 0.0F), float2(0.0F, scale.y)));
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

static inline auto lit_surface(const shading_color_encoding encoding, const float4 base, const float3 light) -> float4 { return lit(encoding, display_decoded(base, encoding), light); }

inline auto Site::shown(const Lit_layer drawn) const -> float4 {
    return lit(encoding, drawn.matter, drawn.light) + float4(attenuated(display_encoded(drawn.light, encoding), float3(1.0F - drawn.matter.a)), 0.0F);
}

static inline auto convert_display_encoding(const float4 color, const shading_color_encoding source, const shading_color_encoding destination) -> float4 {
    return source == destination ? color : display_encoded(display_decoded(color, source), destination);
}

// --- [SOFTENING]

template <typename Layer>
inline auto Layer_site<Layer>::soft(const float2 at, const metal::float2x2 spread) const -> float4 {
    struct Levels {
        graphics::imaging::Overlapping_levels levels;
        Texture_layer layer;
        Site site;

        auto top() const -> float { return levels.top(); }

        auto size(const uint level) const -> float2 { return levels.size(level); }

        auto texel_size(const uint level) const -> float2 { return levels.texel_size(level); }

        auto held(const uint level) const -> float2 { return levels.held(level); }

        auto operator()(const float2 place, const uint level) const -> float4 { return layer.held(levels.picture, with<&Site::pitch>(site, texel_size(level)), layer.canvas.xy + place, level); }
    };

    const auto gathered = [&]() __attribute__((always_inline)) { return graphics::imaging::gathered(clamped_linear(), at, spread, site.reads, site.draw()); };
    const auto softened = [&]() __attribute__((always_inline)) {
        if constexpr (metal::is_same_v<Layer, Texture_layer>) {
            const auto measured = [&] {
                const float4 color =
                    graphics::imaging::softened(Levels{{layer.levels, layer.canvas.zw}, layer, site}, at - layer.canvas.xy, graphics::imaging::spread_of(spread), site.reads, imaging_blur_edge_clamp);
                return float4(gamut_converted(color.rgb, site.encoding, {}), color.a);
            };
            return !metal::is_null_texture(layer.levels) && layer.levels.get_num_mip_levels() > 1U ? measured() : gathered();
        } else {
            return gathered();
        }
    };
    return metal::any(spread[0] != 0.0F) || metal::any(spread[1] != 0.0F) ? softened() : clamped_linear()(at);
}

// --- [MASKING]

template <typename T>
static inline auto stored(const Site, const metal::vec<T, 4> color) -> float4 {
    return float4(color);
}

static inline auto stored(const Site at, const Lit_layer drawn) -> float4 { return at.shown(drawn); }

template <typename Effect, typename... Given, typename = decltype(drawn(metal::declval<const thread Effect&>(), metal::declval<Given>()...))>
static constexpr auto draws(int) -> bool {
    return true;
}

template <typename Effect, typename...>
static constexpr auto draws(long) -> bool {
    return false;
}

template <typename Effect, typename At, typename Mask, typename Elements>
[[gnu::always_inline]] static inline auto altered(const thread Effect& effect, const At at, const Mask mask, const Elements elements, const bool keeps_reach) -> Altered {
    if constexpr (draws<Effect, At, Mask, Elements>(0)) {
        return {stored(at, drawn(effect, at, mask.kept(keeps_reach), elements)), keeps_reach ? mask.amount : 1.0F};
    } else if constexpr (draws<Effect, At, Elements>(0)) {
        return {stored(at, drawn(effect, at, elements)), mask.amount};
    } else if constexpr (draws<Effect, At, Mask>(0)) {
        return {stored(at, drawn(effect, at, mask.kept(keeps_reach))), keeps_reach ? mask.amount : 1.0F};
    } else {
        return {stored(at, drawn(effect, at)), mask.amount};
    }
}

template <typename At, typename Pictures>
[[gnu::always_inline]] static inline auto fields_at(const thread At& at, const thread Site& site, const thread effect_placement& placed, const Field_textures textures, const Pictures pictures) {
    const auto content = [&](const float2 place) __attribute__((always_inline)) { return unpremultiply(site.linear(at.clamped(place))); };
    return Effect_fields{site.bounds, site.pitch, placed.time, placed.shutter, textures, content, pictures};
}

template <typename Effect, bool Varied, typename At, typename Size, typename Pictures>
[[gnu::always_inline]] static inline auto applied(
    const At at, const device void* const record, const Size size, const thread effect_placement& placed, const device uchar* const chain, const Field_textures textures, const Pictures pictures)
    -> float4 {
    const Site site(at);
    const auto fields = fields_at(at, site, placed, textures, pictures);
    const auto share = [&](const float2 place) -> float {
        if constexpr (Varied) {
            return metal::saturate(fields.driven(chain, place, placed, field_reach_texel, controls_before(placed)).mix);
        } else {
            return metal::saturate(placed.mix);
        }
    };
    const auto laid = [&](const thread effect_placement& here, const thread Effect& effect) {
        const float amount = site.touches(site.position, float2(here.spread)) ? metal::saturate(here.mix) : 0.0F;
        const Effect_elements<Effect, Varied, decltype(fields)> elements{fields, chain, placed, effect};
        const shading_blend_settings blending = here.blending;
        const auto in_quad = [&]() {
            const Altered found = altered(effect, at, Effect_mask{amount, Varied && placed.masked != 0U, share}, elements, placed.keeps_reach != 0U);
            const auto dissolved = [&] { return float(dissolve_threshold(as_type<uint2>(int2(metal::floor(site.texel()))), 0U) < found.share); };
            const float shown = blending.mode == shading_blend_mode_dissolve ? dissolved() : found.share;
            const auto joined = [&] {
                const bool as_stored = blending.space == shading_blend_space_signal;
                const auto entered = [&](const float4 color) { return as_stored ? color : display_decoded(color, site.encoding); };
                const float4 backdrop = entered(site.color);
                const float4 source = entered(found.color);
                const float4 color = crossfaded(backdrop, float4(blended_emission(blending, backdrop, packed_layer(source)), source.a), shown);
                return as_stored ? color : display_encoded(color, site.encoding);
            };
            return amount <= 0.0F ? site.color : shown >= 1.0F && replaces(blending.mode) ? found.color : joined();
        };
        return metal::quad_any(amount > 0.0F) ? in_quad() : site.color;
    };
    const auto held = [&](const thread Effect& effect) -> float4 {
        if constexpr (Varied) {
            const auto driven = fields.driven(chain, site.position, Placed_effect<effect_placement, Effect>{placed, effect}, field_reach_texel, controls_before(placed));
            return laid(driven.placement, driven.effect);
        } else {
            return laid(placed, effect);
        }
    };
    return load_record<Effect>(record, size, [&] { return site.color; }, held);
}

// --- [PLACES]

MEANING("Bytes a record of this length holds behind its own") template <typename Effect>
static inline auto payload_length(const device void* const record, const uint size) -> uint {
    return metal::subsat(size, uint(step_after<Effect>(record) - static_cast<const device uchar*>(record)));
}

template <typename Layer>
[[gnu::always_inline]] static inline auto layered(const Site site, const Layer layer) -> Layer_site<Layer> {
    return {with<&Site::color>(site, layer.sample(site.position)), layer};
}

template <typename Effect, typename Layer>
[[gnu::always_inline]] static inline auto effect_site(const Layer_site<Layer> at) {
    if constexpr (draws<Effect, Site>(0) || draws<Effect, Site, Effect_mask<Layer>>(0) || draws<Effect, Site, Effect_mask<Layer>, Layer>(0)) {
        return at.site;
    } else {
        return at;
    }
}

MEANING("What a placement draws, or what stands in its place where its image or its fields lie past the bytes and the pictures bound") template <bool Varied,
    typename Size,
    typename Missing,
    typename Found>
[[gnu::always_inline]] static inline auto placed_within(const device void* const placement, const Size size, const uint images, const Missing& missing, const Found& found) {
    const Placed_rows rows(placement, uint(size));
    const auto checked = [&](const effect_placement placed) __attribute__((always_inline)) { return Varied == (placed.chain != 0U) && rows.fits(placed, images) ? found(placed, rows) : missing(); };
    return load_record<effect_placement>(placement, size, missing, checked);
}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

template <typename Effect, bool Varied>
[[kernel]] void effect_drawn(const metal::texture2d<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d<float> source [[texture(1)]],
    const metal::texture2d<float> levels [[texture(2)]],
    const device void* const placement [[buffer(0)]],
    const device void* const record [[buffer(1)]],
    const device half4* const colors [[buffer(2)]],
    const device Texture_picture* const images [[buffer(3)]],
    constant uint4& counts [[buffer(4)]]) {
    const uint2 pixel = grid_position();
    const uint2 extent = texture_extent(output);
    const auto original = [&](const float4 empty) { return metal::is_null_texture(source) ? empty : source.read(pixel); };
    const auto laid = [&](const effect_placement placed, const Placed_rows rows) __attribute__((always_inline)) {
        const float2 pitch(placed.texel);
        const float2 whole = float2(extent) * pitch;
        const float4 margin(placed.margin);
        const float4 bounds(float2(0.0F), whole - margin.xy - margin.zw);
        const auto picture = rows.pictures(images);
        const Site site{
            bounds,
            graphics::shading::sample_position(pixel) * pitch - margin.xy,
            pitch,
            placed.encoding,
            placed.image != 0U ? picture(placed.image - 1U) : Effect_picture{},
            original(float4(float3(placed.backing == effect_backing_white), float(placed.backing != effect_backing_clear))),
            colors,
            step_after<Effect>(record),
            placed.reads,
            counts.z,
            payload_length<Effect>(record, counts.y)
        };
        const Texture_layer layer{source, levels, float4(-margin.xy, whole), pitch, placed.across, placed.down};
        const auto at = effect_site<Effect>(Layer_site<Texture_layer>{site, layer});
        return applied<Effect, Varied>(at, record, counts.y, placed, rows.chain(placed.chain), Field_textures{images, bounds.zw}, picture);
    };
    output.write(placed_within<Varied>(placement, counts.x, counts.w, [&] { return original(float4(0.0F)); }, laid), pixel);
}

#define INSTANTIATE_EFFECT(record) \
    INSTANTIATE(#record, kernel, effect_drawn, record, false); \
    INSTANTIATE(#record "_varied", kernel, effect_drawn, record, true)

#endif
