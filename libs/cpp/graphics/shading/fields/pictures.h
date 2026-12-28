#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#include "placement.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "sample.h"
#include "site.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SLOTS]

typedef enum __attribute__((enum_extensibility(closed))) field_picture_content : uint16_t {
    field_picture_content_data MEANING("Numbers, taken as they are stored"),
    field_picture_content_color MEANING("Color, taken into linear Rec.709")
} field_picture_content;

typedef enum __attribute__((enum_extensibility(closed))) field_picture_form : uint16_t {
    field_picture_form_single,
    field_picture_form_layers MEANING("A texture array, with one picture in each layer")
} field_picture_form;

typedef struct SLOT(picture) field_picture_slot {
#ifdef __METAL_VERSION__
    uint64_t texture;
    uint64_t path;
#else
    void* _Nullable texture MEANING("Texture on the device of the caller, who keeps it alive");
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
    field_placement place SUBJECT(pattern);
    packed_float2 extent PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Width and height of the whole picture in the lengths of its basis, 0 for the whole of what it is laid on") SUBJECT(pattern);
    picture_fit fit MEANING("How a picture of another shape lies on the whole");
    metal_wrap_mode_code across MEANING("What lies past its left and right edges") SUBJECT(pattern);
    metal_wrap_mode_code down MEANING("What lies past its top and bottom edges") SUBJECT(pattern);
    field_sampling sampling SUBJECT(quality);
    packed_float2 texel MEANING("Column and row of a fixed texel, counted from 0");
    float layer PARAMETER(parameter_unit_one,
        0.0F,
        INFINITY,
        "Layer shown of a texture array, counted from 0 and taken down to a whole number. Following the identity of a piece from 0 to the count of layers, each piece shows a picture of its own")
        SUBJECT(variation);
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_picture;

// --- [VOLUMES]

typedef struct field_volume {
    field_picture_slot volume MEANING("Texture in three dimensions, as a solver writes it");
    field_placement place MEANING("First corner of its box, and how the box is turned") SUBJECT(pattern);
    packed_float3 extent PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Size of the box it covers") SUBJECT(pattern);
    metal_wrap_mode_code sides MEANING("What lies past the box along each axis")[3];
    parameter_unit unit MEANING("Unit of its lanes once scaled");
    float scale MEANING("The quantity in its unit for one stored");
    float offset MEANING("The quantity in its unit for a stored 0");
    uint32_t first PARAMETER(parameter_unit_one, 0, 3, "Lane its quantity starts at");
    uint32_t lanes PARAMETER(parameter_unit_one, 1, 4, "Lanes it takes. One lane answers in all four");
    uint32_t weight PARAMETER(
        parameter_unit_one, 0, 4, "Lane counted from 1 that the others were stored multiplied by, as color rides on smoke, 0 for none. The fourth lane then gives it, 0 where nothing is there");
    uint32_t staggered MEANING("1 where the first three lanes stand on the lower faces of a cell");
    float time PARAMETER(parameter_unit_second, -INFINITY, INFINITY, "Moment it belongs to");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(Field_site at, Read read) const -> Field_sample;
#endif
} field_volume;

static_assert(sizeof(field_picture_slot) == 24U && alignof(field_picture_slot) == 8U && __builtin_offsetof(field_picture_slot, form) == 18U && __builtin_offsetof(field_picture_slot, slot) == 20U);
static_assert(sizeof(field_picture) == 88U && alignof(field_picture) == 8U && __builtin_offsetof(field_picture, extent) == 52U && __builtin_offsetof(field_picture, layer) == 84U);
static_assert(sizeof(field_volume) == 112U && alignof(field_volume) == 8U && __builtin_offsetof(field_volume, extent) == 52U && __builtin_offsetof(field_volume, unit) == 76U);

#ifdef __METAL_VERSION__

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

struct Picture_weights {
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

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PICTURES]

template <typename Texture>
[[gnu::always_inline]] static inline auto picture_level(
    const Texture_level<Texture> seen, const float2 at, const metal::float2x2 steps, const field_sampling sampling, const metal_wrap_mode_code across, const metal_wrap_mode_code down)
    -> Field_sample {
    const float2 size = float2(texture_extent(seen));
    const Texture_slopes found = texture_slopes(seen, at * size, across, down, Picture_weights{sampling});
    const metal::float2x2 pixel(steps[0] * size, steps[1] * size);
    const metal::float2x2 bend(float2(found.curvature[0].x, found.curvature[1].x), float2(found.curvature[1].x, found.curvature[2].x));
    return with<&Field_sample::curvature>(Field_sample(found.value, found.slope * pixel), metal::transpose(pixel) * bend * pixel);
}

template <typename Texture>
[[gnu::always_inline]] static inline auto picture_hidden(
    const Texture texture, const uint level, const float2 at, const metal::float2x2 steps, const metal_wrap_mode_code across, const metal_wrap_mode_code down) -> float4 {
    constexpr uint finest = 4U;
    return fold(Steps<finest>(level), float4(0.0F), [&](const uint index, const float4 held) {
        const Texture_level finer{texture, level - index - 1U};
        const float2 size = float2(texture_extent(finer));
        const float quarter = 0.25F / float(1U << index);
        const auto tap = [&](const float2 side) { return texel(finer, int2(metal::floor((at + steps * (quarter * side)) * size)), across, down); };
        const float4 a = tap(float2(-1.0F, -1.0F));
        const float4 b = tap(float2(1.0F, -1.0F));
        const float4 c = tap(float2(-1.0F, 1.0F));
        const float4 d = tap(float2(1.0F, 1.0F));
        const float4 mean = 0.25F * (a + b + c + d);
        return held + metal::max(0.25F * (a * a + b * b + c * c + d * d) - mean * mean, 0.0F);
    });
}

template <typename Texture>
[[gnu::always_inline]] static inline auto picture_sample(
    const Texture texture, const float2 at, const metal::float2x2 steps, const field_sampling sampling, const metal_wrap_mode_code across, const metal_wrap_mode_code down) -> Field_sample {
    const float2 size = float2(texture_extent(texture));
    const float widest = footprint_axes(metal::float2x2(steps[0] * size, steps[1] * size)).x;
    const float level = sampling == field_sampling_nearest ? 0.0F : metal::min(metal::log2(metal::max(widest, 1.0F)), float(texture.get_num_mip_levels() - 1U));
    const uint lower = uint(level);
    const float share = level - float(lower);
    const auto seen_at = [&](const uint wanted) __attribute__((always_inline)) { return picture_level(Texture_level{texture, wanted}, at, steps, sampling, across, down); };
    const Field_sample fine = seen_at(lower);
    const auto between = [&] {
        const Field_sample coarse = seen_at(lower + 1U);
        const Field_sample mixed(metal::mix(fine.value, coarse.value, share), fine.slope * (1.0F - share) + coarse.slope * share);
        return with<&Field_sample::curvature>(mixed, fine.curvature * (1.0F - share) + coarse.curvature * share);
    };
    return beyond_slope(with<&Field_sample::variance>(share > 0.0F ? between() : fine, picture_hidden(texture, uint(metal::ceil(level)), at, steps, across, down)));
}

template <typename Read>
[[gnu::always_inline]] inline auto field_picture::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto source = read.picture(picture, layer);
    const float2 size = float2(texture_extent(source));
    const auto fixed = [&] {
        const int2 found = int2(float2(texel));
        return metal::all(found >= 0 && float2(found) < size) ? Field_sample(source.read(uint2(found))) : Field_sample();
    };
    const auto placed_there = [&] {
        const bool whole = metal::any(float2(extent) <= 0.0F);
        const Field_site within = place(read.placed(at, whole ? field_basis_frame : place.basis));
        const float2 stretch = whole ? fitted_scale(fit, read.extent(), size) : 1.0F / float2(extent);
        const float2 middle = whole ? 0.5F * (1.0F - stretch) : float2(0.0F);
        const float2 seen = within.point.xy * stretch + middle;
        const auto sampled = [&] { return picture_sample(source, seen, metal::float2x2(within.dx.xy * stretch, within.dy.xy * stretch), sampling, across, down); };
        return metal::all(size > 0.0F) && present(seen) ? sampled() : Field_sample();
    };
    return sampling == field_sampling_fixed ? fixed() : placed_there();
}

