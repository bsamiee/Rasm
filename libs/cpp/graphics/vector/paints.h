#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/perceptual.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
    vector_ramp_window = 1U << 12U,
    vector_patch_limit = 1U << 12U,
    vector_mesh_point_limit = 2U * (vector_patch_limit + 1U),
    vector_hull_children = 1U << 4U,
    vector_hull_block = vector_hull_children * vector_hull_children,
    vector_hulls_a_point = 2U
};

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) vector_paint_kind : uint16_t {
    vector_paint_kind_solid,
    vector_paint_kind_linear,
    vector_paint_kind_radial,
    vector_paint_kind_conic,
    vector_paint_kind_mesh,
    vector_paint_kind_image
} vector_paint_kind;

typedef enum __attribute__((enum_extensibility(closed))) vector_interpolation : uint16_t { vector_interpolation_oklab, vector_interpolation_oklch, vector_interpolation_encoded } vector_interpolation;

typedef struct vector_paint {
    metal_table_texture image MEANING("Premultiplied colors in the encoding of the view");
    metal_packed_float3x2 frame MEANING("Scene to the unit space of a gradient, the space of a mesh, or pixels of the image");
    packed_float4 tint MEANING("Straight color in the encoding of the view, multiplied into every other kind");
    packed_float2 focus MEANING("Center of the circle at position 0. The circle at position 1 is the unit circle");
    float focus_radius PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the circle at position 0");
    float sweep PARAMETER(parameter_unit_one, 0x1p-20F, 1.0F, "Share of a turn a conic gradient takes from position 0 to 1");
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Mesh colors linear between points at 0, with continuous slopes at 1");
    uint32_t first MEANING("First stop or mesh point");
    uint32_t count MEANING("Stops or points of at most vector_patch_limit mesh patches. Without any the paint is clear");
    uint32_t columns MEANING("Mesh points in each row");
    metal_wrap_mode_code across MEANING("Beyond positions 0 and 1, a mesh, or the sides of an image");
    metal_wrap_mode_code down MEANING("Beyond the top and bottom of an image");
    vector_paint_kind kind;
    vector_interpolation interpolation MEANING("Space colors mix in. Meshes have no single hue path and mix oklch as oklab");
    uint32_t source MEANING("First stop or mesh point in the original palette before assigning distinct ranges to mixed colors");
} vector_paint;

typedef struct vector_stop {
    packed_float4 color MEANING("Straight color in the encoding of the view");
    float position MEANING("Never below the stop before it. Equal positions make a hard edge");
} vector_stop;

typedef struct vector_ramp_stop {
    packed_float4 color MEANING("Premultiplied color in the space the ramp mixes in");
    packed_float4 before MEANING("Colors from the first stop to this one, summed over their positions");
    float position;
} vector_ramp_stop;

typedef struct vector_mesh_point {
    packed_float2 position;
    packed_float2 leading;
    packed_float2 top;
    packed_float2 trailing;
    packed_float2 bottom;
    packed_float4 color;
} vector_mesh_point;

static_assert(sizeof(vector_paint) == 96U && alignof(vector_paint) == 8U);
static_assert(__builtin_offsetof(vector_paint, tint) == 32U && __builtin_offsetof(vector_paint, focus) == 48U && __builtin_offsetof(vector_paint, first) == 68U);
static_assert(__builtin_offsetof(vector_paint, across) == 80U && __builtin_offsetof(vector_paint, kind) == 88U);
static_assert(sizeof(vector_stop) == 20U && alignof(vector_stop) == 4U);
static_assert(sizeof(vector_ramp_stop) == 36U && alignof(vector_ramp_stop) == 4U);
static_assert(sizeof(vector_mesh_point) == 56U && alignof(vector_mesh_point) == 4U);

static inline bool vector_paint_has_ramp(const vector_paint_kind kind) { return kind == vector_paint_kind_linear || kind == vector_paint_kind_radial || kind == vector_paint_kind_conic; }

