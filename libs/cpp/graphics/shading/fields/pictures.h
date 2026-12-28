#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "field.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SLOTS]

typedef enum __attribute__((enum_extensibility(closed))) field_picture_content : uint16_t {
    field_picture_content_data MEANING("Numbers, taken as they are stored"),
    field_picture_content_color MEANING("Color, taken into linear Rec.709")
} field_picture_content;

typedef enum __attribute__((enum_extensibility(closed))) field_picture_form : uint16_t {
    field_picture_form_single,
    field_picture_form_layers MEANING("A texture array, with one picture in each layer"),
    field_picture_form_volume MEANING("A texture in three dimensions, as a solver writes it")
} field_picture_form;

typedef struct SLOT(picture) field_picture_slot {
#ifdef __METAL_VERSION__
    uint64_t texture;
    uint64_t path;
#else
    void* _Nullable texture MEANING("Texture on the device of the caller, who keeps it alive. Where its mip levels end before the width of a pixel, up to 16 places over the pixel are averaged");
    const char* _Nullable path MEANING("Path a design names the picture by");
#endif
    field_picture_content content;
    field_picture_form form;
    uint32_t slot MEANING("Number the lowering gives it, counted from 1, 0 for the picture under an effect");
} field_picture_slot;

// --- [PICTURES]

typedef enum __attribute__((enum_extensibility(closed))) field_sampling : uint32_t {
    field_sampling_smooth MEANING("Curve over four texels each way whose slope runs on, for relief and masks"),
    field_sampling_linear,
    field_sampling_nearest MEANING("The texel a point lies in, for pieces, regions and other numbers that never mix"),
    field_sampling_fixed MEANING("One texel for every point, as a table of measured values gives")
} field_sampling;

typedef struct field_picture {
    field_picture_slot picture;
    field_placement place MEANING("Where its first corner lies, and how it is turned") SUBJECT(pattern);
    packed_float3 extent PARAMETER(
        parameter_unit_drawing, 0.0F, INFINITY, "Width and height of the whole picture in the lengths of its basis, and the depth of a volume. 0 lays a picture over the whole of what it is laid on")
        LANES("width", "height", "depth") SUBJECT(pattern) PER_PIECE;
    shading_texture_wrap sides MEANING("What lies past its edges along each axis") SUBJECT(pattern)[3];
    shading_picture_fit fit MEANING("How a picture of another shape lies on the whole");
    field_sampling sampling SUBJECT(quality);
    packed_float2 texel PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Column and row of a fixed texel, counted from 0");
    float layer PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Layer shown of a texture array, counted from 0 and taken down to a whole number. Following the identity of a piece from 0 to the count of layers, each piece shows a picture of its own")
        SUBJECT(variation);
    parameter_unit unit MEANING("Unit of its lanes once scaled");
    float scale PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The quantity in its unit for one stored. With an offset of 0 too, 0 takes the numbers as they are stored");
    float offset PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "The quantity in its unit for a stored 0");
    uint32_t first PARAMETER(parameter_unit_one, 0, 3, "Lane its quantity starts at");
    uint32_t lanes PARAMETER(parameter_unit_one, 0, 4, "Lanes it takes, 0 for all. One lane answers in all four");
    uint32_t weight PARAMETER(
        parameter_unit_one, 0, 4, "Lane counted from 1 that the others were stored multiplied by, as color rides on smoke, 0 for none. The fourth lane then gives it, 0 where nothing is there");
    uint32_t staggered MEANING("1 where the first three lanes of a volume stand on the lower faces of a cell");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it belongs to");
#ifdef __METAL_VERSION__
    auto gain() const -> float { return scale == 0.0F && offset == 0.0F ? 1.0F : scale; }

    auto quantity(Field_sample stored) const -> Field_sample;
    template <typename Read>
    auto laid(Field_site at, Read read, float2 size) const -> struct Picture_place;
    template <typename Host>
    auto level(Field_site at, Host host) const -> float4;
    template <typename Read>
    auto flat(Field_site at, Read read) const -> Field_sample;
    template <typename Read>
    auto deep(Field_site at, Read read) const -> Field_sample;
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_picture;