// --- [VOLUMES]

template <typename Volume>
[[gnu::always_inline]] static inline auto volume_level(const Volume volume, const uint level, const float3 at, const float3 middle, const metal::array<metal_wrap_mode_code, 3> sides)
    -> metal::float4x4 {
    const float3 size = metal::max(metal::floor(volume.extent() / float(1U << level)), 1.0F);
    const float3 grid = at * size - middle;
    const float3 base = metal::floor(grid);
    const float3 share = grid - base;
    const auto reached = [&](const uint axis) { return wrapped_index(sides[axis], int(base[axis]) + int2(0, 1), int(size[axis])); };
    const metal::array<int2, 3> cells{{reached(0U), reached(1U), reached(2U)}};
    return unrolled<0, 8>(metal::float4x4(0.0F), [&](const int corner, const metal::float4x4 held) __attribute__((always_inline)) {
        const int3 far(corner & 1, (corner >> 1) & 1, corner >> 2);
        const int3 cell(cells[0U][far.x], cells[1U][far.y], cells[2U][far.z]);
        const float3 weight = metal::select(1.0F - share, share, far == 1);
        const float3 side = size * metal::select(float3(-1.0F), float3(1.0F), far == 1);
        const float4 stored = metal::all(cell >= 0) ? volume.read(cell, level) : float4(0.0F);
        const float4 weights(side.x * weight.y * weight.z, weight.x * side.y * weight.z, weight.x * weight.y * side.z, weight.x * weight.y * weight.z);
        return held + metal::float4x4(stored * weights.x, stored * weights.y, stored * weights.z, stored * weights.w);
    });
}

