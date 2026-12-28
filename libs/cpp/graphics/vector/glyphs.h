#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "paths.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum : uint32_t { vector_glyph_most_bands = 255U, vector_glyph_entry_limit = 1U << 24U, vector_glyph_entry_continued = 1U << 31U };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTLINES]

typedef struct vector_glyph_set {
    uint32_t outline_count;
    uint32_t curve_count;
    uint32_t band_count;
    uint32_t entry_count;
} vector_glyph_set;

typedef struct vector_glyph_outline {
    packed_float4 bounds MEANING("Low corner and size, in the space of the letter");
    uint32_t first_band;
    uint32_t band_count MEANING("Horizontal bands its height is cut into, 0 for an outline with no curves");
} vector_glyph_outline;

typedef struct vector_glyph_curve {
    packed_float2 start;
    packed_float2 control;
    packed_float2 end;
    packed_float2 following MEANING("Direction in which the outline goes on from the end, which a heavier letter closes its corners toward");
} vector_glyph_curve;

typedef struct vector_glyph_band {
    uint32_t first;
    uint32_t end;
} vector_glyph_band;

// --- [LETTERS]

typedef struct vector_glyph {
    packed_float4x4 transform MEANING("Space of the letter to clip space");
    packed_float4 color MEANING("Straight color. A picture takes its opacity alone");
    uint32_t outline MEANING("Outline of the set, vector_none for a letter that is a picture");
    uint32_t picture MEANING("Picture it shows, read where outline is vector_none");
    float weight MEANING("Pixels the letter grows on every side");
    float shown PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far the letter has appeared");
    float grain MEANING("Pixels of a grain of ink it appears by, 0 for an even fade");
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way over which one grain appears");
    packed_float2 shift MEANING("Pixels it stands aside, to the right and down");
    packed_float2 blur MEANING("Pixels its motion spreads it to each side, along one axis at a time");
} vector_glyph;

typedef struct vector_glyph_picture {
    packed_float4 bounds MEANING("Low corner and size, in the space of the letter");
    uint32_t width;
    uint32_t height;
    uint32_t first_texel MEANING("Its premultiplied half4 texels, from the top row down");
} vector_glyph_picture;

typedef struct vector_distance_atlas {
    simd_uint2 tile MEANING("Texels of one tile, which holds one outline with y up");
    uint32_t columns;
    float reach MEANING("Texels from an edge at which distance ends");
} vector_distance_atlas;

static_assert(sizeof(vector_distance_atlas) == 16U && alignof(vector_distance_atlas) == 8U);
static_assert(sizeof(vector_glyph_set) == 16U && alignof(vector_glyph_set) == 4U);
static_assert(sizeof(vector_glyph_outline) == 24U && alignof(vector_glyph_outline) == 4U);
static_assert(sizeof(vector_glyph_curve) == 32U && alignof(vector_glyph_curve) == 4U);
static_assert(sizeof(vector_glyph_band) == 8U && alignof(vector_glyph_band) == 4U);
static_assert(sizeof(vector_glyph) == 120U && alignof(vector_glyph) == 4U && __builtin_offsetof(vector_glyph, outline) == 80U);
static_assert(sizeof(vector_glyph_picture) == 28U && alignof(vector_glyph_picture) == 4U);

#ifdef __METAL_VERSION__

struct Glyph_footprint {
    float2 center;
    metal::float2x2 sides;

    static auto of(const float2 local, const float inverse_depth) -> Glyph_footprint {
        const float3 place(local * inverse_depth, inverse_depth);
        const float3 across = metal::dfdx(place);
        const float3 down = metal::dfdy(place);
        return {local, metal::float2x2((across.xy - local * across.z) / inverse_depth, (down.xy - local * down.z) / inverse_depth)};
    }

    auto widened(const float2 blur) const -> Glyph_footprint { return {center, metal::float2x2((1.0F + 2.0F * blur.x) * sides[0], (1.0F + 2.0F * blur.y) * sides[1])}; }

    auto valid() const -> bool { return present(sides[0]) && present(sides[1]) && metal::determinant(sides) != 0.0F; }
};