static_assert(sizeof(field_picture_slot) == 24U && alignof(field_picture_slot) == 8U && __builtin_offsetof(field_picture_slot, form) == 18U && __builtin_offsetof(field_picture_slot, slot) == 20U);
static_assert(sizeof(field_picture) == 128U && alignof(field_picture) == 8U && __builtin_offsetof(field_picture, extent) == 52U && __builtin_offsetof(field_picture, unit) == 96U);

#ifdef __METAL_VERSION__

struct Picture_place {
    float2 at MEANING("Share of its width and height");
    metal::float2x2 steps;
};

struct Picture_mean {
    Field_sample sample;
    float4 square = 0.0F;

    auto joined(const Field_sample own, const float weight) const -> Picture_mean {
        const Field_sample sum(sample.value + weight * own.value, sample.slope + own.slope * weight);
        return {with<&Field_sample::curvature>(sum, sample.curvature + own.curvature * weight), square + weight * own.value * own.value};
    }

    auto variance() const -> float4 { return metal::max(square - sample.value * sample.value, 0.0F); }
};

struct Picture_spread {
    static constexpr constant uint most = 4U;

    metal::float2x2 steps MEANING("Way across a pixel less what a texel spans itself");
    uint2 count;

    static auto over(const metal::float2x2 steps, const float2 size, const bool wide) -> Picture_spread {
        const float2 squared(metal::length_squared(steps[0] * size), metal::length_squared(steps[1] * size));
        const float2 kept = metal::sqrt(1.0F - 1.0F / metal::max(squared, 1.0F));
        const float2 texels = metal::clamp(metal::ceil(metal::sqrt(squared) - 0x1p-6F), 1.0F, float(most));
        return wide ? Picture_spread{metal::float2x2(steps[0] * kept.x, steps[1] * kept.y), uint2(texels)} : Picture_spread{metal::float2x2(0.0F), uint2(1U)};
    }

    auto places() const -> Steps<most * most> { return Steps<most * most>(count.x * count.y); }

    auto operator[](const uint index) const -> float2 { return steps * ((float2(uint2(index % count.x, index / count.x)) + 0.5F) / float2(count) - 0.5F); }
};

struct Texture_picture {
    metal::texture2d<float> texture;

    auto get_width(const uint level = 0U) const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_height(level); }

    auto get_num_mip_levels() const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_num_mip_levels(); }

    auto read(const uint2 at, const uint level = 0U) const -> float4 { return texture.read(at, level); }
};

struct Texture_layers {
    metal::texture2d_array<float> texture;

    auto count() const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_array_size(); }

    auto get_width(const uint level = 0U) const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_height(level); }

    auto get_num_mip_levels() const -> uint { return metal::is_null_texture(texture) ? 0U : texture.get_num_mip_levels(); }
};

template <typename Single>
struct Bound_picture {
    Single single;
    Texture_layers layers;
    uint layer;
    bool layered;

    auto get_width(const uint level = 0U) const -> uint { return layered ? layers.get_width(level) : single.get_width(level); }

    auto get_height(const uint level = 0U) const -> uint { return layered ? layers.get_height(level) : single.get_height(level); }

    auto get_num_mip_levels() const -> uint { return layered ? layers.get_num_mip_levels() : single.get_num_mip_levels(); }

    auto read(const uint2 at, const uint level = 0U) const -> float4 { return layered ? layers.texture.read(at, layer, level) : single.read(at, level); }
};

struct Texture_volume {
    metal::texture3d<float> texture;

    auto extent() const -> float3 { return metal::is_null_texture(texture) ? float3(0.0F) : float3(texture.get_width(), texture.get_height(), texture.get_depth()); }

    auto levels() const -> uint { return texture.get_num_mip_levels(); }

    auto read(const int3 at, const uint level) const -> float4 { return texture.read(uint3(at), level); }
};

