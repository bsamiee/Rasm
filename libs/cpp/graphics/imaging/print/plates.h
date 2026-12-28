#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "halftones.h"
#include "inks.h"
#include "press.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PLATES]

typedef enum __attribute__((enum_extensibility(closed))) Plate_source : uint32_t {
    plate_source_color MEANING("Solved from the colors of the picture"),
    plate_source_inks MEANING("Wherever a plate solved from color prints, for an underbase or a varnish over the inks"),
    plate_source_artwork MEANING("Its channel of the artwork, for a spot varnish, a foil or a die"),
    plate_source_sheet MEANING("The whole sheet, for a flood coat")
} Plate_source;

typedef struct Plate_curve {
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone the plate begins to print at");
    float full PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone it prints solid at, 0 to leave the tones as they are");
    float lift PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Halvings of the exponent between them, above 0 for darker middle tones");
} Plate_curve;

typedef struct Print_plate {
    Print_ink ink;
    Print_screen screen;
    Print_press press MEANING("Unit this plate prints on, its film and its faults");
    uint32_t run PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Trip of the sheet through the press in which the plate prints. Inks of one trip meet wet, and dry before the next");
    Plate_source source;
    uint32_t channel PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Channel of the artwork the plate prints, four to a plane");
    uint32_t shared PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Plates solved from color that hold one number here print one separation, as a double hit does. 0 for a separation of its own");
    float neutral PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a neutral mixture this plate prints in place of the colors, 0 for a color ink");
    Plate_curve curve;
    float growth PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Growth of every shape on the plate, below 0 for an underbase held back from the edges of its colors") USUAL(-0.0005F, 0.0003F);
    packed_float2 offset MEANING("Shift of the plate from register, meters");
    float turn PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Rotation of the plate from register");
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the printed picture as a share of the plate's length");
} Print_plate;

static_assert(sizeof(Print_plate) == sizeof(Print_ink) + sizeof(Print_screen) + sizeof(Print_press) + 52U && alignof(Print_plate) == 4U);

// --- [SETTER]

typedef enum __attribute__((flag_enum)) Setter_flags : uint32_t {
    setter_flags_none = 0U,
    setter_flags_mirrored MEANING("Wrong reading, for film exposed emulsion down") = 1U << 0U,
    setter_flags_reversed MEANING("Clear where ink prints, for a negative") = 1U << 1U
} Setter_flags;

typedef struct Plate_marks {
    float distance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the marks from the trimmed edge, which keeps them out of the bleed") USUAL(0.002F, 0.006F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a crop mark, 0 for none") USUAL(0.003F, 0.01F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line of a mark") USUAL(5.0e-5F, 2.0e-4F);
    float target PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the register target in the middle of each side, 0 for none") USUAL(0.002F, 0.005F);
    float wedge PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Side of one patch of the tone wedge below the sheet, 0 for none") USUAL(0.004F, 0.008F);
    float label PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the plate's name above the sheet, 0 for none") USUAL(0.003F, 0.008F);
} Plate_marks;

typedef struct Plate_setter {
    float resolution PARAMETER(parameter_unit_one, 1.0F, 25400.0F, "Dots the setter exposes along an inch") USUAL(1200.0F, 4000.0F);
    packed_float2 trim MEANING("Width and height the sheet is cut to, meters, in the middle of the plate");
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of plate around the trimmed sheet, which holds the bleed and the marks") USUAL(0.005F, 0.02F);
    uint32_t first_column MEANING("Dot of the whole plate at the left of this image, in eights");
    uint32_t first_row;
    Setter_flags flags;
    Plate_marks marks;
} Plate_setter;

typedef struct Plate_extent {
    uint32_t columns MEANING("Dots across the plate. An image of it holds eight to a byte, the first in the highest bit");
    uint32_t rows;
} Plate_extent;

static_assert(sizeof(Plate_curve) == 12U && sizeof(Plate_marks) == 24U && sizeof(Plate_setter) == 52U && __builtin_offsetof(Plate_setter, marks) == 28U);

// --- [MARKS]