struct Pixel_slab {
    float2 rows;
    float2 left;
    float2 right;

    static auto edge(const float2 through, const float2 along) -> float2 {
        const float slope = safe_div(along.x, along.y);
        return float2(through.x - slope * through.y, slope);
    }

    static auto crossings(const Quadratic_curve arc, const float2 line, const float2 range) -> float2 {
#pragma METAL fp math_mode(safe)
        const float2 first = arc.control - arc.start;
        const float2 bend = (arc.end - arc.control) - first;
        const auto apart = [&](const float2 along) { return line.y * along.y - along.x; };
        const auto [discriminant, roots] = quadratic_roots(float3(apart(bend), apart(first), line.x + apart(arc.start)));
        return discriminant >= 0.0F ? metal::clamp(float2(metal::min(roots.x, roots.y), metal::max(roots.x, roots.y)), range.x, range.y) : float2(range.x);
    }

    auto swept(const Quadratic_curve arc) const -> float {
        const float2 span(metal::max(rows.x, metal::min(arc.start.y, arc.end.y)), metal::min(rows.y, metal::max(arc.start.y, arc.end.y)));
        const float2 reach(metal::min3(arc.start.x, arc.control.x, arc.end.x), metal::max3(arc.start.x, arc.control.x, arc.end.x));
        const float2 lefts = left.x + left.y * span;
        const float2 rights = right.x + right.y * span;
        const auto whole = [&] { return metal::sign(arc.end.y - arc.start.y) * 0.5F * (rights.x - lefts.x + rights.y - lefts.y) * (span.y - span.x); };
        const auto partial = [&] {
            const float2 ends = arc.parameters(1U, float4(span, span)).xy;
            const float2 range(metal::min(ends.x, ends.y), metal::max(ends.x, ends.y));
            const float2 entered = crossings(arc, left, range);
            const float2 leaving = crossings(arc, right, range);
            const float4 cuts(metal::min(entered.x, leaving.x),
                metal::min(metal::max(entered.x, leaving.x), metal::min(entered.y, leaving.y)),
                metal::max(metal::max(entered.x, leaving.x), metal::min(entered.y, leaving.y)),
                metal::max(entered.y, leaving.y));
            const auto density = [&](const float t) {
                const float2 at = arc.at(t);
                const float2 edges = float2(left.x, right.x) + float2(left.y, right.y) * at.y;
                return metal::clamp(edges.y - at.x, 0.0F, metal::max(edges.y - edges.x, 0.0F)) * arc.velocity(t).y;
            };
            const auto piece = [&](const float from, const float to) {
                const float half_width = 0.5F * (to - from);
                const float node = half_width * (1.0F / metal::sqrt(3.0F));
                const float middle = 0.5F * (from + to);
                return half_width > 0.0F ? half_width * (density(middle - node) + density(middle + node)) : 0.0F;
            };
            return piece(range.x, cuts.x) + piece(cuts.x, cuts.y) + piece(cuts.y, cuts.z) + piece(cuts.z, cuts.w) + piece(cuts.w, range.y);
        };
        return span.x >= span.y || reach.x >= metal::max(rights.x, rights.y) ? 0.0F : reach.y <= metal::min(lefts.x, lefts.y) ? whole() : partial();
    }
};

struct Pixel_parallelogram {
    metal::array<Pixel_slab, 3> slabs;
    float2 reach;
    float area;

    static auto of(const metal::float2x2 sides) -> Pixel_parallelogram {
        const auto raised = [](const float2 side) { return side.y < 0.0F ? -side : side; };
        const float2 one = raised(sides[0]);
        const float2 other = raised(sides[1]);
        const bool ordered = wedge(one, other) >= 0.0F;
        const float2 a = ordered ? one : other;
        const float2 b = ordered ? other : one;
        const float2 lowest = -0.5F * (a + b);
        const float turn = 0.5F * (a.y - b.y);
        const float4 rows(lowest.y, -metal::abs(turn), metal::abs(turn), -lowest.y);
        const auto slab = [&](const uint index) {
            const float2 span(rows[index], rows[index + 1U]);
            const float middle = 0.5F * (span.x + span.y);
            return Pixel_slab{
                span,
                middle < -turn ? Pixel_slab::edge(lowest, b) : Pixel_slab::edge(lowest + b, a),
                middle < turn ? Pixel_slab::edge(lowest, a) : Pixel_slab::edge(lowest + a, b),
            };
        };
        return {{{slab(0U), slab(1U), slab(2U)}}, 0.5F * (metal::abs(a) + metal::abs(b)), wedge(a, b)};
    }