static inline bool vector_mesh_drawable(const uint32_t count, const uint32_t columns) {
    return count == 0U || (count <= vector_mesh_point_limit && columns > 1U && columns <= count / 2U && count % columns == 0U && (columns - 1U) * (count / columns - 1U) <= vector_patch_limit);
}

static inline uint32_t vector_ramp_continuations(const vector_paint paint) { return vector_paint_has_ramp(paint.kind) && paint.count > 0U ? (paint.count - 1U) / vector_ramp_window : 0U; }

static inline uint32_t vector_mesh_rounds(const uint32_t count, const uint32_t columns) {
    const uint32_t patches = count > 0U && vector_mesh_drawable(count, columns) ? (columns - 1U) * (count / columns - 1U) : 0U;
    return patches > vector_hull_children ? 1U + (patches - 1U) / vector_hull_block : 0U;
}

#ifdef __METAL_VERSION__

struct Paint_blend {
    metal_display_encoding encoding;
    vector_interpolation interpolation;

    auto perceptual() const -> bool { return interpolation != vector_interpolation_encoded; }

    auto entered(const float4 straight) const -> float4 { return premultiply(perceptual() ? float4(rgb_to_oklab(display_decoded(straight.rgb, encoding)), straight.a) : straight); }

    [[gnu::noinline]] auto average(const float4 from, const float4 to, const float2 range) const -> float4 {
        constexpr float achromatic = 0x1p-16F;
        const float middle = 0.5F * (range.x + range.y);
        const auto turned = [&] {
            const float4 first = unpremultiply(from);
            const float4 last = unpremultiply(to);
            const float2 chroma(metal::length(first.yz), metal::length(last.yz));
            const bool2 hued = chroma > achromatic * float2(first.x, last.x);
            const float2 start = hued.x ? first.yz / chroma.x : hued.y ? last.yz / chroma.y : float2(1.0F, 0.0F);
            const float2 end = hued.y ? last.yz / chroma.y : start;
            const float sweep = metal::precise::atan2(wedge(start, end), metal::dot(start, end));
            const float half_span = 0.5F * (range.y - range.x);
            const float angle = sweep * half_span;
            const float2 mixed = metal::mix(float2(first.x, chroma.x) * from.a, float2(last.x, chroma.y) * to.a, middle);
            const float sine = metal::sin(angle);
            const float sinc = metal::abs(angle) > 0.01F ? sine / angle : 1.0F - angle * angle / 6.0F;
            const float slope = metal::abs(angle) > 0.01F ? (sine - angle * metal::cos(angle)) / (angle * angle) : angle / 3.0F;
            const float2 hue = rotation(middle * sweep) * start;
            const float chord = half_span * (chroma.y * to.a - chroma.x * from.a);
            return float4(mixed.x, mixed.y * sinc * hue + chord * slope * float2(-hue.y, hue.x), metal::mix(from.a, to.a, middle));
        };
        return interpolation == vector_interpolation_oklch ? turned() : metal::mix(from, to, middle);
    }

    auto left(const float4 mixed) const -> float4 {
        const float4 held = mixed.a > 0.0F ? mixed / metal::max(mixed.a, 1.0F) : float4(0.0F);
        return perceptual() ? premultiply(float4(display_encoded(oklab_to_rgb(unpremultiply(held).rgb), encoding), held.a)) : held;
    }
};

struct Bicubic_patch {
    metal::array<float2, 16> points;

    static auto weights(const float t) -> float4 {
        const float s = 1.0F - t;
        return float4(s * s * s, 3.0F * s * s * t, 3.0F * s * t * t, t * t * t);
    }

    static auto slopes(const float t) -> float4 {
        const float s = 1.0F - t;
        return 3.0F * float4(-s * s, s * (s - 2.0F * t), t * (2.0F * s - t), t * t);
    }

    auto surface(const float4 across, const float4 down) const -> float2 {
        const auto row = [&](const uint first) { return points[first] * across.x + points[first + 1U] * across.y + points[first + 2U] * across.z + points[first + 3U] * across.w; };
        return row(0U) * down.x + row(4U) * down.y + row(8U) * down.z + row(12U) * down.w;
    }