template <typename Read>
[[gnu::always_inline]] inline auto field_volume::operator()(const Field_site at, const Read read) const -> Field_sample {
    const auto source = read.volume(volume.slot);
    const float3 size = source.extent();
    const float3 box(extent);
    const Field_site within = place(read.placed(at, place.basis));
    const metal::float2x3 steps(within.dx / box, within.dy / box);
    const auto sampled = [&] {
        const metal::array<metal_wrap_mode_code, 3> past{{sides[0], sides[1], sides[2]}};
        const float widest = metal::max(metal::length_squared(steps[0] * size), metal::length_squared(steps[1] * size));
        const uint level = uint(metal::clamp(0.5F * metal::log2(metal::max(widest, 1.0F)) + 0.5F, 0.0F, float(metal::max(source.levels(), 1U) - 1U)));
        const auto stood = [&](const float3 middle) __attribute__((always_inline)) { return volume_level(source, level, within.point / box, middle, past); };
        const auto faced = [&] {
            return unrolled<0, 3>(stood(float3(0.5F)), [&](const int axis, const metal::float4x4 held) __attribute__((always_inline)) {
                const auto found = stood(metal::select(float3(0.5F), float3(0.0F), int3(0, 1, 2) == axis));
                const bool4 own = int4(0, 1, 2, 3) == axis;
                return metal::float4x4(metal::select(held[0], found[0], own), metal::select(held[1], found[1], own), metal::select(held[2], found[2], own), metal::select(held[3], found[3], own));
            });
        };
        const auto stored = staggered != 0U ? faced() : stood(float3(0.5F));
        const uint bearer = metal::max(weight, 1U) - 1U;
        const float4 carried(stored[0][bearer], stored[1][bearer], stored[2][bearer], stored[3][bearer]);
        const float whole = weight != 0U ? carried.w : 1.0F;
        const float share = safe_div(1.0F, whole);
        const auto quantity = [&](const float4 held) {
            return lanes_of<4, float>([&](const int lane) { return lanes == 1U || lane < int(lanes) ? held[metal::min(first + (lanes == 1U ? 0U : uint(lane)), 3U)] : 0.0F; });
        };
        const float4 level_there = quantity(stored[3]) * share;
        const auto rise = [&](const int side) {
            const float leaning = weight != 0U ? metal::dot(carried.xyz, steps[side]) : 0.0F;
            const float4 along = scale * share * (quantity(stored[0] * steps[side].x + stored[1] * steps[side].y + stored[2] * steps[side].z) - level_there * leaning);
            return weight != 0U && lanes < 4U ? float4(along.xyz, leaning) : along;
        };
        const float4 found = scale * level_there + offset;
        return Field_sample(weight != 0U && lanes < 4U ? float4(found.xyz, whole) : found, metal::float2x4(rise(0), rise(1)));
    };
    return metal::all(size > 0.0F) && metal::all(box > 0.0F) ? sampled() : Field_sample();
}

#endif