    auto share(const Quadratic_curve arc) const -> float {
        const float rise = arc.control.y - arc.start.y;
        const float turn = safe_div(rise, rise - (arc.end.y - arc.control.y));
        const auto swept = [&](const Quadratic_curve part) { return slabs[0].swept(part) + slabs[1].swept(part) + slabs[2].swept(part); };
        return (turn > 0.0F && turn < 1.0F ? swept(arc.between(float2(0.0F, turn))) + swept(arc.between(float2(turn, 1.0F))) : swept(arc)) / area;
    }
};

struct Glyph_outlines {
    const device uchar* bytes;

    auto header() const -> const device vector_glyph_set& { return *reinterpret_cast<const device vector_glyph_set*>(bytes); }

    auto outlines() const -> const device vector_glyph_outline* { return reinterpret_cast<const device vector_glyph_outline*>(bytes + sizeof(vector_glyph_set)); }

    auto curves() const -> const device vector_glyph_curve* { return reinterpret_cast<const device vector_glyph_curve*>(outlines() + header().outline_count); }

    auto bands() const -> const device vector_glyph_band* { return reinterpret_cast<const device vector_glyph_band*>(curves() + header().curve_count); }

    auto entries() const -> const device uint* { return reinterpret_cast<const device uint*>(bands() + header().band_count); }

    auto coverage(const uint index, const Glyph_footprint pixel, const float2 blur = 0.0F, const float weight = 0.0F) const -> float {
        struct Walk {
            float winding;
            bool within;
        };

        const vector_glyph_outline outline = outlines()[index];
        const Pixel_parallelogram parallelogram = Pixel_parallelogram::of(pixel.widened(blur).sides);
        const float turned_area = metal::determinant(pixel.sides);
        const metal::float2x2 to_pixels = (1.0F / turned_area) * metal::float2x2(float2(pixel.sides[1].y, -pixel.sides[0].y), float2(-pixel.sides[1].x, pixel.sides[0].x));
        const float growth = -metal::copysign(weight, turned_area);
        const float2 reach = parallelogram.reach + weight * (metal::abs(pixel.sides[0]) + metal::abs(pixel.sides[1]));
        const float2 low = pixel.center - reach;
        const float2 high = pixel.center + reach;
        const auto grown = [&](const Quadratic_curve arc, const float2 following) {
            const Quadratic_curve held{to_pixels * arc.start, to_pixels * arc.control, to_pixels * arc.end};
            const float2 chord = held.end - held.start;
            const auto moved = [&](const float2 at, const float2 along) {
                const float2 heading = safe_normalize(metal::any(along != 0.0F) ? along : chord);
                return Boundary{Boundary::beside(at, heading, growth), heading};
            };
            const Boundary first = moved(held.start, held.control - held.start);
            const Boundary last = moved(held.end, held.end - held.control);
            const float2 next = moved(held.end, to_pixels * following).point;
            const auto placed = [&](const Quadratic_curve part) { return parallelogram.share({pixel.sides * part.start, pixel.sides * part.control, pixel.sides * part.end}); };
            return placed(arc_between(first, last)) + placed({last.point, 0.5F * (last.point + next), next});
        };
        const float count = float(outline.band_count);
        const float2 rows = count * (float2(low.y, high.y) - outline.bounds.y) / outline.bounds.w;
        const uint2 span = uint2(metal::clamp(rows, 0.0F, metal::max(count - 1.0F, 0.0F)));
        const vector_glyph_band opening = bands()[outline.first_band + span.x];
        const uint end = bands()[outline.first_band + span.y].end;
        const auto visited = [&](const uint step, const Walk held) {
            const uint at = opening.first + step;
            const uint entry = entries()[at];
            const auto crossed = [&] {
                const vector_glyph_curve curve = curves()[entry & ~uint(vector_glyph_entry_continued)];
                const Quadratic_curve arc{float2(curve.start) - pixel.center, float2(curve.control) - pixel.center, float2(curve.end) - pixel.center};
                const bool beyond = metal::min(arc.start.x, arc.end.x) >= reach.x;
                const bool apart = beyond || metal::max(arc.start.y, arc.end.y) <= -reach.y || metal::min(arc.start.y, arc.end.y) >= reach.y;
                const auto swept = [&] { return growth != 0.0F ? grown(arc, float2(curve.following)) : parallelogram.share(arc); };
                return Walk{apart ? held.winding : held.winding + swept(), !beyond || span.x != span.y};
            };
            return at >= opening.end && (entry & vector_glyph_entry_continued) != 0U ? held : crossed();
        };
        const bool drawn = outline.band_count > 0U && rows.x < count && rows.y > 0.0F;
        const Walk walk = fold(Steps<vector_glyph_entry_limit>(drawn ? metal::subsat(end, opening.first) : 0U), Walk{0.0F, true}, visited, [](const Walk held) { return held.within; });
        return metal::saturate(metal::abs(walk.winding));
    }
};