    auto at(const float2 uv) const -> float2 { return surface(weights(uv.x), weights(uv.y)); }

    auto hull() const -> float4 {
        return fold(Steps<16U>(), float4(float2(INFINITY), float2(-INFINITY)), [&](const uint index, const float4 box) {
            return float4(metal::min(box.xy, points[index]), metal::max(box.zw, points[index]));
        });
    }

    auto approached(const float2 uv, const float2 target) const -> float2 {
        constexpr float damping = 0x1p-16F;
        const float4 across = weights(uv.x);
        const float4 down = weights(uv.y);
        const metal::float2x2 slope(surface(slopes(uv.x), down), surface(across, slopes(uv.y)));
        const float2 gap = target - surface(across, down);
        const float2 pull = gap * slope;
        const float2 squares(metal::length_squared(slope[0]), metal::length_squared(slope[1]));
        const float2 stiffness = squares + damping * (squares.x + squares.y);
        const float shear = metal::dot(slope[0], slope[1]);
        const float2 free = uv + safe_div(stiffness.yx * pull - shear * pull.yx, float2(stiffness.x * stiffness.y - shear * shear));
        const float2 held = metal::saturate(free);
        const float2 slid = uv + safe_div(pull - shear * (held - uv).yx, stiffness);
        return metal::saturate(metal::select(free, slid, (held != free).yx));
    }
};

struct Hull_levels {
    uint3 counts;
    uint3 starts;

    static auto of(const uint patches) -> Hull_levels {
        constexpr uint children = vector_hull_children;
        const uint rows = (patches + children - 1U) / children;
        const uint blocks = (rows + children - 1U) / children;
        return {uint3(patches, rows, blocks), uint3(0U, patches, patches + rows)};
    }
};

struct Paint_coordinates {
    metal::float3x3 scene;
    metal::float3x2 frame;

    auto operator()(const float2 pixel) const -> float2 {
        const float3 scaled = scene * float3(pixel, 1.0F);
        return frame * float3(scaled.xy / scaled.z, 1.0F);
    }
};

struct Patch_hit {
    float2 uv;
    uint2 cell;
    float squared;
};

struct Image_level {
    metal_table_texture image;
    uint level;

    auto get_width() const -> uint { return image.get_width(level); }

    auto get_height() const -> uint { return image.get_height(level); }

