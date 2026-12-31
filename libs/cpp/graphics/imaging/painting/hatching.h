#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/primitives.h"

#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

enum { imaging_hatch_most_layers = 16 };

typedef enum __attribute__((enum_extensibility(closed))) imaging_hatch_relief : uint32_t {
    imaging_hatch_relief_none MEANING("The rows stay where they are"),
    imaging_hatch_relief_height MEANING("Height of a surface, in red"),
    imaging_hatch_relief_normal MEANING("Normal map of a surface")
} imaging_hatch_relief;

typedef enum __attribute__((enum_extensibility(closed))) imaging_hatch_tool : uint32_t {
    imaging_hatch_tool_pen MEANING("Lays ink where the picture is dark"),
    imaging_hatch_tool_knife MEANING("Takes ink away where the picture is light, out of what the pens lay in any order, or out of solid ink where every layer cuts")
} imaging_hatch_tool;

typedef struct SUBJECT(pattern) imaging_hatch_layer {
    shading_stroke_marks marks;
    float spacing PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Pixels between rows") USUAL(1.0F, 4096.0F);
    float pitch PARAMETER(parameter_unit_one, 0x1p-126F, __FLT_MAX__, "Distance between strokes along a row, in spacings. Below their length strokes overlap") USUAL(0.05F, 256.0F);
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in strokes");
    float angle PARAMETER(
        parameter_unit_radian, -INFINITY, INFINITY, "Direction of the rows from the form, 0 along it and a quarter turn around it. Half a turn more starts every stroke at its other end")
        USUAL(-3.1415927F, 3.1415927F);
    packed_float2 crowding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tone rows and strokes take by moving closer, 0 for an even distance") LANES("rows", "strokes");
    float phase PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the rows in spacings. At 0.5 they lie in the gaps of a layer with the same rows");
    uint32_t counted PARAMETER(parameter_unit_one,
        0.0F,
        imaging_hatch_most_layers,
        "Layer whose rows count the strokes, from 1, so each lies in the middle of a gap of that layer, or across its line where a knife is counted by a pen. 0 counts them by the pitch");
    float tremor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the width along a row, as a share of it") USUAL(0.0F, 0.3F);
    float tremor_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Distance between its swells, in spacings") USUAL(0.5F, 4.0F);
    imaging_hatch_tool tool MEANING("Whether the strokes lay ink or cut white lines, whose widths follow the light");
    float patch PARAMETER(parameter_unit_one,
        0.0F,
        64.0F,
        "Strokes side by side in a patch, which lie parallel and end where the next patch begins, so none crosses another. Every layer with patches of one size shares them. The patch sets their "
        "length, so length, pitch, stagger, jitter and crowding do not count. 0 for rows that run on across the picture") USUAL(0.0F, 12.0F);
    float turning PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Farthest a patch turns from the form to either side, by a draw of its own") USUAL(0.0F, 0.7853982F);
    float wander PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Farthest a row strays to its side, in spacings. Rows beside it stray with it, so none meets another") USUAL(0.0F, 0.5F);
    float wander_length PARAMETER(parameter_unit_one, 2.0F, 100.0F, "Way from one stray to the next, in spacings") USUAL(2.0F, 24.0F);
} imaging_hatch_layer;

typedef struct SUBJECT(pattern) imaging_hatching {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    imaging_course course MEANING("What the rows of every layer follow. Without following they are ruled straight and nothing is solved");
    float toning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which widths are set so that all layers together leave as much ink as the picture is dark. 0 keeps the stated widths");
    float bend PARAMETER(parameter_unit_one, -256.0F, 256.0F, "Pixels a row moves for a full slope of the relief");
    imaging_hatch_relief relief MEANING("What the picture of relief holds");
    uint32_t layers PARAMETER(parameter_unit_one, 0.0F, imaging_hatch_most_layers, "Layers bound");
    uint32_t seed;
} imaging_hatching;