template <typename Texture>
struct Filtered_picture {
    Texture texture;
    field_sampling sampling;
    metal::array<shading_texture_wrap, 2> sides MEANING("What lies past its edges across and down");

    MEANING("Mean of the picture over a pixel, laid by shares of its width and height, with its slope and what the pixel hides") [[gnu::always_inline]] auto operator()(
        const float2 at, const metal::float2x2 steps) const -> Field_sample {
        const float2 size = float2(texture_extent(texture));
        const float widest = footprint_axes(metal::float2x2(steps[0] * size, steps[1] * size)).x;
        const float wanted = sampling == field_sampling_nearest ? 0.0F : metal::log2(metal::max(widest, 1.0F));
        const float level = metal::min(wanted, float(texture.get_num_mip_levels() - 1U));
        const uint lower = uint(level);
        const float share = level - float(lower);
        const Texture_level<Texture> nearer{texture, lower};
        const Picture_spread spread = Picture_spread::over(steps, float2(texture_extent(nearer)), wanted > level);
        const auto places = spread.places();
        const float weight = 1.0F / float(places.count);
        const Picture_mean mean =
            fold(places, Picture_mean{}, [&](const uint index, const Picture_mean held) __attribute__((always_inline)) { return held.joined(level_seen(nearer, at + spread[index], steps), weight); });
        const Field_sample fine = mean.sample;
        const auto between = [&] {
            const Field_sample coarse = level_seen(Texture_level<Texture>{texture, lower + 1U}, at, steps);
            const Field_sample mixed(metal::mix(fine.value, coarse.value, share), fine.slope * (1.0F - share) + coarse.slope * share);
            return with<&Field_sample::curvature>(mixed, fine.curvature * (1.0F - share) + coarse.curvature * share);
        };
        return beyond_slope(with<&Field_sample::variance>(share > 0.0F ? between() : fine, hidden(uint(metal::ceil(level)), at, steps) + mean.variance()));
    }

private:
    struct Weights {
        field_sampling sampling;

        auto operator()(const float share) const -> metal::float3x4 {
            switch (sampling) {
            case field_sampling_smooth:
                return Cubic_bspline{}(share);
            case field_sampling_linear:
                return metal::float3x4(float4(0.0F, 1.0F - share, share, 0.0F), float4(0.0F, -1.0F, 1.0F, 0.0F), float4(0.0F));
            case field_sampling_nearest:
            case field_sampling_fixed:
                return metal::float3x4(float4(0.0F, float(share < 0.5F), float(share >= 0.5F), 0.0F), float4(0.0F), float4(0.0F));
            }
        }
    };

    [[gnu::always_inline]] auto level_seen(const Texture_level<Texture> seen, const float2 at, const metal::float2x2 steps) const -> Field_sample {
        const float2 size = float2(texture_extent(seen));
        const Texture_slopes found = texture_slopes(seen, at * size, sides[0], sides[1], Weights{sampling});
        const metal::float2x2 pixel(steps[0] * size, steps[1] * size);
        const metal::float2x2 bend(float2(found.curvature[0].x, found.curvature[1].x), float2(found.curvature[1].x, found.curvature[2].x));
        return with<&Field_sample::curvature>(Field_sample(found.value, found.slope * pixel), metal::transpose(pixel) * bend * pixel);
    }

    [[gnu::always_inline]] auto hidden(const uint level, const float2 at, const metal::float2x2 steps) const -> float4 {
        constexpr uint finest = 4U;
        return fold(Steps<finest>(level), float4(0.0F), [&](const uint index, const float4 held) {
            const Texture_level<Texture> finer{texture, level - index - 1U};
            const float2 size = float2(texture_extent(finer));
            const float quarter = 0.25F / float(1U << index);
            const auto tap = [&](const float2 side) { return texel(finer, int2(metal::floor((at + steps * (quarter * side)) * size)), sides[0], sides[1]); };
            const float4 a = tap(float2(-1.0F, -1.0F));
            const float4 b = tap(float2(1.0F, -1.0F));
            const float4 c = tap(float2(-1.0F, 1.0F));
            const float4 d = tap(float2(1.0F, 1.0F));
            const float4 mean = 0.25F * (a + b + c + d);
            return held + metal::max(0.25F * (a * a + b * b + c * c + d * d) - mean * mean, 0.0F);
        });
    }
};

