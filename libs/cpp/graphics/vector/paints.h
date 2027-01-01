#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#else
#include <stddef.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t {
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
    vector_paint_kind_freeform,
    vector_paint_kind_image
} vector_paint_kind;

typedef struct vector_paint {
    shading_texture_table image MEANING("gpuResourceID of a texture of premultiplied colors in the encoding of the drawing");
    packed_float3x2 frame MEANING("From the space the shape names to the unit space of a gradient, the space of a mesh, or pixels of the image");
    packed_float4 tint MEANING("Straight color in the encoding of the drawing, multiplied into every other kind");
    packed_float2 focal_point MEANING("Center of the circle at position 0. The circle at position 1 is the unit circle");
    float focal_radius PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Radius of the circle at position 0");
    float sweep PARAMETER(parameter_unit_one, 0x1p-20F, 1.0F, "Share of a turn a conic gradient takes from position 0 to 1");
    float smoothness PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Colors run straight from one stop or mesh point to the next at 0, and through them at 1, without a crease but where a midpoint is moved");
    uint32_t first MEANING("First stop, mesh point or color site");
    uint32_t count MEANING("Stops, freeform sites or points of at most vector_patch_limit mesh patches. Without any the paint is clear");
    shading_texture_wrap across MEANING("Beyond positions 0 and 1, a mesh, or the sides of an image");
    shading_texture_wrap down MEANING("Beyond the top and bottom of an image");
    shading_color_mixing mixing MEANING("Space colors mix in, whatever the page stores. Meshes, freeform gradients and smooth ramps have no single hue path and mix oklch as oklab");
    uint32_t source MEANING("First stop, mesh point or color site in the original palette before assigning distinct ranges to mixed colors");
    vector_paint_kind kind;
    uint16_t columns MEANING("Mesh points in each row");
} vector_paint;

typedef struct vector_stop {
    packed_float4 color MEANING("Straight color in the encoding of the drawing");
    float position MEANING("Never below the stop before it. Equal positions make a hard edge");
    float midpoint PARAMETER(parameter_unit_one, 0.0F, 0.99F, "Share of the way to the next stop at which both colors meet half and half. 0 for the middle") USUAL(0.13F, 0.87F);
} vector_stop;

typedef struct vector_ramp_stop {
    packed_float4 color MEANING("Premultiplied color in the space the ramp mixes in");
    packed_float4 before MEANING("Colors from the first stop to this one, summed over their positions");
    packed_float4 slope MEANING("Change of that color with position by which a smooth ramp runs through the stop");
    float position;
    float power MEANING("Power of the share of the way to the next stop, which puts its midpoint in place. 1 for the middle");
} vector_ramp_stop;

typedef struct vector_color_site {
    packed_float2 start;
    packed_float2 end MEANING("Equal to start for a point");
    packed_float4 color MEANING("Straight color at the start, in the encoding of the drawing");
    packed_float4 end_color MEANING("Straight color at the end of a line, ignored for a point");
    float spread MEANING("Relative weight over distance, distributed uniformly along a line. Zero leaves the site out");
} vector_color_site;

typedef struct vector_mesh_point {
    packed_float2 position
        MEANING("Points follow each other along a row. Where patches overlap, the one nearer the last row shows, then the one nearer the end of its row. So does a patch over itself");
    packed_float2 leading MEANING("Control toward the point before it in the row");
    packed_float2 top;
    packed_float2 trailing;
    packed_float2 bottom;
    packed_float4 color;
} vector_mesh_point;

