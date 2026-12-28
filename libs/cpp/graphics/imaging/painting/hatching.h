#pragma once

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifndef __METAL_VERSION__
#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { hatch_most_layers = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Hatch_relief : uint32_t {
    hatch_relief_none MEANING("The rows stay where they are"),
    hatch_relief_height MEANING("Height of a surface, in red"),
    hatch_relief_normal MEANING("Normal map of a surface")
} Hatch_relief;

typedef enum __attribute__((enum_extensibility(closed))) Hatch_tool : uint32_t {
    hatch_tool_pen MEANING("Lays ink where the picture is dark"),
    hatch_tool_knife MEANING("Takes ink away where the picture is light, out of what the pens lay in any order, or out of solid ink where every layer cuts")
} Hatch_tool;

typedef struct SUBJECT(pattern) Hatch_layer {
    Stroke_marks marks;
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
        16.0F,
        "Layer whose rows count the strokes, from 1, so each lies in the middle of a gap of that layer, or across its line where a knife is counted by a pen. 0 counts them by the pitch");
    float tremor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the width along a row, as a share of it") USUAL(0.0F, 0.3F);
    float tremor_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Distance between its swells, in spacings") USUAL(0.5F, 4.0F);
    Hatch_tool tool MEANING("Whether the strokes lay ink or cut white lines, whose widths follow the light");
} Hatch_layer;

typedef struct SUBJECT(pattern) Hatching {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    imaging_course course MEANING("What the rows of every layer follow. Without following they are ruled straight and nothing is solved");
    float toning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which widths are set so that all layers together leave as much ink as the picture is dark. 0 keeps the stated widths");
    float bend PARAMETER(parameter_unit_one, -256.0F, 256.0F, "Pixels a row moves for a full slope of the relief");
    Hatch_relief relief MEANING("What the picture of relief holds");
    uint32_t layers PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Layers bound");
    uint32_t seed;
} Hatching;

typedef enum __attribute__((enum_extensibility(open))) imaging_hatching_role : uint32_t {
    imaging_hatching_role_drawing MEANING("The finished drawing, premultiplied with the coverage of the picture") = 0U,
    imaging_hatching_role_picture MEANING("Picture to draw, premultiplied linear light") = 1U,
    imaging_hatching_role_relief MEANING("Height or normals that bend rows") = 2U,
    imaging_hatching_role_rows MEANING("Rows of every layer and their waves, kept from frame to frame") = 3U,
    imaging_hatching_role_guides MEANING("What the rows follow, a role for each imaging_guide in its order") = 4U,
    imaging_hatching_role_grounds
    MEANING("Ground of the first layer. Each layer takes two roles: the form its own rows follow in place of the shared one, then its share of the tone in red and of its widths in green") = 10U
} imaging_hatching_role;

static_assert(sizeof(Hatch_layer) == 100U && alignof(Hatch_layer) == 4U);
static_assert(sizeof(Hatching) == 128U && alignof(Hatching) == 4U && __builtin_offsetof(Hatching, course) == 44U);
static_assert(imaging_hatching_role_grounds + 2U * hatch_most_layers <= 64U);

// --- [LAYERS]