template <typename Texture>
Filtered_picture(Texture, field_sampling, metal::array<shading_texture_wrap, 2>) -> Filtered_picture<Texture>;

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto field_picture::quantity(const Field_sample stored) const -> Field_sample {
    const uint count = lanes != 0U ? lanes : 4U;
    const bool carried = weight != 0U;
    const bool shown = carried && count < 4U;
    const uint bearer = metal::max(weight, 1U) - 1U;
    const float share = carried ? safe_div(1.0F, stored.value[bearer]) : 1.0F;
    const float whole = share * gain();
    const auto taken = [&](const float4 held) {
        return lanes_of<4, float>([&](const int lane) { return count == 1U || lane < int(count) ? held[metal::min(first + (count == 1U ? 0U : uint(lane)), 3U)] : 0.0F; });
    };
    const float4 level = taken(stored.value);
    const auto rise = [&](const int side) {
        const float leaning = carried ? stored.slope[side][bearer] : 0.0F;
        const float4 along = whole * (taken(stored.slope[side]) - share * leaning * level);
        return shown ? float4(along.xyz, leaning) : along;
    };
    const float4 found = whole * level + offset;
    const Field_sample answered(shown ? float4(found.xyz, stored.value[bearer]) : found, metal::float2x4(rise(0), rise(1)), whole * whole * taken(stored.variance));
    return with<&Field_sample::curvature>(answered, stored.curvature * (first == 0U && !carried ? whole : 0.0F));
}

template <typename Read>
[[gnu::always_inline]] inline auto field_picture::laid(const Field_site at, const Read read, const float2 size) const -> Picture_place {
    const float2 stated = float3(extent).xy;
    const bool whole = metal::any(stated <= 0.0F);
    const Field_site within = place(read.placed(at, whole ? field_basis_frame : place.basis));
    const float2 stretch = whole ? float2(shading_picture_fitted_scale(fit, packed_float2(read.extent()), packed_float2(size))) : 1.0F / stated;
    const float2 middle = whole ? 0.5F * (1.0F - stretch) : float2(0.0F);
    return {within.point.xy * stretch + middle, metal::float2x2(within.dx.xy * stretch, within.dy.xy * stretch)};
}

template <typename Host>
[[gnu::always_inline]] inline auto field_picture::level(const Field_site at, const Host host) const -> float4 {
    const auto source = host.picture(picture.slot);
    const float2 size = float2(texture_extent(source));
    const Picture_place seen = laid(at, host, size);
    const auto read = [&] {
        const float widest = footprint_axes(metal::float2x2(seen.steps[0] * size, seen.steps[1] * size)).x;
        const uint wanted = uint(metal::log2(metal::max(widest, 1.0F)) + 0.5F);
        const Texture_level nearest{source, metal::min(wanted, source.get_num_mip_levels() - 1U)};
        const float2 whole = float2(texture_extent(nearest));
        const Picture_spread spread = Picture_spread::over(seen.steps, whole, wanted > nearest.level);
        const auto places = spread.places();
        return fold(places, float4(0.0F), [&](const uint index, const float4 held) { return held + bilinear(nearest, (seen.at + spread[index]) * whole, sides[0], sides[1]); }) / float(places.count);
    };
    return quantity(Field_sample(metal::all(size > 0.0F) && present(seen.at) ? read() : float4(0.0F))).value;
}