static_assert(sizeof(vector_paint) == 96U && alignof(vector_paint) == 8U);
static_assert(__builtin_offsetof(vector_paint, tint) == 32U && __builtin_offsetof(vector_paint, focal_point) == 48U && __builtin_offsetof(vector_paint, first) == 68U);
static_assert(__builtin_offsetof(vector_paint, across) == 76U && __builtin_offsetof(vector_paint, kind) == 92U);
static_assert(sizeof(vector_stop) == 24U && alignof(vector_stop) == 4U);
static_assert(sizeof(vector_ramp_stop) == 56U && alignof(vector_ramp_stop) == 4U);
static_assert(sizeof(vector_color_site) == 52U && alignof(vector_color_site) == 4U);
static_assert(sizeof(vector_mesh_point) == 56U && alignof(vector_mesh_point) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline bool vector_mesh_drawable(const uint32_t count, const uint32_t columns) {
    return count == 0U || (count <= vector_mesh_point_limit && columns > 1U && columns <= count / 2U && count % columns == 0U && (columns - 1U) * (count / columns - 1U) <= vector_patch_limit);
}

static inline uint32_t vector_mesh_patches(const uint32_t count, const uint32_t columns) { return count > 0U && vector_mesh_drawable(count, columns) ? (columns - 1U) * (count / columns - 1U) : 0U; }

static inline uint32_t vector_mesh_boxes(const uint32_t patches, const uint32_t level) {
    const uint32_t across = 3U * level;
    return (patches * vector_patch_side * vector_patch_side + (1U << across) - 1U) >> across;
}

static inline bool vector_mixing_perceived(const shading_color_mixing mixing) { return mixing == shading_color_mixing_oklab || mixing == shading_color_mixing_oklch; }

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

MEANING("Rows Paint_ramp reads, for a host that draws them without the passes of a drawing. They hold what vector_ramps writes for the same stops, one row for each")
[[gnu::nothrow]] void vector_ramp_write(const vector_stop* COUNTED_BY(count) stops __attribute__((noescape)),
    size_t count,
    shading_color_encoding encoding,
    shading_color_mixing mixing,
    float smoothness,
    vector_ramp_stop* COUNTED_BY(count) ramp __attribute__((noescape)));

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Paint_blend {
    shading_color_encoding encoding;
    shading_color_mixing mixing;

    auto entered(const float4 straight) const -> float4 {
        const bool perceived = vector_mixing_perceived(mixing);
        const bool stored = encoding.transfer == (mixing == shading_color_mixing_linear ? shading_color_transfer_linear : shading_color_transfer_srgb);
        const auto converted = [&] { return perceived ? rgb_to_oklab(display_decoded(straight.rgb, encoding)) : mixing_entered(transfer_decoded(straight.rgb, encoding), mixing); };
        return premultiply(float4(!perceived && stored ? straight.rgb : converted(), straight.a));
    }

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
        return mixing == shading_color_mixing_oklch ? turned() : metal::mix(from, to, middle);
    }

    auto left(const float4 mixed) const -> float4 {
        const float4 held = mixed.a > 0.0F ? mixed / metal::max(mixed.a, 1.0F) : float4(0.0F);
        const bool perceived = vector_mixing_perceived(mixing);
        const bool stored = encoding.transfer == (mixing == shading_color_mixing_linear ? shading_color_transfer_linear : shading_color_transfer_srgb);
        const auto converted = [&] {
            const float3 color = unpremultiply(held).rgb;
            return premultiply(float4(perceived ? display_encoded(oklab_to_rgb(color), encoding) : transfer_encoded(mixing_left(color, mixing), encoding), held.a));
        };
        return !perceived && stored ? held : converted();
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
    struct Place {
        uint patch;
        float2 uv;
        float2 gap MEANING("From the pixel to the nearest place of the cell");
    };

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

    [[gnu::noinline]] MEANING("Color of the topmost patch in a pixel. Extended, what no patch covers takes the color of the nearest") auto color(
        const device packed_float4* const boxes, const bool extended, const thread Pixel_span& pixel) const -> float4 {
        constexpr float close = 0x1p-7F;

        struct Seen {
            Place edge;
            float share;
            Place under;
            bool filled;
        };

        struct Nearest {
            Place place;
            float squared;
        };

        const Patch_boxes tree = Patch_boxes::over(boxes, patches);
        const auto drawn = [&] {
            const float2 reach = pixel.reach();
            const Seen seen = tree.walked(
                Seen{{}, 0.0F, {}, false},
                [&](const float4 box, const Seen) { return metal::all(box.xy <= pixel.at + reach && box.zw >= pixel.at - reach); },
                [&](const uint cell, const Seen held) {
                    const Place place = nearest(cell, pixel);
                    const float away = pixel.pixels(place.gap);
                    const float share = 1.0F - away;
                    return away <= close ? Seen{held.edge, held.edge.patch == place.patch ? 0.0F : held.share, place, true} : share > held.share ? Seen{place, share, held.under, false} : held;
                },
                [](const Seen held) { return !held.filled; });
            const auto beyond = [&] {
                const Nearest found = tree.walked(
                    Nearest{{}, INFINITY},
                    [&](const float4 box, const Nearest held) { return metal::length_squared(metal::max(metal::max(box.xy - pixel.at, pixel.at - box.zw), 0.0F)) < held.squared; },
                    [&](const uint cell, const Nearest held) {
                        const Place place = nearest(cell, pixel);
                        const float squared = metal::length_squared(place.gap);
                        return squared < held.squared ? Nearest{place, squared} : held;
                    },
                    [](const Nearest) { return true; });
                return color(found.place);
            };
            const float4 under = seen.filled ? color(seen.under) : extended ? beyond() : float4(0.0F);
            return seen.share > 0.0F ? metal::mix(under, color(seen.edge), seen.share) : under;
        };
        return patches > 0U && pixel.valid() ? drawn() : float4(0.0F);
    }

private:
    auto nearest(const uint cell, const thread Pixel_span& pixel) const -> Place {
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

    auto color(const Place place) const -> float4 {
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

// --- [RAMPS]

struct Ramp_piece {
    vector_ramp_stop from;
    vector_ramp_stop to;
    float smoothness;

    auto plain() const -> bool { return from.power == 1.0F && smoothness <= 0.0F; }

    auto at(const Paint_blend blend, const float share) const -> float4 {
        const float4 first(from.color);
        const float4 last(to.color);
        const float way = from.power == 1.0F ? share : metal::powr(share, from.power);
        const auto smooth = [&] {
            const float span = to.position - from.position;
            const float4 straight = last - first;
            const float4 leaving = metal::mix(straight, span * float4(from.slope), smoothness);
            const float4 arriving = metal::mix(straight, span * float4(to.slope), smoothness);
            const float left = 1.0F - way;
            return first + way * way * (3.0F - 2.0F * way) * straight + way * left * (left * leaving - way * arriving);
        };
        return smoothness > 0.0F ? smooth() : blend.average(first, last, float2(way));
    }

    MEANING("Mean over a part of the way, exact where colors run straight and by four samples where they bend") auto mean(const Paint_blend blend, const float2 range) const -> float4 {
        constexpr float4 nodes(0.069431844F, 0.330009478F, 0.669990522F, 0.930568156F);
        constexpr float2 weights(0.173927423F, 0.326072577F);
        const float4 places = metal::mix(float4(range.x), float4(range.y), nodes);
        const auto sampled = [&] { return weights.x * (at(blend, places.x) + at(blend, places.w)) + weights.y * (at(blend, places.y) + at(blend, places.z)); };
        return plain() ? blend.average(float4(from.color), float4(to.color), range) : sampled();
    }
};

struct Paint_ramp {
    Paint_blend blend;
    const device vector_ramp_stop* stops;
    uint count;
    shading_texture_wrap across;
    float smoothness = 0.0F;

    MEANING("Mean color between two positions, in the space the ramp mixes in. With a seam, positions that far apart are one") auto average(const float2 range, const float seam = 0.0F) const
        -> float4 {
        const float period = wrap_period(across, 1.0F);
        return cycled(range, seam, [&](const float2 part) { return cycled(part, period, [&](const float2 held) { return reflected(held); }); });
    }

private:
    [[gnu::noinline]] auto mean(const float2 range) const -> float4 {
        const float span = range.y - range.x;
        const auto position = [&](const uint index) { return stops[index].position; };
        const auto color = [&](const uint index) { return float4(stops[index].color); };
        const auto outside = [&](const uint index) { return count == 0U || across == shading_texture_wrap_transparent_black ? float4(0.0F) : color(index); };
        const uint lowest = partition_point(0U, count, [&](const uint index) { return position(index) <= range.x; });
        const uint highest = partition_point(lowest, count, [&](const uint index) { return position(index) < range.y; });
        const auto part = [&](const uint piece) {
            const float start = piece == 0U ? -INFINITY : position(piece - 1U);
            const float end = piece == count ? INFINITY : position(piece);
            const float2 held = metal::clamp(range, start, end);
            const float share = span > 0.0F ? (held.y - held.x) / span : 1.0F;
            const auto mixed = [&] { return Ramp_piece{stops[piece - 1U], stops[piece], smoothness}.mean(blend, metal::saturate((held - start) / (end - start))); };
            return share > 0.0F ? share * (piece == 0U ? outside(0U) : piece == count ? outside(piece - 1U) : mixed()) : float4(0.0F);
        };
        const float4 first = part(lowest);
        const auto spread = [&] { return first + (float4(stops[highest - 1U].before) - float4(stops[lowest].before)) / span + part(highest); };
        return lowest == highest ? first : spread();
    }

    auto reflected(const float2 range) const -> float4 {
        const bool turned = across == shading_texture_wrap_mirror && range.y > 1.0F;
        const bool split = turned && range.x < 1.0F;
        const auto weighted = [&](const uint side, const float4 sum) {
            const float2 interval = turned && (!split || side != 0U) ? 2.0F - range.yx : range;
            const float weight = !split ? 1.0F : side == 0U ? 1.0F - range.x : range.y - 1.0F;
            return sum + weight * mean(split ? float2(interval.x, 1.0F) : interval);
        };
        return fold(Steps<2U>(split ? 2U : 1U), float4(0.0F), weighted) / (split ? range.y - range.x : 1.0F);
    }

    template <typename Piece>
    [[gnu::noinline]] static auto cycled(const float2 range, const float period, const thread Piece& piece) -> float4 {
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
};

// --- [PAINTS]

struct Paint_rows {
    struct Coordinates {
        metal::float3x3 scene MEANING("Pixels to the space the paint lies in");
        metal::float3x2 frame;

        auto operator()(const float2 pixel) const -> float2 {
            const float3 scaled = scene * float3(pixel, 1.0F);
            return frame * float3(scaled.xy / scaled.z, 1.0F);
        }
    };

    const device vector_ramp_stop* stops;
    const device vector_mesh_point* points;
    const device packed_float4* boxes;
    const device vector_color_site* sites;

    MEANING("Premultiplied color of a paint over a pixel, whose place on the page picks its dither") auto color(
        const device vector_paint& description, const shading_color_encoding encoding, const float dither, const float2 pixel, const uint2 page, const metal::float3x3 scene, const bool inks = false)
        const -> float4 {
        const vector_paint paint = description;
        const float4 tint = premultiply(float4(paint.tint));
        const Coordinates place{scene, transform(paint.frame)};
        const Paint_blend blend{encoding, paint.mixing};
        const auto graded = [&](const float4 mixed) {
            const float4 color = blend.left(mixed) * tint;
            const auto dithered = [&] {
                const float2 draws = sample_sequence(page, 0U, 0U)(0U).square;
                const float3 result = metal::clamp(color.rgb + (dither * (draws.x + draws.y - 1.0F) * color.a), metal::min(color.rgb, 0.0F), metal::max(color.rgb, color.a));
                return float4(inks ? metal::select(color.rgb, result, (color.rgb > 0.0F) && (color.rgb < color.a)) : result, color.a);
            };
            return dither > 0.0F ? dithered() : color;
        };
        const auto meshed = [&] {
            const Gradient_mesh mesh{points + paint.first, paint.columns, vector_mesh_patches(paint.count, paint.columns), paint.smoothness};
            return mesh.color(boxes + size_t(vector_boxes_a_point) * paint.first, paint.across != shading_texture_wrap_transparent_black, Pixel_span::around(pixel, place));
        };
        switch (paint.kind) {
        case vector_paint_kind_solid:
            return tint;
        case vector_paint_kind_image:
            return image(paint, pixel, place) * tint;
        case vector_paint_kind_freeform:
            return graded(freeform(paint.first, paint.count, place(pixel)));
        case vector_paint_kind_mesh:
            return graded(meshed());
        case vector_paint_kind_linear:
        case vector_paint_kind_radial:
        case vector_paint_kind_conic:
            return graded(gradient(blend, paint, pixel, place));
        }
    }

private:
    [[gnu::noinline]] auto freeform(const uint first, const uint count, const float2 point) const -> float4 {
#pragma METAL fp math_mode(safe)

        struct Mean {
            float4 sum;
            float weight;
            uint order MEANING("A point dominates a line through it, a line dominates sites away from the pixel");
        };

        const auto added = [&](const uint index, const Mean held) {
            const vector_color_site site = sites[first + index];
            const float2 edge = float2(site.end) - float2(site.start);
            const float2 from = point - float2(site.start);
            const float span = metal::length(edge);
            const float start = metal::length(from);
            const auto including = [&](const float4 color, const float weight, const uint order) {
                const Mean prior = order > held.order ? Mean{} : held;
                return weight > 0.0F && order >= held.order ? Mean{prior.sum + color * weight, prior.weight + weight, order} : held;
            };
            const auto single = [&] { return start > 0.0F ? including(float4(site.color), site.spread / start, 0U) : including(float4(site.color), site.spread, 2U); };
            const auto line = [&] {
                const float2 unit = edge / span;
                const float2 to = float2(site.end) - point;
                const float end = metal::length(to);
                const float across = metal::abs(wedge(edge, from)) / span;
                const float left = metal::dot(from, unit);
                const float right = metal::dot(to, unit);
                const auto color = [&](const float t) { return metal::mix(float4(site.color), float4(site.end_color), metal::saturate(t)); };
                const auto on_line = [&] { return including(color(left / span), site.spread * (metal::min(start, end) > 0.0F ? 2.0F : 1.0F) / span, 1U); };
                const auto integral = [&] {
                    const float ratio = span / (start + end);
                    const float area = ratio < 0.5F    ? 2.0F * metal::atanh(ratio)
                                       : across > 0.0F ? metal::asinh(left / across) + metal::asinh(right / across)
                                                       : metal::log(metal::max(start, end) / metal::min(start, end));
                    const float moment = ratio < 0x1p-5F ? ratio * (1.0F / 3.0F + (4.0F / 45.0F) * ratio * ratio) : 1.0F / ratio - 2.0F / area;
                    const float t = 0.5F + 0.5F * ((left - right) / (start + end)) * moment;
                    return including(color(t), site.spread * area / span, 0U);
                };
                return metal::min(start, end) <= 0.0F || (across <= 0.0F && metal::min(left, right) >= 0.0F) ? on_line() : integral();
            };
            return site.spread > 0.0F ? span > 0.0F ? line() : single() : held;
        };
        const Mean mean = fold(Steps<0x7FFFFFFFU>(present(point) ? count : 0U), Mean{}, added);
        return mean.weight > 0.0F ? mean.sum / mean.weight : float4(0.0F);
    }

    static auto radial(const float2 point, const float2 focal_point, const float focal_radius) -> float {
#pragma METAL fp math_mode(safe)
        constexpr float rounding = 8.0F * FLT_EPSILON;
        const float2 offset = point - focal_point;
        const float growth = 1.0F - focal_radius;
        const float2 squares(metal::length_squared(focal_point), growth * growth);
        const float square = metal::abs(squares.x - squares.y) > rounding * (squares.x + squares.y) ? squares.x - squares.y : 0.0F;
        const float half_linear = metal::dot(offset, focal_point) - focal_radius * growth;
        const float constant_term = metal::length_squared(offset) - focal_radius * focal_radius;
        const auto [discriminant, roots] = quadratic_roots(float3(square, half_linear, constant_term));
        const float2 kept = metal::select(float2(-INFINITY), roots, metal::isfinite(roots) && focal_radius + roots * growth >= 0.0F);
        return present(metal::max(kept.x, kept.y), discriminant >= 0.0F && metal::any(kept > -INFINITY));
    }

    [[gnu::noinline]] auto gradient(const Paint_blend blend, const thread vector_paint& paint, const float2 pixel, const thread Coordinates& place) const -> float4 {
        const bool turns = paint.kind == vector_paint_kind_conic;
        const auto position = [&](const float2 step) {
            const float2 point = place(pixel + step);
            return paint.kind == vector_paint_kind_radial ? radial(point, float2(paint.focal_point), paint.focal_radius)
                   : turns                                ? metal::fract(metal::precise::atan2(point.y, point.x) / math_tau) / paint.sweep
                                                          : point.x;
        };
        const float seam = turns ? 1.0F / paint.sweep : 0.0F;
        const float at = position(float2(0.0F));
        const float2 change = float2(position(float2(1.0F, 0.0F)), position(float2(0.0F, 1.0F))) - at;
        const float2 slope = metal::abs(turns ? change - seam * metal::round(change / seam) : change);
        const float reach = present(slope) ? 0.5F * (slope.x + slope.y) : 0.0F;
        return present(at) ? Paint_ramp{blend, stops + paint.first, paint.count, paint.across, paint.smoothness}.average(at + float2(-reach, reach), seam) : float4(0.0F);
    }

    [[gnu::noinline]] static auto image(const thread vector_paint& paint, const float2 pixel, const thread Coordinates& place) -> float4 {
        const float2 at = place(pixel);
        const metal::float2x2 steps(place(pixel + float2(1.0F, 0.0F)) - at, place(pixel + float2(0.0F, 1.0F)) - at);
        return anisotropic(paint.image, at, steps, paint.across, paint.down);
    }
};

#endif
