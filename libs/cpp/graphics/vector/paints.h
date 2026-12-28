#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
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
    vector_patch_side = 1U << 3U,
    vector_box_children = 1U << 3U,
    vector_box_levels = 6U,
    vector_boxes_a_point = 74U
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
    metal_table_texture image MEANING("gpuResourceID of a texture of premultiplied colors in the encoding of the drawing");
    metal_packed_float3x2 frame MEANING("From the space the shape names to the unit space of a gradient, the space of a mesh, or pixels of the image");
    packed_float4 tint MEANING("Straight color in the encoding of the drawing, multiplied into every other kind");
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
    packed_float4 color MEANING("Straight color in the encoding of the drawing");
    float position MEANING("Never below the stop before it. Equal positions make a hard edge");
} vector_stop;

typedef struct vector_ramp_stop {
    packed_float4 color MEANING("Premultiplied color in the space the ramp mixes in");
    packed_float4 before MEANING("Colors from the first stop to this one, summed over their positions");
    float position;
} vector_ramp_stop;

typedef struct vector_mesh_point {
    packed_float2 position MEANING(
        "Points follow each other along a row. Where patches overlap, the one nearer the last row shows, then the one nearer the end of its row. So does a patch over itself");
    packed_float2 leading MEANING("Control toward the point before it in the row");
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

static inline uint32_t vector_mesh_patches(const uint32_t count, const uint32_t columns) { return count > 0U && vector_mesh_drawable(count, columns) ? (columns - 1U) * (count / columns - 1U) : 0U; }

static inline uint32_t vector_mesh_boxes(const uint32_t patches, const uint32_t level) {
    const uint32_t across = 3U * level;
    return (patches * vector_patch_side * vector_patch_side + (1U << across) - 1U) >> across;
}

static inline uint32_t vector_ramp_continuations(const vector_paint paint) { return vector_paint_has_ramp(paint.kind) && paint.count > 0U ? (paint.count - 1U) / vector_ramp_window : 0U; }

#ifdef __METAL_VERSION__

struct Paint_blend {
    shading_color_encoding encoding;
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

// --- [MESHES]

struct Bicubic_patch {
    metal::array<float2, 16> points;

    static auto weights(const float3 at) -> float4 {
        const float3 left = 1.0F - at;
        return float4(
            left.x * left.y * left.z, at.x * left.y * left.z + left.x * at.y * left.z + left.x * left.y * at.z, at.x * at.y * left.z + at.x * left.y * at.z + left.x * at.y * at.z, at.x * at.y * at.z);
    }

    static auto slopes(const float t) -> float4 {
        const float s = 1.0F - t;
        return 3.0F * float4(-s * s, s * (s - 2.0F * t), t * (2.0F * s - t), t * t);
    }

    auto surface(const float4 across, const float4 down) const -> float2 {
        const auto row = [&](const uint first) { return points[first] * across.x + points[first + 1U] * across.y + points[first + 2U] * across.z + points[first + 3U] * across.w; };
        return row(0U) * down.x + row(4U) * down.y + row(8U) * down.z + row(12U) * down.w;
    }

    auto at(const float2 uv) const -> float2 { return surface(weights(float3(uv.x)), weights(float3(uv.y))); }

    auto box(const float2 low, const float2 high) const -> float4 {
        const auto blossomed = [](const float from, const float to, const uint step) { return weights(metal::select(float3(from), float3(to), uint3(2U, 1U, 0U) < step)); };
        return fold(Steps<16U>(), float4(float2(INFINITY), float2(-INFINITY)), [&](const uint index, const float4 held) {
            const float2 point = surface(blossomed(low.x, high.x, index % 4U), blossomed(low.y, high.y, index / 4U));
            return float4(metal::min(held.xy, point), metal::max(held.zw, point));
        });
    }

    auto approached(const float2 uv, const float2 target, const float2 low, const float2 high) const -> float2 {
        constexpr float damping = 0x1p-16F;
        const float4 across = weights(float3(uv.x));
        const float4 down = weights(float3(uv.y));
        const metal::float2x2 slope(surface(slopes(uv.x), down), surface(across, slopes(uv.y)));
        const float2 pull = (target - surface(across, down)) * slope;
        const float2 squares(metal::length_squared(slope[0]), metal::length_squared(slope[1]));
        const float2 stiffness = squares + damping * (squares.x + squares.y);
        const float shear = metal::dot(slope[0], slope[1]);
        const float2 free = uv + safe_div(stiffness.yx * pull - shear * pull.yx, float2(stiffness.x * stiffness.y - shear * shear));
        const float2 held = metal::clamp(free, low, high);
        const float2 slid = uv + safe_div(pull - shear * (held - uv).yx, stiffness);
        return metal::clamp(metal::select(free, slid, (held != free).yx), low, high);
    }
};

struct Pixel_span {
    float2 at;
    metal::float2x2 sides;

    template <typename Place>
    static auto around(const float2 pixel, const thread Place& place) -> Pixel_span {
        const float2 at = place(pixel);
        return {at, metal::float2x2(place(pixel + float2(1.0F, 0.0F)) - at, place(pixel + float2(0.0F, 1.0F)) - at)};
    }

    auto valid() const -> bool { return present(at) && present(sides[0]) && present(sides[1]) && metal::determinant(sides) != 0.0F; }

    auto reach() const -> float2 { return metal::abs(sides[0]) + metal::abs(sides[1]); }

    auto pixels(const float2 way) const -> float { return metal::length(float2(wedge(way, sides[1]), wedge(sides[0], way))) / metal::abs(metal::determinant(sides)); }
};

struct Patch_place {
    uint patch;
    float2 uv;
    float2 gap MEANING("From the pixel to the nearest place of the cell");
};

struct Patch_boxes {
    const device packed_float4* boxes;
    metal::array<uint, vector_box_levels + 1U> starts;
    uint patches;
    uint root;

    static auto over(const device packed_float4* const boxes, const uint patches) -> Patch_boxes {
        Patch_boxes held{boxes, {}, patches, 1U};
        fold(Steps<vector_box_levels + 1U>(), 0U, [&](const uint level, const uint first) {
            const uint count = vector_mesh_boxes(patches, level);
            held.starts[level] = first;
            held.root += uint(level > 0U && count > 1U);
            return first + count;
        });
        return held;
    }

    template <typename State, typename Met, typename Visit, typename Going>
    [[gnu::always_inline]] auto walked(const State start, const Met met, const Visit visit, const Going going) const -> State {
        constexpr uint children = vector_box_children;

        struct Cursor {
            ulong waiting;
            uint level;
            uint node;
            State state;
        };

        const auto opened = [&](const uint level, const uint node, const State state) {
            const uint below = level - 1U;
            const uint first = children * node;
            const uint mask = fold(Steps<children>(vector_mesh_boxes(patches, below) - first), 0U, [&](const uint child, const uint held) {
                return held | (uint(met(float4(boxes[starts[below] + first + child]), state)) << child);
            });
            return ulong(mask) << (children * below);
        };
        const auto stepped = [&](const uint, const Cursor cursor) {
            const uint below = cursor.level - 1U;
            const uint waiting = uint(cursor.waiting >> (children * below)) & ((1U << children) - 1U);
            const auto taken = [&] {
                const uint child = 31U - metal::clz(waiting);
                const uint node = children * cursor.node + child;
                const ulong left = cursor.waiting & ~(ulong(1U) << (children * below + child));
                const auto visited = [&] { return Cursor{left, cursor.level, cursor.node, visit(node, cursor.state)}; };
                const auto entered = [&] { return Cursor{left | opened(below, node, cursor.state), below, node, cursor.state}; };
                return below == 0U ? visited() : entered();
            };
            return waiting != 0U ? taken() : Cursor{cursor.waiting, cursor.level + 1U, cursor.node / children, cursor.state};
        };
        return fold(Steps<4U * vector_patch_limit * vector_patch_side * vector_patch_side>(), Cursor{opened(root, 0U, start), root, 0U, start}, stepped, [&](const Cursor cursor) {
            return cursor.waiting != 0U && going(cursor.state);
        }).state;
    }
};

struct Gradient_mesh {
    const device vector_mesh_point* points;
    uint columns;
    uint patches;
    float smoothness;

    auto patch(const uint index) const -> Bicubic_patch {
        const uint first = index / (columns - 1U) * columns + index % (columns - 1U);
        const auto point = [&](const uint corner) -> const device vector_mesh_point& { return points[first + (corner / 2U) * columns + corner % 2U]; };
        const metal::array<float2, 4> corners{{float2(point(0U).position), float2(point(1U).position), float2(point(2U).position), float2(point(3U).position)}};
        const metal::array<float2, 4> across{{float2(point(0U).trailing), float2(point(1U).leading), float2(point(2U).trailing), float2(point(3U).leading)}};
        const metal::array<float2, 4> down{{float2(point(0U).bottom), float2(point(1U).bottom), float2(point(2U).top), float2(point(3U).top)}};
        const auto inner = [&](const uint corner) {
            const uint beside = corner ^ 1U;
            const uint below = corner ^ 2U;
            const uint opposite = corner ^ 3U;
            return (6.0F * (across[corner] + down[corner]) + 3.0F * (across[below] + down[beside]) - 4.0F * corners[corner] - 2.0F * (corners[beside] + corners[below]) - corners[opposite]) / 9.0F;
        };
        return {{{corners[0], across[0], across[1], corners[1], down[0], inner(0U), inner(1U), down[1], down[2], inner(2U), inner(3U), down[3], corners[2], across[2], across[3], corners[3]}}};
    }

    auto nearest(const uint cell, const thread Pixel_span& pixel) const -> Patch_place {
        constexpr uint side = vector_patch_side;
        constexpr float close = 0x1p-8F;
        constexpr float later = 0.625F;
        const uint index = cell / (side * side);
        const Bicubic_patch held = patch(index);
        const float2 low = float2(cell % side, cell / side % side) / float(side);
        const float2 high = low + 1.0F / float(side);

        struct Descent {
            float2 uv;
            float2 gap;
            float step;
        };

        const Descent found = fold(
            Steps<12U>(),
            Descent{metal::mix(low, high, later), held.at(metal::mix(low, high, later)) - pixel.at, 1.0F},
            [&](const uint, const Descent before) {
                const float2 uv = metal::mix(before.uv, held.approached(before.uv, pixel.at, low, high), before.step);
                const float2 gap = held.at(uv) - pixel.at;
                const bool moved = metal::any(metal::abs(uv - before.uv) > 0x1p-14F);
                return metal::length_squared(gap) < metal::length_squared(before.gap) ? Descent{uv, gap, float(moved)} : Descent{before.uv, before.gap, moved ? 0.5F * before.step : 0.0F};
            },
            [&](const Descent before) { return before.step > 0x1p-4F && pixel.pixels(before.gap) > close; });
        return {index, found.uv, found.gap};
    }

    auto color(const Patch_place place) const -> float4 {
        const auto weights = [&](const float t) {
            const float4 cubic = 0.5F * float4(((2.0F - t) * t - 1.0F) * t, (3.0F * t - 5.0F) * t * t + 2.0F, ((4.0F - 3.0F * t) * t + 1.0F) * t, (t - 1.0F) * t * t);
            return metal::mix(float4(0.0F, 1.0F - t, t, 0.0F), cubic, smoothness);
        };
        const uint2 last(columns - 1U, patches / (columns - 1U));
        const uint2 cell(place.patch % last.x, place.patch / last.x);
        const float4 across = weights(place.uv.x);
        const float4 down = weights(place.uv.y);
        return fold(Steps<16U>(), float4(0.0F), [&](const uint index, const float4 sum) {
            const uint2 tap(index % 4U, index / 4U);
            const float weight = across[tap.x] * down[tap.y];
            const uint2 at = metal::min(metal::subsat(cell + tap, uint2(1U)), last);
            return weight != 0.0F ? sum + weight * float4(points[at.y * columns + at.x].color) : sum;
        });
    }
};

// --- [COORDINATES]

struct Paint_coordinates {
    metal::float3x3 scene;
    metal::float3x2 frame;

    auto operator()(const float2 pixel) const -> float2 {
        const float3 scaled = scene * float3(pixel, 1.0F);
        return frame * float3(scaled.xy / scaled.z, 1.0F);
    }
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

[[gnu::noinline]] static inline auto mesh_color(const thread Gradient_mesh& mesh, const device packed_float4* const boxes, const bool extended, const thread Pixel_span& pixel) -> float4 {
    constexpr float close = 0x1p-7F;
    const Patch_boxes tree = Patch_boxes::over(boxes, mesh.patches);

    struct Seen {
        Patch_place edge;
        float share;
        Patch_place under;
        bool filled;
    };

    struct Nearest {
        Patch_place place;
        float squared;
    };

    const auto drawn = [&] {
        const float2 reach = pixel.reach();
        const Seen seen = tree.walked(
            Seen{{}, 0.0F, {}, false},
            [&](const float4 box, const Seen) { return metal::all(box.xy <= pixel.at + reach && box.zw >= pixel.at - reach); },
            [&](const uint cell, const Seen held) {
                const Patch_place place = mesh.nearest(cell, pixel);
                const float away = pixel.pixels(place.gap);
                const float share = 1.0F - away;
                return away <= close ? Seen{held.edge, held.share, place, true} : share > held.share ? Seen{place, share, held.under, false} : held;
            },
            [](const Seen held) { return !held.filled; });
        const auto beyond = [&] {
            const Nearest found = tree.walked(
                Nearest{{}, INFINITY},
                [&](const float4 box, const Nearest held) { return metal::length_squared(metal::max(metal::max(box.xy - pixel.at, pixel.at - box.zw), 0.0F)) < held.squared; },
                [&](const uint cell, const Nearest held) {
                    const Patch_place place = mesh.nearest(cell, pixel);
                    const float squared = metal::length_squared(place.gap);
                    return squared < held.squared ? Nearest{place, squared} : held;
                },
                [](const Nearest) { return true; });
            return mesh.color(found.place);
        };
        const float4 under = seen.filled ? mesh.color(seen.under) : extended ? beyond() : float4(0.0F);
        return seen.share > 0.0F ? metal::mix(under, mesh.color(seen.edge), seen.share) : under;
    };
    return mesh.patches > 0U && pixel.valid() ? drawn() : float4(0.0F);
}

// --- [IMAGES]

template <typename Place>
[[gnu::noinline]] static inline auto image_color(const thread vector_paint& paint, const float2 pixel, const thread Place& place) -> float4 {
    const float2 at = place(pixel);
    const metal::float2x2 steps(place(pixel + float2(1.0F, 0.0F)) - at, place(pixel + float2(0.0F, 1.0F)) - at);
    return anisotropic(paint.image, at, steps, paint.across, paint.down);
}

// --- [PAINTS]

static inline auto paint_color(const device vector_paint& description,
    const device vector_ramp_stop* const stops,
    const device vector_mesh_point* const points,
    const device packed_float4* const boxes,
    const shading_color_encoding encoding,
    const float dither,
    const float2 pixel,
    const uint2 page,
    const metal::float3x3 scene) -> float4 {
    const vector_paint paint = description;
    const float4 tint = premultiply(float4(paint.tint));
    const Paint_coordinates place{scene, transform(paint.frame)};
    const Paint_blend blend{encoding, paint.interpolation};
    const auto graded = [&](const float4 mixed) {
        const float4 color = blend.left(mixed) * tint;
        const auto dithered = [&] {
            const float2 draws = sample_sequence(page, 0U, 0U)(0U).square;
            return float4(metal::clamp(color.rgb + (dither * (draws.x + draws.y - 1.0F) * color.a), metal::min(color.rgb, 0.0F), metal::max(color.rgb, color.a)), color.a);
        };
        return dither > 0.0F ? dithered() : color;
    };
    const auto meshed = [&] {
        const Gradient_mesh mesh{points + paint.first, paint.columns, vector_mesh_patches(paint.count, paint.columns), paint.smoothness};
        return mesh_color(mesh, boxes + size_t(vector_boxes_a_point) * paint.first, paint.across != metal_wrap_mode_code_black, Pixel_span::around(pixel, place));
    };
    switch (paint.kind) {
    case vector_paint_kind_solid:
        return tint;
    case vector_paint_kind_image:
        return image_color(paint, pixel, place) * tint;
    case vector_paint_kind_mesh:
        return graded(meshed());
    case vector_paint_kind_linear:
    case vector_paint_kind_radial:
    case vector_paint_kind_conic:
        return graded(gradient_color(blend, paint, stops, pixel, place));
    }
}

#endif