template <typename Read>
[[gnu::always_inline]] inline auto field_picture::flat(const Field_site at, const Read read) const -> Field_sample {
    const auto source = read.picture(picture, layer);
    const float2 size = float2(texture_extent(source));
    const auto fixed = [&] {
        const int2 found = int2(float2(texel));
        return metal::all(found >= 0 && float2(found) < size) ? Field_sample(source.read(uint2(found))) : Field_sample();
    };
    const auto sampled = [&] {
        const Picture_place seen = laid(at, read, size);
        const auto shown = [&] { return Filtered_picture{source, sampling, {{sides[0], sides[1]}}}(seen.at, seen.steps); };
        return metal::all(size > 0.0F) && present(seen.at) ? shown() : Field_sample();
    };
    return sampling == field_sampling_fixed ? fixed() : sampled();
}

template <typename Read>
[[gnu::always_inline]] inline auto field_picture::deep(const Field_site at, const Read read) const -> Field_sample {
    const auto source = read.volume(picture.slot);
    const float3 size = source.extent();
    const float3 box(extent);
    const Field_site within = place(read.placed(at, place.basis));
    const metal::float2x3 steps(within.dx / box, within.dy / box);
    const auto sampled = [&] {
        const metal::array<shading_texture_wrap, 3> past{{sides[0], sides[1], sides[2]}};
        const float widest = metal::max(metal::length_squared(steps[0] * size), metal::length_squared(steps[1] * size));
        const uint level = uint(metal::clamp(0.5F * metal::log2(metal::max(widest, 1.0F)) + 0.5F, 0.0F, float(metal::max(source.levels(), 1U) - 1U)));
        const auto stood = [&](const float3 middle) __attribute__((always_inline)) {
            const float3 dimensions = metal::max(metal::floor(size / float(1U << level)), 1.0F);
            const float3 grid = within.point / box * dimensions - middle;
            const float3 base = metal::floor(grid);
            const float3 share = grid - base;
            const auto reached = [&](const uint axis) { return wrapped_index(past[axis], int(base[axis]) + int2(0, 1), int(dimensions[axis])); };
            const metal::array<int2, 3> cells{{reached(0U), reached(1U), reached(2U)}};
            return unrolled<0, 8>(metal::float4x4(0.0F), [&](const int corner, const metal::float4x4 held) __attribute__((always_inline)) {
                const int3 far(corner & 1, (corner >> 1) & 1, corner >> 2);
                const int3 cell(cells[0U][far.x], cells[1U][far.y], cells[2U][far.z]);
                const float3 blend = metal::select(1.0F - share, share, far == 1);
                const float3 side = dimensions * metal::select(float3(-1.0F), float3(1.0F), far == 1);
                const float4 stored = metal::all(cell >= 0) ? source.read(cell, level) : float4(0.0F);
                const float4 weights(side.x * blend.y * blend.z, blend.x * side.y * blend.z, blend.x * blend.y * side.z, blend.x * blend.y * blend.z);
                return held + metal::float4x4(stored * weights.x, stored * weights.y, stored * weights.z, stored * weights.w);
            });
        };
        const auto faced = [&] {
            return unrolled<0, 3>(stood(float3(0.5F)), [&](const int axis, const metal::float4x4 held) __attribute__((always_inline)) {
                const auto found = stood(metal::select(float3(0.5F), float3(0.0F), int3(0, 1, 2) == axis));
                const bool4 own = int4(0, 1, 2, 3) == axis;
                return metal::float4x4(metal::select(held[0], found[0], own), metal::select(held[1], found[1], own), metal::select(held[2], found[2], own), metal::select(held[3], found[3], own));
            });
        };
        const auto stored = staggered != 0U ? faced() : stood(float3(0.5F));
        const auto along = [&](const float3 step) { return stored[0] * step.x + stored[1] * step.y + stored[2] * step.z; };
        return Field_sample(stored[3], metal::float2x4(along(steps[0]), along(steps[1])));
    };
    return metal::all(size > 0.0F) && metal::all(box > 0.0F) ? sampled() : Field_sample();
}

template <typename Read>
[[gnu::always_inline]] inline auto field_picture::operator()(const Field_site at, const Read read) const -> Field_sample {
    return quantity(picture.form == field_picture_form_volume ? deep(at, read) : flat(at, read));
}

#endif