PRESET Hatch_layer hatch_layer_engraved = {.marks = {.width = 0.85F, .full = 0.92F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F};
PRESET Hatch_layer hatch_layer_engraved_crossing = {.marks = {.width = 0.75F, .onset = 0.4F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.4363323F};
PRESET Hatch_layer hatch_layer_pen SOURCE(
    "Tremor, gaps and widths of rows by Franklin Booth, Sixty Reproductions, 1925, leaf 48 (archive.org franklinboothsix00boot), and Viollet-le-Duc, Dictionnaire raisonné 3, "
    "view n204 (dictionnairerais03viol_0), both public domain. Length, jitter, shortening and taper estimated") = {
    .marks = {.length = 8.0F, .width = 0.5F, .full = 0.8F, .jitter = 0.5F, .shortening = 0.5F, .thinning = 0.36F, .unevenness = 0.4F, .taper = {0.2F, 0.2F}},
    .spacing = 6.0F,
    .pitch = 6.8F,
    .tremor = 0.15F,
    .tremor_length = 1.75F
};
PRESET Hatch_layer hatch_layer_sketched = {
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
PRESET Hatch_layer hatch_layer_dotted = {.marks = {.width = 0.8F, .full = 1.0F, .breaking = 0.6F, .taper = {0.15F, 0.15F}}, .spacing = 6.0F, .pitch = 1.0F};

PRESET Hatch_layer hatch_layer_cut = {.marks = {.width = 0.85F, .full = 0.92F}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.6108652F, .tool = hatch_tool_knife};
PRESET Hatch_layer hatch_layer_engraved_between = {.marks = {.width = 0.35F, .onset = 0.25F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F, .phase = 0.5F};
PRESET Hatch_layer hatch_layer_engraved_dots SOURCE(
    "Loose ticks in the gaps of two crossing families, a habit of Hendrick Goltzius. Size from 313 of them in his Farnese Hercules (Cleveland Museum of Art, CC0), which "
    "end near 0.65 of ink. He fills a fifth to a quarter of the gaps, and this look every one") = {
    .marks = {.length = 0.45F, .width = 0.2F, .onset = 0.65F, .full = 0.5F, .pressure = {0.0F, 1.0F}, .taper = {1.0F, 0.0F}},
    .spacing = 6.0F,
    .pitch = 1.0F,
    .angle = 0.4363323F,
    .phase = 0.5F,
    .counted = 1U
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <typename Number = Stroke_numbers>
struct Hatched_rows {
    Solved_rows rows;
    Number number;
};

template <typename Tap>
[[gnu::always_inline]] static inline auto relief_shift(const float2 point, const Hatching record, const Tap tap) -> float2 {
    const auto risen = [&] {
        const float4 sample = tap(point);
        const float share = metal::saturate(sample.a);
        const float height = safe_div(sample.r, sample.a);
        const auto height_at = [&](const float2 at) {
            const float4 neighbor = tap(at);
            return metal::mix(height, safe_div(neighbor.r, neighbor.a), metal::saturate(neighbor.a));
        };
        return record.relief == hatch_relief_height ? 0.5F * share * central_difference(height_at, point, 1.0F) : share > 0.0F ? 2.0F * sample.rg - share : float2(0.0F);
    };
    return record.bend != 0.0F && record.relief != hatch_relief_none ? record.bend * risen() : float2(0.0F);
}

[[gnu::always_inline]] static inline auto straight_hatching(const Hatching record, const Hatch_layer layer, const float2 point, const float pixel) -> Hatched_rows<> {
    const Ruled_place rows = straight_rows(point, bearing(record.course.hand + layer.angle), layer.spacing, layer.pitch);
    const float2 along = rows.along - layer.stagger * rows.across;
    return {{{float2(rows.cell.x - layer.stagger * rows.cell.y, rows.cell.y), along * pixel, rows.across * pixel}, 0.0F}, {}};
}

struct Even_ground {
    auto operator()(const uint, const Hatch_layer) const -> float2 { return float2(1.0F); }
};

template <typename Layers, typename Rows, typename Ground = Even_ground>
[[gnu::always_inline]] static inline auto hatched(const Hatching record, const Layers layers, const Rows rows, const float2 shift, const float darkness, const Ground ground = {}) -> float {
    constexpr float darkest = 0.999F;
    const auto crosses = [&](const uint index, const Hatch_layer layer) { return layer.counted > 0U && layer.counted <= record.layers && layer.counted != index + 1U; };
    const auto parts = [](const Hatch_layer layer, const Hatch_layer by) { return layer.tool == hatch_tool_knife && by.tool == hatch_tool_pen; };
    const auto toned = [&](const Hatch_layer layer, const float area) { return (layer.tool == hatch_tool_knife ? 1.0F - darkness : darkness) * area; };
    const auto placed = [&](const Hatch_layer layer, const Ruled_place found) {
        return Ruled_place{found.cell + float2(metal::dot(found.along, shift), metal::dot(found.across, shift) - layer.phase), found.along, found.across};
    };
    const auto counted = [&](const uint index, const Hatch_layer layer, const Ruled_place own) {
        const auto met = [&] {
            const uint other = layer.counted - 1U;
            const Hatch_layer by = layers(other);
            const Ruled_place crossed = placed(by, rows(other, by).rows.place);
            const float sense = wedge(own.across, crossed.across) > 0.0F ? -1.0F : 1.0F;
            return Ruled_place{float2(sense * (crossed.cell.y + (parts(layer, by) ? 0.0F : 0.5F)), own.cell.y), sense * crossed.across, own.across};
        };
        return crosses(index, layer) ? met() : own;
    };
    const auto stated = [&](const uint index, const Hatch_layer layer, const float dark) {
        const auto beside = [&] {
            const uint other = layer.counted - 1U;
            const Hatch_layer by = layers(other);
            const float held = metal::min(by.marks.share(by.pitch, toned(by, ground(other, by).x)), darkest);
            const float room = parts(layer, by) ? metal::max(held, 1.0F - darkest) : 1.0F - held;
            const float pitch = counted(index, layer, placed(layer, rows(index, layer).rows.place)).pitch();
            return metal::min(layer.marks.share(pitch, dark) / room, layer.marks.width_at(dark));
        };
        return metal::min(crosses(index, layer) ? beside() : layer.marks.share(layer.pitch, dark), darkest);
    };
    const Steps<hatch_most_layers> drawn(record.layers);
    const bool solid = record.layers > 0U && fold(drawn, true, [&](const uint index, const bool held) { return held && layers(index).tool == hatch_tool_knife; });
    const auto left_bare = [&](const uint index, const float2 held) {
        const Hatch_layer layer = layers(index);
        const float left = metal::log(1.0F - stated(index, layer, toned(layer, ground(index, layer).x)));
        return held + (layer.tool == hatch_tool_knife ? float2(0.0F, left) : float2(left, 0.0F));
    };
    const float2 laid = record.toning > 0.0F ? fold(drawn, float2(0.0F), left_bare) : float2(0.0F);
    const auto balanced = [&] {
        const float wanted = metal::clamp(darkness, 1.0F - darkest, darkest);
        const float start = metal::max(solid ? 0.0F : metal::log(1.0F - wanted) / laid.x, laid.y / metal::log(wanted));
        return fold(Steps<3>(), start, [&](const uint, const float power) {
            const float bare = solid ? 0.0F : metal::exp(power * laid.x);
            const float cut = laid.y / power;
            return power * metal::exp((metal::log(1.0F - bare) + cut - metal::log(wanted)) / (power * laid.x * bare / (1.0F - bare) + cut));
        });
    };
    const float share = (solid ? laid.y : laid.x) < 0.0F ? metal::mix(1.0F, balanced(), record.toning) : 1.0F;
    const float2 bare = fold(drawn, float2(1.0F), [&](const uint index, const float2 held) {
        Hatch_layer layer = layers(index);
        const bool cuts = layer.tool == hatch_tool_knife;
        const float2 under = ground(index, layer);
        const float dark = toned(layer, under.x);
        const float own = dark > 0.0F ? stated(index, layer, dark) : 0.0F;
        const auto marked = [&] {
            const auto found = rows(index, layer);
            const Ruled_place place = counted(index, layer, placed(layer, found.rows.place));
            const float width = layer.marks.width_at(dark) * (1.0F - metal::powr(1.0F - own, cuts ? 1.0F / share : share)) / own;
            const float evened = layer.marks.ends(dark) ? width : found.rows.evened(width);
            const uint field = branch(record.seed, index);
            layer.marks.width *= evened * metal::max(under.y, 0.0F) / layer.marks.width_at(dark);
            return crosses(index, layer) ? layer.marks.coverage(place, dark, field) : layer.marks.coverage(place, dark, field, found.number);
        };
        const float left = own > 0.0F ? 1.0F - marked() : 1.0F;
        return held * (cuts ? float2(1.0F, left) : float2(left, 1.0F));
    });
    return (solid ? 1.0F : 1.0F - bare.x) * bare.y;
}

#else

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SUBJECT(pattern) imaging_hatching_work {
    Hatching hatching MEANING("The plan counts its layers");
    const Hatch_layer* _Nullable layers;
    uint32_t layer_count;
} imaging_hatching_work;

[[gnu::nothrow]] size_t imaging_hatching_plan(
    const imaging_hatching_work* _Nonnull work, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