struct Glyph_picture {
    const device half4* texels;
    vector_glyph_picture picture;

    auto get_width() const -> uint { return picture.width; }

    auto get_height() const -> uint { return picture.height; }

    auto read(const uint2 at) const -> float4 { return float4(texels[picture.first_texel + at.y * picture.width + at.x]); }

    auto operator()(const float2 local) const -> float4 {
        const float4 bounds(picture.bounds);
        const float2 uv = (local - bounds.xy) / bounds.zw;
        const bool inside = metal::all(uv >= 0.0F && uv <= 1.0F);
        return inside ? bilinear(*this, float2(uv.x, 1.0F - uv.y) * float2(picture.width, picture.height), shading_texture_wrap_transparent_black, shading_texture_wrap_transparent_black)
                      : float4(0.0F);
    }
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

static inline auto reveal_opacity(const float2 position, const float phase, const float grain, const float softness) -> float {
    const auto printed = [&] {
        const float spread = metal::min(0.5F, softness);
        const float threshold = metal::mix(spread, 1.0F - spread, sample_sequence(as_type<uint2>(int2(metal::floor(position / grain))), 0U, 0U)(0U).scalar());
        return smootherstep(threshold - spread, threshold + spread, phase);
    };
    return phase <= 0.0F || phase >= 1.0F || grain <= 0.0F ? phase : printed();
}

template <typename Sample>
static inline auto swept(const Sample tap, const float reach) -> decltype(tap(0.0F)) {
    const float node = metal::sqrt(3.0F / 5.0F) * reach;
    return reach > 0.0F ? decltype(tap(0.0F))((8.0F * float4(tap(0.0F)) + 5.0F * (float4(tap(-node)) + float4(tap(node)))) / 18.0F) : tap(0.0F);
}

#else

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

[[gnu::nothrow]] MEANING("Prepares outlines once for any number of letters, sizes and views, one for each path, and returns the bytes they take. Storage of that size receives the "
                         "vector_glyph_set. Every contour closes, and flatness is the farthest a curve may stray, in the space of the letter")
size_t vector_glyph_set_write(const vector_paths* outlines, float flatness, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Fits paths as one letter into a tile of an atlas and returns the bytes of the field_tree its distances are read from. Edges count in two of three channels, which change "
                         "at each turn of more than corner radians, so corners stay sharp in a map read larger than it was drawn. frame receives the low corner and the size of the tile in the space "
                         "of the letter") size_t
vector_outline_tree_write(const vector_paths* letter,
    const vector_distance_atlas* atlas,
    float flatness,
    float corner,
    packed_float4* _Nullable frame,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
#endif