typedef enum __attribute__((enum_extensibility(open))) imaging_hatching_role : uint32_t {
    imaging_hatching_role_drawing MEANING("The finished drawing, premultiplied with the coverage of the picture") = 0U,
    imaging_hatching_role_picture MEANING("Picture to draw, premultiplied linear light") = 1U,
    imaging_hatching_role_relief MEANING("Height or normals that bend rows") = 2U,
    imaging_hatching_role_rows MEANING("Rows of every layer and their waves, kept from frame to frame") = 3U,
    imaging_hatching_role_guides MEANING("What the rows follow, a role for each imaging_guide in its order") = 4U,
    imaging_hatching_role_grounds
    MEANING("Ground of the first layer. Each layer takes two roles: the form its own rows follow in place of the shared one, then its share of the tone in red and of its widths in green") = 10U
} imaging_hatching_role;

static_assert(sizeof(imaging_hatch_layer) == 116U && alignof(imaging_hatch_layer) == 4U);
static_assert(sizeof(imaging_hatching) == 128U && alignof(imaging_hatching) == 4U && __builtin_offsetof(imaging_hatching, course) == 44U);
static_assert(imaging_hatching_role_grounds + 2U * imaging_hatch_most_layers <= 64U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(pattern) imaging_hatching_work {
    imaging_hatching hatching MEANING("The plan counts its layers");
    const imaging_hatch_layer* _Nullable layers;
    uint32_t layer_count;
} imaging_hatching_work;

#endif

// --- [VALUES] --------------------------------------------------------------------------

PRESET(imaging_hatch_layer, engraved) = {.marks = {.width = 0.85F, .full = 0.92F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F};
PRESET(imaging_hatch_layer, engraved_crossing) = {.marks = {.width = 0.75F, .onset = 0.4F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.4363323F};
PRESET(imaging_hatch_layer, dotted) = {.marks = {.width = 0.8F, .full = 1.0F, .breaking = 0.6F, .taper = {0.15F, 0.15F}}, .spacing = 6.0F, .pitch = 1.0F};
PRESET(imaging_hatch_layer, cut) = {.marks = {.width = 0.85F, .full = 0.92F}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.6108652F, .tool = imaging_hatch_tool_knife};
PRESET(imaging_hatch_layer, engraved_between) = {.marks = {.width = 0.35F, .onset = 0.25F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F, .phase = 0.5F};

PRESET(imaging_hatch_layer, pen) SOURCE(
    "Tremor, gaps and widths of rows by Franklin Booth, Sixty Reproductions, 1925, leaf 48 (archive.org franklinboothsix00boot), and Viollet-le-Duc, Dictionnaire raisonné 3, "
    "view n204 (dictionnairerais03viol_0), both public domain. Length, jitter, shortening and taper estimated") = {
    .marks = {.length = 8.0F, .width = 0.5F, .full = 0.8F, .jitter = 0.5F, .shortening = 0.5F, .thinning = 0.36F, .unevenness = 0.4F, .taper = {0.2F, 0.2F}},
    .spacing = 6.0F,
    .pitch = 6.8F,
    .tremor = 0.15F,
    .tremor_length = 1.75F
};

PRESET(imaging_hatch_layer, patched) SOURCE(
    "Patches of 6 to 12 parallel strokes, turned from the form by up to about 45 degrees, read by eye on Franklin Booth, Sixty Reproductions, 1925 (archive.org franklinboothsix00boot), and "
    "Auguste Lepère, both public domain. Strays by Booth, whose rows leave their middle by 4 to 5 % of the gap over about one spacing. The rest as imaging_hatch_layer_pen") = {
    .marks = {.length = 9.0F, .width = 0.5F, .full = 0.8F, .shortening = 0.25F, .thinning = 0.36F, .unevenness = 0.4F, .taper = {0.1F, 0.2F}},
    .spacing = 6.0F,
    .pitch = 9.0F,
    .tremor = 0.15F,
    .tremor_length = 1.75F,
    .patch = 9.0F,
    .turning = 0.7853982F,
    .wander = 0.12F,
    .wander_length = 2.0F
};

PRESET(imaging_hatch_layer, sketched) = {
    .marks =
        {.length = 8.0F,
            .width = 0.4F,
            .full = 0.8F,
            .jitter = 0.28F,
            .shortening = 0.6F,
            .thinning = 0.28F,
            .unevenness = 1.0F,
            .leaning = 0.048F,
            .pressure = {0.44F, 0.52F},
            .taper = {0.15F, 0.05F}},
    .spacing = 6.0F,
    .pitch = 6.8F
};

PRESET(imaging_hatch_layer, engraved_dots) SOURCE(
    "Loose ticks in the gaps of two crossing families, as in the Farnese Hercules by Hendrick Goltzius (Cleveland Museum of Art, CC0). Size from 313 ticks, which "
    "end near 0.65 of ink. The print fills a fifth to a quarter of the gaps, and this look every one") = {
    .marks = {.length = 0.45F, .width = 0.2F, .onset = 0.65F, .full = 0.5F, .pressure = {0.0F, 1.0F}, .taper = {1.0F, 0.0F}},
    .spacing = 6.0F,
    .pitch = 1.0F,
    .angle = 0.4363323F,
    .phase = 0.5F,
    .counted = 1U
};

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_hatching_plan(
    const imaging_hatching_work* _Nonnull work, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif

#else

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Number = Stroke_numbers>
struct Hatched_rows {
    Solved_rows rows;
    Number number;
    float length MEANING("Spacings from end to end of the stroke that crosses its patch, 0 for rows that run on") = 0.0F;
};

struct Even_ground {
    auto operator()(const uint, const imaging_hatch_layer&) const -> float2 { return float2(1.0F); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Spacings by which the rows stray to their sides at a point of the page") [[gnu::always_inline]] static inline auto row_stray(
    const imaging_hatch_layer layer, const float2 point, const float2 pitch, const uint field) -> Dual<2> {
    const auto strayed = [&]() -> Dual<2> {
        const float rate = 1.0F / (layer.spacing * metal::max(layer.wander_length, 2.0F));
        return layer.wander * perlin_noise(field)(point * rate, Dual<2>::diagonal(pitch * rate));
    };
    return layer.wander > 0.0F ? strayed() : Dual<2>();
}

static inline auto wandered(const Ruled_place place, const Dual<2> stray) -> Ruled_place { return {place.cell + float2(0.0F, stray.value), place.along, place.across + stray.slope}; }

MEANING("Strokes of the patch a point lies in, each from one side of it to the other where the shift, its stray and its phase lay it. Its heading is asked for at the middle of the patch") template <
    typename Heading>
[[gnu::always_inline]] static inline auto patched_hatching(
    const imaging_hatching record, const imaging_hatch_layer layer, const float2 point, const float2 pitch, const float2 shift, const float strayed, const Heading heading) -> Hatched_rows<> {
    struct Nearest {
        int2 cell;
        float distance;
    };

    constexpr float scatter = 0.7F;
    constexpr uint near = 3U;
    constexpr uint around = 5U;
    const float side = layer.patch * layer.spacing;
    const uint field = branch(record.seed, 2U * uint(imaging_hatch_most_layers));
    const auto middle_of = [&](const int2 cell) { return side * (float2(cell) + 0.5F + scatter * (unit_draws(cell, field).xy - 0.5F)); };
    const auto beside = [](const uint index, const uint width) { return int2(uint2(index % width, index / width)) - int(width / 2U); };
    const int2 home = int2(metal::floor(point / side));
    const int2 cell = fold(Steps<near * near>(), Nearest{home, INFINITY}, [&](const uint index, const Nearest held) {
        const int2 other = home + beside(index, near);
        const float distance = metal::distance_squared(point, middle_of(other));
        return distance < held.distance ? Nearest{other, distance} : held;
    }).cell;
    const float2 middle = middle_of(cell);
    const float4 draw = unit_draws(cell, branch(field, 1U));
    const float2 along = rotation(layer.angle + layer.turning * (2.0F * draw.x - 1.0F)) * heading(middle);
    const float2 across(-along.y, along.x);
    const float row = metal::dot(across, point - middle) / layer.spacing + draw.y;
    const float ahead = strayed + metal::dot(across, shift * pitch) / layer.spacing - layer.phase;
    const float drawn = metal::rint(row + ahead) - ahead;
    const float line = layer.spacing * (drawn - draw.y);
    const float2 reach = fold(Steps<around * around>(), float2(side), [&](const uint index, const float2 held) {
        const float2 way = middle_of(cell + beside(index, around)) - middle;
        const float rate = metal::dot(along, way);
        const float gap = 0.5F * metal::length_squared(way) - line * metal::dot(across, way);
        const float limit = safe_div(gap, metal::abs(rate), side);
        return metal::min(held, metal::select(float2(side), float2(limit), float2(-rate, rate) > 0.0F));
    });
    const float span = reach.x + reach.y;
    const bool crosses = span > 0.0F;
    const float length = crosses ? span : layer.spacing;
    const float place = crosses ? (metal::dot(along, point - middle) + reach.x) / length - 0.5F : 0.0F;
    const int2 key = int2(uint2(draw.zw * float2(255.0F, 1023.0F)));
    return {{{float2(key) + float2(place, crosses ? row : drawn + 0.5F), along * pitch / length, across * pitch / layer.spacing}, 0.0F}, {}, length / layer.spacing};
}

template <typename Tap>
[[gnu::always_inline]] static inline auto relief_shift(const float2 point, const imaging_hatching record, const Tap tap) -> float2 {
    const auto risen = [&] {
        const float4 sample = tap(point);
        const float share = metal::saturate(sample.a);
        const float height = safe_div(sample.r, sample.a);
        const auto height_at = [&](const float2 at) __attribute__((always_inline)) {
            const float4 neighbor = tap(at);
            return metal::mix(height, safe_div(neighbor.r, neighbor.a), metal::saturate(neighbor.a));
        };
        return record.relief == imaging_hatch_relief_height ? 0.5F * share * central_difference(height_at, point, 1.0F) : share > 0.0F ? 2.0F * sample.rg - share : float2(0.0F);
    };
    return record.bend != 0.0F && record.relief != imaging_hatch_relief_none ? record.bend * risen() : float2(0.0F);
}

[[gnu::always_inline]] static inline auto straight_hatching(
    const imaging_hatching record, const imaging_hatch_layer layer, const float2 point, const float2 pitch, const float2 shift, const float strayed) -> Hatched_rows<> {
    const auto ruled = [&]() -> Hatched_rows<> {
        const Ruled_place rows = straight_rows(point, bearing(record.course.hand + layer.angle), layer.spacing, layer.pitch);
        const float2 along = rows.along - layer.stagger * rows.across;
        return {{{float2(rows.cell.x - layer.stagger * rows.cell.y, rows.cell.y), along * pitch, rows.across * pitch}, 0.0F}, {}};
    };
    return layer.patch > 0.0F ? patched_hatching(record, layer, point, pitch, shift, strayed, [&](const float2) { return bearing(record.course.hand); }) : ruled();
}

template <typename Layers, typename Rows, typename Ground = Even_ground>
[[gnu::always_inline]] static inline auto hatched(const imaging_hatching record, const Layers stated_layers, const Rows rows, const float2 shift, const float darkness, const Ground ground = {})
    -> float {
    constexpr float darkest = 0.999F;
    const Steps<imaging_hatch_most_layers> drawn(record.layers);
    const auto layers = [&](const uint index) {
        const imaging_hatch_layer layer = stated_layers(index);
        const auto marks = with<&shading_stroke_marks::length, &shading_stroke_marks::jitter>(layer.marks, layer.patch, 0.0F);
        return layer.patch > 0.0F ? with<&imaging_hatch_layer::marks, &imaging_hatch_layer::pitch>(layer, marks, layer.patch) : layer;
    };
    const auto crosses = [&](const uint index, const imaging_hatch_layer& layer) { return layer.counted > 0U && layer.counted <= drawn.count && layer.counted != index + 1U; };
    const auto parts = [](const imaging_hatch_layer& layer, const imaging_hatch_layer& by) { return layer.tool == imaging_hatch_tool_knife && by.tool == imaging_hatch_tool_pen; };
    const auto toned = [&](const imaging_hatch_layer& layer, const float area) { return (layer.tool == imaging_hatch_tool_knife ? 1.0F - darkness : darkness) * area; };
    const auto placed = [&](const imaging_hatch_layer& layer, const Ruled_place& found) {
        return Ruled_place{found.cell + float2(metal::dot(found.along, shift), metal::dot(found.across, shift) - layer.phase), found.along, found.across};
    };
    const auto counted = [&](const uint index, const imaging_hatch_layer& layer, const Ruled_place& own) {
        const auto met = [&] {
            const uint other = layer.counted - 1U;
            const imaging_hatch_layer by = layers(other);
            const Ruled_place crossed = placed(by, rows(other, by).rows.place);
            const float sense = wedge(own.across, crossed.across) > 0.0F ? -1.0F : 1.0F;
            return Ruled_place{float2(sense * (crossed.cell.y + (parts(layer, by) ? 0.0F : 0.5F)), own.cell.y), sense * crossed.across, own.across};
        };
        return crosses(index, layer) ? met() : own;
    };
    const auto share_of = [&](const imaging_hatch_layer& layer, const float dark, const float pitch, const bool crossed) {
        const float own = layer.marks.share(pitch, dark);
        const auto beside = [&] {
            const uint other = layer.counted - 1U;
            const imaging_hatch_layer by = layers(other);
            const float held = metal::min(by.marks.share(by.pitch, toned(by, ground(other, by).x)), darkest);
            const float room = parts(layer, by) ? metal::max(held, 1.0F - darkest) : 1.0F - held;
            return metal::min(own / room, layer.marks.width_at(dark));
        };
        return metal::min(crossed ? beside() : own, darkest);
    };
    const float3 laid = fold(drawn, float3(0.0F), [&](const uint index, const float3 held) {
        const imaging_hatch_layer layer = layers(index);
        const auto left_bare = [&] {
            const bool crossed = crosses(index, layer);
            const float pitch = crossed ? counted(index, layer, placed(layer, rows(index, layer).rows.place)).pitch() : layer.pitch;
            return metal::log(1.0F - share_of(layer, toned(layer, ground(index, layer).x), pitch, crossed));
        };
        const float left = record.toning > 0.0F ? left_bare() : 0.0F;
        return held + (layer.tool == imaging_hatch_tool_knife ? float3(0.0F, left, 0.0F) : float3(left, 0.0F, 1.0F));
    });
    const bool solid = drawn.count > 0U && laid.z == 0.0F;
    const auto balanced = [&] {
        const float wanted = metal::clamp(darkness, 1.0F - darkest, darkest);
        const float start = metal::max(solid ? 0.0F : metal::log(1.0F - wanted) / laid.x, laid.y / metal::log(wanted));
        return fold(Steps<3>(), start, [&](const uint, const float power) __attribute__((always_inline)) {
            const float bare = solid ? 0.0F : metal::exp(power * laid.x);
            const float cut = laid.y / power;
            return power * metal::exp((metal::log(1.0F - bare) + cut - metal::log(wanted)) / (power * laid.x * bare / (1.0F - bare) + cut));
        });
    };
    const float share = (solid ? laid.y : laid.x) < 0.0F ? metal::mix(1.0F, balanced(), record.toning) : 1.0F;
    const float2 bare = fold(drawn, float2(1.0F), [&](const uint index, const float2 held) {
        imaging_hatch_layer layer = layers(index);
        const bool cuts = layer.tool == imaging_hatch_tool_knife;
        const float2 under = ground(index, layer);
        const float dark = toned(layer, under.x);
        const float base = dark > 0.0F ? layer.marks.width_at(dark) : 0.0F;
        const auto marked = [&] {
            const auto found = rows(index, layer);
            const Ruled_place place = counted(index, layer, placed(layer, found.rows.place));
            const bool crossed = crosses(index, layer);
            const float own = share_of(layer, dark, crossed ? place.pitch() : layer.pitch, crossed && share != 1.0F);
            const float width = share == 1.0F ? base : base * safe_div(1.0F - metal::powr(1.0F - own, cuts ? 1.0F / share : share), own);
            const float evened = layer.marks.ends(dark) ? width : found.rows.evened(width);
            const uint field = branch(record.seed, index);
            layer.marks.length = found.length > 0.0F ? found.length : layer.marks.length;
            layer.marks.width *= evened * metal::max(under.y, 0.0F) / base;
            return own > 0.0F ? (crossed ? layer.marks.coverage(place, dark, field) : layer.marks.coverage(place, dark, field, found.number)) : 0.0F;
        };
        const float left = base > 0.0F ? 1.0F - marked() : 1.0F;
        return held * (cuts ? float2(1.0F, left) : float2(left, 1.0F));
    });
    return (solid ? 1.0F : 1.0F - bare.x) * bare.y;
}

#endif