PRESET Plate_marks plate_marks_sheetfed = {.distance = 0.003F, .length = 0.005F, .width = 8.8e-5F, .target = 0.003F, .wedge = 0.005F, .label = 0.004F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Plate_extent plate_extent(const Plate_setter setter) {
    const float dots = setter.resolution / 0.0254F;
    const float columns = __builtin_ceilf((setter.trim.x + 2.0F * setter.margin) * dots);
    const float rows = __builtin_ceilf((setter.trim.y + 2.0F * setter.margin) * dots);
    const Plate_extent extent = {.columns = (uint32_t)columns, .rows = (uint32_t)rows};
    return extent;
}

#pragma clang diagnostic pop

#ifdef __METAL_VERSION__

// --- [WET_INK]

struct Wet_ink {
    uint run = 0U;
    float open = 1.0F;

    auto beneath(const device Print_plate& plate) const -> float { return plate.run == run ? 1.0F - open : 0.0F; }

    auto taken(const device Print_plate& plate) const -> float { return 1.0F - plate.press.refusal * beneath(plate); }

    auto under(const device Print_plate& plate, const float inked) const -> Wet_ink { return {plate.run, (1.0F - beneath(plate)) * (1.0F - metal::saturate(inked))}; }
};

// --- [TONES]

static inline auto curved(const Plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::powr(metal::saturate((tone - curve.onset) / (curve.full - curve.onset)), metal::exp2(-curve.lift)) : tone;
}

static inline auto spread_tone(const Print_screen screen, const float tone, const float spread) -> float {
    return metal::saturate(tone + spread * screen.ruling / meters_per_inch * dot_perimeter(tone));
}

// --- [REGISTER]

static inline auto plate_register(const device Print_plate& plate, const uint field) -> float3 {
    const float4 drawn = plate.press.misregistration > 0.0F || plate.press.skew > 0.0F ? normal_draws(int4(0), field) : float4(0.0F);
    return float3(float2(plate.offset) + plate.press.misregistration * drawn.xy, plate.turn + plate.press.skew * drawn.z);
}

static inline auto registered(const float2 point, const float3 placed, const float stretch) -> float2 { return rotation(-placed.z) * (point - placed.xy) / (1.0F + stretch); }

// --- [EXPOSURE]

static inline auto screen_bend(const metal::texture2d<float, metal::access::sample> bends, const float2 size, const float2 point) -> Screen_bend {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto bent = [&] {
        const float2 step = size / float2(texture_extent(bends));
        const auto shift = [&](const float2 offset) { return bends.sample(smooth, (point + offset) / size + 0.5F).xy; };
        const float2 across = (shift(float2(step.x, 0.0F)) - shift(float2(-step.x, 0.0F))) / (2.0F * step.x);
        const float2 down = (shift(float2(0.0F, step.y)) - shift(float2(0.0F, -step.y))) / (2.0F * step.y);
        return Screen_bend{shift(float2(0.0F)), metal::float2x2(float2(across.x, down.x), float2(across.y, down.y)), {}};
    };
    return metal::is_null_texture(bends) ? Screen_bend{float2(0.0F), metal::float2x2(0.0F), {}} : bent();
}

template <typename Fields>
static inline auto screen_rows(const Print_screen screen, const Fields stripes, const Fields waves, const float2 size, const float2 point) -> Solved_rows {
    const uint field = metal::min(screen.field, uint(screen_tile_fields) - 1U);
    return screen.layout == screen_layout_form && !metal::is_null_texture(stripes[field]) ? solved_rows(stripes[field], waves[field], point / size + 0.5F, 1.0F / size, screen.lattice.stagger)
                                                                                          : Solved_rows{};
}

template <typename Table, typename Tone>
static inline auto exposed_edge(const device Print_plate& plate,
    const Table thresholds,
    const uint index,
    const Tone tone,
    const float2 point,
    const float texel,
    const uint field,
    const Screen_bend bend,
    const float compensation) -> float {
    const Print_screen screen = plate.screen;
    const auto laid = [&](const float2 at) { return area_tone(tone(at), plate.press.depth); };
    const auto rounded = [&] {
        constexpr uint taps = 32U;
        const float4 sums = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 step = fibonacci_point(tap, taps).disc();
            const float weight = 1.0F - metal::length_squared(step);
            const float level = laid(point + step * screen.tool);
            return held + float4(level, level * step, 1.0F) * weight;
        });
        return Plate_tone{sums.x / sums.w, sums.yz / sums.w * 6.0F / screen.tool};
    };
    const Plate_tone held = screen.tool > 0.5F * texel ? rounded() : Plate_tone{laid(point), float2(0.0F)};
    const auto order = [&](const Screen_place place) { return tile_order(thresholds, index, screen, place); };
    return screened_edge(screen, order, point, held, texel, field, {bend.shift * screen.bend, bend.rates * screen.bend, bend.rows}, compensation * plate.press.spread);
}

#endif