    auto read(const uint2 at) const -> float4 { return image.read(at, level); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RAMPS]

[[gnu::noinline]] static inline auto ramp_mean(const Paint_blend blend, const thread vector_paint& paint, const device vector_ramp_stop* const stops, const float2 range) -> float4 {
    const uint count = paint.count;
    const float span = range.y - range.x;
    const auto position = [&](const uint index) { return stops[paint.first + index].position; };
    const auto color = [&](const uint index) { return float4(stops[paint.first + index].color); };
    const auto outside = [&](const uint index) { return count == 0U || paint.across == metal_wrap_mode_code_black ? float4(0.0F) : color(index); };
    const uint lowest = partition_point(0U, count, [&](const uint index) { return position(index) <= range.x; });
    const uint highest = partition_point(lowest, count, [&](const uint index) { return position(index) < range.y; });
    const auto part = [&](const uint piece) {
        const float start = piece == 0U ? -INFINITY : position(piece - 1U);
        const float end = piece == count ? INFINITY : position(piece);
        const float2 held = metal::clamp(range, start, end);
        const float share = span > 0.0F ? (held.y - held.x) / span : 1.0F;
        const auto mixed = [&] { return blend.average(color(piece - 1U), color(piece), metal::saturate((held - start) / (end - start))); };
        return share > 0.0F ? share * (piece == 0U ? outside(0U) : piece == count ? outside(piece - 1U) : mixed()) : float4(0.0F);
    };
    const float4 first = part(lowest);
    const auto spread = [&] { return first + (float4(stops[paint.first + highest - 1U].before) - float4(stops[paint.first + lowest].before)) / span + part(highest); };
    return lowest == highest ? first : spread();
}

template <typename Piece>
[[gnu::noinline]] static inline auto cycled(const float2 range, const float period, const thread Piece& piece) -> float4 {
    const float span = range.y - range.x;
    const float2 turns = period > 0.0F ? metal::floor(range / period) : float2(0.0F);
    const float2 phase = period > 0.0F ? metal::clamp(metal::fma(-turns, float2(period), range), 0.0F, period) : range;
    const bool split = turns.x < turns.y && span > 0.0F;
    const float2 ends(period - phase.x, phase.y);
    const float whole = metal::max(span - ends.x - ends.y, 0.0F);
    const auto weighted = [&](const uint index, const float4 sum) {
        const float2 part = !split ? phase : float2(index == 0U ? phase.x : 0.0F, index == 1U ? phase.y : period);
        const float weight = !split ? 1.0F : index == 0U ? ends.x : index == 1U ? ends.y : whole;
        return weight > 0.0F ? sum + weight * piece(part) : sum;
    };
    return fold(Steps<3U>(split ? 3U : 1U), float4(0.0F), weighted) / (split ? span : 1.0F);
}

static inline auto ramp_average(const Paint_blend blend, const thread vector_paint& paint, const device vector_ramp_stop* const stops, const float2 range, const float seam) -> float4 {
    const bool mirror = paint.across == metal_wrap_mode_code_mirror;
    const float period = wrap_period(paint.across, 1.0F);
    return cycled(range, seam, [&](const float2 part) {
        return cycled(part, period, [&](const float2 held) {
            const bool reflected = mirror && held.y > 1.0F;
            const bool split = reflected && held.x < 1.0F;
            const auto weighted = [&](const uint side, const float4 sum) {
                const float2 interval = reflected && (!split || side != 0U) ? 2.0F - held.yx : held;
                const float2 portion = split ? float2(interval.x, 1.0F) : interval;
                const float weight = !split ? 1.0F : side == 0U ? 1.0F - held.x : held.y - 1.0F;
                return sum + weight * ramp_mean(blend, paint, stops, portion);
            };
            return fold(Steps<2U>(split ? 2U : 1U), float4(0.0F), weighted) / (split ? held.y - held.x : 1.0F);
        });
    });
}

static inline auto radial_position(const float2 point, const float2 focus, const float focus_radius) -> float {
#pragma METAL fp math_mode(safe)
    constexpr float rounding = 8.0F * FLT_EPSILON;
    const float2 offset = point - focus;
    const float growth = 1.0F - focus_radius;
    const float2 squares(metal::length_squared(focus), growth * growth);
    const float square = metal::abs(squares.x - squares.y) > rounding * (squares.x + squares.y) ? squares.x - squares.y : 0.0F;
    const float half_linear = metal::dot(offset, focus) - focus_radius * growth;
    const float constant_term = metal::length_squared(offset) - focus_radius * focus_radius;
    const float discriminant = determinant(float2(half_linear, square), float2(constant_term, half_linear));
    const float2 roots = quadratic_roots({square, half_linear, constant_term}, discriminant);
    const float2 kept = metal::select(float2(-INFINITY), roots, metal::isfinite(roots) && focus_radius + roots * growth >= 0.0F);
    return present(metal::max(kept.x, kept.y), discriminant >= 0.0F && metal::any(kept > -INFINITY));
}

static inline auto gradient_position(const vector_paint paint, const float2 point) -> float {
    const auto conic = [&] { return metal::fract(metal::precise::atan2(point.y, point.x) / math_tau) / paint.sweep; };
    switch (paint.kind) {
    case vector_paint_kind_radial:
        return radial_position(point, float2(paint.focus), paint.focus_radius);
    case vector_paint_kind_conic:
        return conic();
    case vector_paint_kind_solid:
    case vector_paint_kind_linear:
    case vector_paint_kind_mesh:
    case vector_paint_kind_image:
        return point.x;
    }
}

template <typename Place>
[[gnu::noinline]] static inline auto gradient_color(
    const Paint_blend blend, const thread vector_paint& paint, const device vector_ramp_stop* const stops, const float2 pixel, const thread Place& place) -> float4 {
    const float seam = paint.kind == vector_paint_kind_conic ? 1.0F / paint.sweep : 0.0F;
    const float at = gradient_position(paint, place(pixel));
    const float2 change = float2(gradient_position(paint, place(pixel + float2(1.0F, 0.0F))), gradient_position(paint, place(pixel + float2(0.0F, 1.0F)))) - at;
    const float2 slope = metal::abs(seam > 0.0F ? change - seam * metal::round(change / seam) : change);
    const float reach = present(slope) ? 0.5F * (slope.x + slope.y) : 0.0F;
    return present(at) ? ramp_average(blend, paint, stops, at + float2(-reach, reach), seam) : float4(0.0F);
}

// --- [MESHES]

static inline auto mesh_patches(const vector_paint paint) -> uint2 { return metal::subsat(uint2(paint.columns, paint.count / metal::max(paint.columns, 1U)), uint2(1U)); }

static inline auto mesh_patch(const vector_paint paint, const vector_mesh_point* const points, const uint2 cell) -> Bicubic_patch {
    const auto point = [&](const uint column, const uint row) -> const vector_mesh_point& { return points[paint.first + (cell.y + row) * paint.columns + cell.x + column]; };
    const auto position = [&](const uint column, const uint row) { return float2(point(column, row).position); };
    const metal::array<float2, 4> corners{{position(0U, 0U), position(1U, 0U), position(0U, 1U), position(1U, 1U)}};
    const metal::array<float2, 4> across{{float2(point(0U, 0U).trailing), float2(point(1U, 0U).leading), float2(point(0U, 1U).trailing), float2(point(1U, 1U).leading)}};
    const metal::array<float2, 4> down{{float2(point(0U, 0U).bottom), float2(point(1U, 0U).bottom), float2(point(0U, 1U).top), float2(point(1U, 1U).top)}};
    const auto inner = [&](const uint corner) {
        const uint beside = corner ^ 1U;
        const uint below = corner ^ 2U;
        const uint opposite = corner ^ 3U;
        return (6.0F * (across[corner] + down[corner]) + 3.0F * (across[below] + down[beside]) - 4.0F * corners[corner] - 2.0F * (corners[beside] + corners[below]) - corners[opposite]) / 9.0F;
    };
    return {{{corners[0], across[0], across[1], corners[1], down[0], inner(0U), inner(1U), down[1], down[2], inner(2U), inner(3U), down[3], corners[2], across[2], across[3], corners[3]}}};
}

[[gnu::noinline]] static inline auto patch_hit(const thread Bicubic_patch& patch, const uint2 cell, const float2 target, const float closeness) -> Patch_hit {
    constexpr uint sides = 4U;
    const auto tried = [&](const float2 uv) { return Patch_hit{uv, cell, metal::length_squared(target - patch.at(uv))}; };
    const Patch_hit nearest = fold(Steps<(sides + 1U) * (sides + 1U)>(), Patch_hit{float2(0.0F), cell, INFINITY}, [&](const uint index, const Patch_hit held) {
        const Patch_hit seed = tried(float2(index % (sides + 1U), index / (sides + 1U)) / float(sides));
        return seed.squared < held.squared ? seed : held;
    });

    struct Descent {
        Patch_hit hit;
        bool gained;
    };

    return fold(
        Steps<7U>(),
        Descent{nearest, true},
        [&](const uint, const Descent held) {
            const Patch_hit next = tried(patch.approached(held.hit.uv, target));
            const bool gained = next.squared < held.hit.squared;
            return Descent{gained ? next : held.hit, gained};
        },
        [&](const Descent held) { return held.gained && held.hit.squared > closeness; })
        .hit;
}

template <uint Rows>
[[gnu::noinline]] static inline auto mesh_color(const thread vector_paint& paint,
    const vector_mesh_point* const points,
    const packed_float4* const hulls,
    const float2 pixel,
    const thread Paint_coordinates& place,
    const uint round = 0U,
    const float4 previous = float4(0.0F, 0.0F, 0.0F, INFINITY)) -> float4 {
    const float2 target = place(pixel);
    const float reach = metal::max(metal::length_squared(place(pixel + float2(1.0F, 0.0F)) - target), metal::length_squared(place(pixel + float2(0.0F, 1.0F)) - target));
    const float closeness = 0x1p-14F * reach;
    const uint2 patches = mesh_patches(paint);
    const Hull_levels levels = Hull_levels::of(metal::min(patches.x * patches.y, uint(vector_patch_limit)));

    const uint columns = metal::max(patches.x, 1U);
    const auto cell = [&](const uint index) { return uint2(index % columns, index / columns); };
    const auto nearer = [&](const uint level, const uint node, const Patch_hit hit) {
        const float4 hull(hulls[size_t(vector_hulls_a_point) * paint.first + levels.starts[level] + node]);
        return metal::length_squared(metal::max(metal::max(hull.xy - target, target - hull.zw), 0.0F)) < hit.squared;
    };
    const auto searching = [&](const Patch_hit hit) { return hit.squared > closeness; };
    const uint block = metal::subsat(levels.counts.z, round + 1U);
    const uint rows = metal::min(levels.counts.y - block * vector_hull_children, uint(vector_hull_children));
    const auto searched = [&](const uint at, const Patch_hit best) {
        const uint row = block * vector_hull_children + rows - at - 1U;
        const uint cells = metal::min(levels.counts.x - row * vector_hull_children, uint(vector_hull_children));
        const auto reached = [&](const uint index, const Patch_hit held) {
            const uint patch = row * vector_hull_children + cells - index - 1U;
            const auto solved = [&] {
                const uint2 position = cell(patch);
                const Patch_hit next = patch_hit(mesh_patch(paint, points, position), position, target, closeness);
                return next.squared < held.squared ? next : held;
            };
            return nearer(0U, patch, held) ? solved() : held;
        };
        return nearer(1U, row, best) ? fold(Steps<vector_hull_children>(cells), best, reached, searching) : best;
    };
    const Patch_hit start{previous.xy, cell(uint(previous.z)), previous.w};
    const bool visible = rows > 0U && searching(start) && nearer(2U, block, start);
    const Patch_hit hit = fold(Steps<Rows>(visible ? rows : 0U), start, searched, searching);
    const auto weights = [&](const float t) {
        const float4 cubic = 0.5F * float4(((2.0F - t) * t - 1.0F) * t, (3.0F * t - 5.0F) * t * t + 2.0F, ((4.0F - 3.0F * t) * t + 1.0F) * t, (t - 1.0F) * t * t);
        return metal::mix(float4(0.0F, 1.0F - t, t, 0.0F), cubic, paint.smoothness);
    };
    const float4 across = weights(hit.uv.x);
    const float4 down = weights(hit.uv.y);
    const auto mixed = [&] {
        return fold(Steps<16U>(), float4(0.0F), [&](const uint index, const float4 sum) {
            const uint2 tap(index % 4U, index / 4U);
            const float weight = across[tap.x] * down[tap.y];
            const uint2 at = metal::min(metal::subsat(hit.cell + tap, uint2(1U)), patches);
            return weight != 0.0F ? sum + weight * float4(points[paint.first + at.y * paint.columns + at.x].color) : sum;
        });
    };
    const float covered = paint.across == metal_wrap_mode_code_black && hit.squared > closeness ? metal::saturate(1.0F - metal::sqrt(hit.squared / reach)) : 1.0F;
    return block > 0U ? float4(hit.uv, float(hit.cell.y * columns + hit.cell.x), hit.squared) : levels.counts.x > 0U && covered > 0.0F ? covered * mixed() : float4(0.0F);
}

// --- [IMAGES]

template <typename Place>
[[gnu::noinline]] static inline auto image_color(const thread vector_paint& paint, const float2 pixel, const thread Place& place) -> float4 {
    constexpr uint most_taps = 8U;
    constexpr float rounding = 1.0F - 8.0F * FLT_EPSILON;
    const float2 at = place(pixel);
    const float2 along = place(pixel + float2(1.0F, 0.0F)) - at;
    const float2 down = place(pixel + float2(0.0F, 1.0F)) - at;
    const float2 spans(metal::length(along), metal::length(down));
    const float scale_of_footprint = metal::max(spans.x, spans.y);
    const float2 across = safe_div(along, float2(scale_of_footprint));
    const float2 vertical = safe_div(down, float2(scale_of_footprint));
    const float2 squared(metal::length_squared(across), metal::length_squared(vertical));
    const float2 eigenvalues = 0.5F * float2(squared.x + squared.y, metal::length(float2(squared.x - squared.y, 2.0F * metal::dot(across, vertical))));
    const float major = metal::sqrt(eigenvalues.x + eigenvalues.y);
    const float minor = safe_div(metal::abs(wedge(across, vertical)), major);
    const float finest = scale_of_footprint * metal::max(minor, major / float(most_taps));
    const Image_level image{paint.image, uint(metal::clamp(metal::log2(finest), 0.0F, float(paint.image.get_num_mip_levels() - 1U)))};
    const float2 scale = float2(texture_extent(image)) / float2(texture_extent(paint.image));
    const uint2 taps = uint2(metal::clamp(metal::ceil(metal::ldexp(spans, -int2(int(image.level))) * rounding), 1.0F, float(most_taps)));
    return fold(Steps<most_taps * most_taps>(taps.x * taps.y), float4(0.0F), [&](const uint index, const float4 sum) {
        const float2 offset = (float2(index % taps.x, index / taps.x) + 0.5F) / float2(taps) - 0.5F;
        return sum + bilinear(image, (at + offset.x * along + offset.y * down) * scale, paint.across, paint.down);
    }) / float(taps.x * taps.y);
}

// --- [PAINTS]

static inline auto layer_value(const device uint* const words) -> float4 { return as_type<float4>(uint4(words[0], words[1], words[2], words[3])); }

static inline auto write_layer(device uint* const words, const float4 value) -> void {
    const uint4 bits = as_type<uint4>(value);
    words[0] = bits.x;
    words[1] = bits.y;
    words[2] = bits.z;
    words[3] = bits.w;
}

template <bool Meshes>
static inline auto paint_color(const device vector_paint& description,
    const device vector_ramp_stop* const stops,
    const vector_mesh_point* const points,
    const packed_float4* const hulls,
    const metal_display_encoding encoding,
    const float dither,
    const float2 pixel,
    const thread metal::float3x3& scene,
    const device uint* const cached) -> float4 {
    const vector_paint paint = description;
    const float4 tint = premultiply(float4(paint.tint));
    const Paint_coordinates place{scene, transform(paint.frame)};
    const Paint_blend blend{encoding, paint.interpolation};
    const auto graded = [&](const float4 mixed) {
        const float4 color = blend.left(mixed) * tint;
        const auto dithered = [&] {
            const float2 draws = sample_sequence(uint2(pixel), 0U, 0U)(0U).square;
            return float4(metal::clamp(color.rgb + (dither * (draws.x + draws.y - 1.0F) * color.a), metal::min(color.rgb, 0.0F), metal::max(color.rgb, color.a)), color.a);
        };
        return dither > 0.0F ? dithered() : color;
    };
    const auto meshed = [&] {
        if constexpr (Meshes) {
            return mesh_color<1U>(paint, points, hulls, pixel, place);
        } else {
            return float4(0.0F);
        }
    };
    switch (paint.kind) {
    case vector_paint_kind_solid:
        return tint;
    case vector_paint_kind_image:
        return image_color(paint, pixel, place) * tint;
    case vector_paint_kind_mesh:
    case vector_paint_kind_linear:
    case vector_paint_kind_radial:
    case vector_paint_kind_conic:
        return graded(paint.kind == vector_paint_kind_mesh ? (cached != nullptr ? layer_value(cached) : meshed()) : gradient_color(blend, paint, stops, pixel, place));
    }
}

#endif
