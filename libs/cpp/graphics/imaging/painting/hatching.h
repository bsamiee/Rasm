#pragma once

#include "graphics/imaging/analysis/stripes.h"
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { hatch_most_layers = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Hatch_relief : uint32_t { hatch_relief_none, hatch_relief_height, hatch_relief_normal } Hatch_relief;

typedef struct Hatch_layer {
    Stroke_marks marks;
    float spacing PARAMETER(parameter_unit_one, 1.0F, 4096.0F, "Pixels between rows");
    float pitch PARAMETER(parameter_unit_one, 0.05F, 256.0F, "Distance between strokes along a row, in spacings. Below their length strokes overlap");
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in strokes");
    float angle PARAMETER(
        parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the rows from the form, 0 along it and a quarter turn around it. Half a turn more starts every stroke at its other end");
    packed_float2 crowding MEANING("Share of the tone rows and strokes take by moving closer, 0 for an even distance");
    float phase PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of the rows in spacings. At 0.5 they lie in the gaps of a layer with the same rows");
    uint32_t counted PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Layer whose rows count the strokes, from 1, so each lies in the middle of a gap of that layer. 0 counts them by the pitch");
    float tremor PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the width along a row, as a share of it") USUAL(0.0F, 0.3F);
    float tremor_length PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Distance between its swells, in spacings") USUAL(0.5F, 4.0F);
} Hatch_layer;

typedef struct Hatching {
    packed_float4 ink;
    packed_float4 paper;
    packed_float3 luminance;
    float hand PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the form is taken to have where nothing shows it");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which rows turn along the form. 0 draws straight rows and solves nothing");
    float toning PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which widths are set so that all layers together lay as much ink as the picture is dark. 0 keeps the stated widths");
    float bend PARAMETER(parameter_unit_one, -256.0F, 256.0F, "Pixels a row moves for a full slope of the relief");
    Hatch_relief relief MEANING("What the picture of relief holds");
    uint32_t layers PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Layers bound");
    uint32_t seed;
} Hatching;

typedef struct Engraving {
    Hatching hatching;
    Hatch_layer layers[2];
} Engraving;

static_assert(sizeof(Hatch_layer) == 96U && alignof(Hatch_layer) == 4U);
static_assert(sizeof(Hatching) == 72U && alignof(Hatching) == 4U);
static_assert(sizeof(Engraving) == 264U && alignof(Engraving) == 4U);

// --- [LAYERS]

PRESET Hatch_layer hatch_layer_engraved = {.marks = {.width = 0.85F, .full = 0.92F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F};
PRESET Hatch_layer hatch_layer_engraved_crossing = {.marks = {.width = 0.75F, .onset = 0.4F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.4363323F};
PRESET Hatch_layer hatch_layer_pen = {
    .marks = {.length = 8.0F, .width = 0.5F, .full = 0.8F, .jitter = 0.5F, .shortening = 0.5F, .thinning = 0.45F, .taper = {0.2F, 0.2F}}, .spacing = 6.0F, .pitch = 6.8F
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
PRESET Hatch_layer hatch_layer_dotted = {.marks = {.width = 0.8F, .full = 1.0F, .breaking = 0.6F, .taper = {0.15F, 0.15F}}, .spacing = 6.0F, .pitch = 2.0F, .stagger = 0.5F};

PRESET Hatch_layer hatch_layer_engraved_between = {.marks = {.width = 0.35F, .onset = 0.25F, .full = 1.0F}, .spacing = 6.0F, .pitch = 1.0F, .angle = -0.9599311F, .phase = 0.5F};
PRESET Hatch_layer hatch_layer_engraved_dots = {
    .marks = {.length = 0.45F, .width = 0.2F, .full = 0.4F, .pressure = {0.0F, 1.0F}, .taper = {1.0F, 0.0F}}, .spacing = 6.0F, .pitch = 1.0F, .angle = 0.4363323F, .phase = 0.5F, .counted = 1U
};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

template <typename Number = Stroke_numbers>
struct Hatched_rows {
    Solved_rows rows;
    Number number;
};

template <typename Tap>
static inline auto relief_shift(const float2 point, const Hatching record, const Tap tap) -> float2 {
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

static inline auto straight_hatching(const Hatching record, const Hatch_layer layer, const float2 point, const float pixel) -> Hatched_rows<> {
    const Ruled_place rows = straight_rows(point, bearing(record.hand + layer.angle), layer.spacing, layer.pitch);
    const float2 along = rows.along - layer.stagger * rows.across;
    return {{{float2(rows.cell.x - layer.stagger * rows.cell.y, rows.cell.y), along * pixel, rows.across * pixel}, 0.0F}, {}};
}

struct Even_ground {
    auto operator()(const uint, const Hatch_layer) const -> float2 { return float2(1.0F); }
};

template <typename Layers, typename Rows, typename Ground = Even_ground>
static inline auto hatched(const Hatching record, const Layers layers, const Rows rows, const float2 shift, const float darkness, const Ground ground = {}) -> float {
    constexpr float darkest = 0.999F;
    const auto crosses = [&](const uint index, const Hatch_layer layer) { return layer.counted > 0U && layer.counted <= record.layers && layer.counted != index + 1U; };
    const auto placed = [&](const Hatch_layer layer, const Ruled_place found) {
        return Ruled_place{found.cell + float2(metal::dot(found.along, shift), metal::dot(found.across, shift) - layer.phase), found.along, found.across};
    };
    const auto counted = [&](const uint index, const Hatch_layer layer, const Ruled_place own) {
        const auto gaps = [&] {
            const uint other = layer.counted - 1U;
            const Hatch_layer by = layers(other);
            const Ruled_place crossed = placed(by, rows(other, by).rows.place);
            const float sense = wedge(own.across, crossed.across) > 0.0F ? -1.0F : 1.0F;
            return Ruled_place{float2(sense * (crossed.cell.y + 0.5F), own.cell.y), sense * crossed.across, own.across};
        };
        return crosses(index, layer) ? gaps() : own;
    };
    const auto stated = [&](const uint index, const float dark) {
        const Hatch_layer layer = layers(index);
        const auto beside = [&] {
            const Hatch_layer by = layers(layer.counted - 1U);
            const float gap = 1.0F - metal::min(stroke_share(by.marks, by.pitch, darkness * ground(layer.counted - 1U, by).x), darkest);
            const float pitch = counted(index, layer, placed(layer, rows(index, layer).rows.place)).pitch();
            return metal::min(stroke_share(layer.marks, pitch, dark) / gap, stroke_width(layer.marks, dark));
        };
        return metal::min(crosses(index, layer) ? beside() : stroke_share(layer.marks, layer.pitch, dark), darkest);
    };
    const Steps<hatch_most_layers> drawn(record.layers);
    const float laid =
        record.toning > 0.0F ? fold(drawn, 0.0F, [&](const uint index, const float held) { return held + metal::log(1.0F - stated(index, darkness * ground(index, layers(index)).x)); }) : 0.0F;
    const float share = laid < 0.0F ? metal::mix(1.0F, metal::log(1.0F - metal::min(darkness, darkest)) / laid, record.toning) : 1.0F;
    const float bare = fold(drawn, 1.0F, [&](const uint index, const float held) {
        Hatch_layer layer = layers(index);
        const float2 under = ground(index, layer);
        const float dark = darkness * under.x;
        const float own = dark > 0.0F ? stated(index, dark) : 0.0F;
        const auto inked = [&] {
            const auto found = rows(index, layer);
            const Ruled_place place = counted(index, layer, placed(layer, found.rows.place));
            const float width = stroke_width(layer.marks, dark) * (1.0F - metal::powr(1.0F - own, share)) / own;
            const float evened = stroke_ends(layer.marks, dark) ? width : found.rows.evened(width);
            const uint field = branch(record.seed, index);
            layer.marks.width *= evened * metal::max(under.y, 0.0F) / stroke_width(layer.marks, dark);
            return held * (1.0F - (crosses(index, layer) ? stroke_coverage(layer.marks, place, dark, field) : stroke_coverage(layer.marks, place, dark, field, found.number)));
        };
        return own > 0.0F ? inked() : held;
    });
    return 1.0F - bare;
}

#endif
