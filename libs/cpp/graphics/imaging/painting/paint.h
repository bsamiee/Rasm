#pragma once

#include "graphics/imaging/print/sheet_light.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/surfaces/substances.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum imaging_paint_limit : uint32_t {
    imaging_paint_limit_pigments = 8U,
    imaging_paint_limit_planes MEANING("Planes of four pigments") = 2U,
    imaging_paint_limit_scales = 14U,
    imaging_paint_limit_levels = 16U,
    imaging_paint_limit_rounds = 6U,
    imaging_paint_limit_drawings = 16U,
    imaging_paint_limit_reach MEANING("Places of strokes to each side whose strokes can cross a point") = 3U,
    imaging_paint_limit_margin MEANING("Places of strokes outside the sheet") = 1U
} imaging_paint_limit;

typedef enum imaging_paint_table : uint32_t { imaging_paint_table_side = 33U, imaging_paint_table_rounds = 24U, imaging_paint_table_columns = 4U, imaging_paint_table_rows = 10U } imaging_paint_table;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PAINT]

typedef struct SUBJECT(color) imaging_paint_pigment {
    metal_pigment body;
    float share PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Volume of its grains in a volume of the dry paint") USUAL(0.1F, 0.7F);
    float grain PARAMETER(parameter_unit_micrometer, 0.01F, 200.0F, "Diameter of its grains. Coarse ones sink into the tooth, fine ones ride with the water to the edge") USUAL(0.05F, 10.0F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 1000.0F, 12000.0F, "Weight of its grains") USUAL(1500.0F, 7000.0F);
    float staining PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share the sheet holds at once, which no water lifts again");
} imaging_paint_pigment;

typedef struct SUBJECT(color) imaging_paint_palette {
    imaging_paint_pigment pigments[imaging_paint_limit_pigments];
    uint32_t count COUNTS("pigments");
    float binder PARAMETER(parameter_unit_one, 1.0F, 2.0F, "Refractive index of what holds the grains once dry, near 1 for a chalky paint and 1.5 for oil") USUAL(1.2F, 1.55F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the dry paint") USUAL(0.15F, 0.95F);
    float body PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Pigment in a full layer of paint that covers, 0 for one that lets the sheet show as far as a color asks") USUAL(0.0F, 100.0F);
} imaging_paint_palette;

typedef struct SUBJECT(relief) imaging_paint_sheet {
    packed_float3 color COLOR("Color of the bare sheet, linear Rec.709");
    float pixel SUPPLIED("Side of a pixel on the sheet, meters");
    paper_tooth tooth MEANING("Height of the bare sheet, unless its relief is handed over in meters");
    float grain PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of that tooth on the painting");
    float sizing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its pores the size closes. A sheet with little drinks a wash, lets it bleed past its edge and dries without a rim")
        USUAL(0.6F, 1.0F);
} imaging_paint_sheet;

// --- [WATER]

typedef struct SUBJECT(pattern) imaging_paint_water {
    float viscosity PARAMETER(parameter_unit_pascal_second, 5.0e-4F, 1.0e+7F, "Viscosity of the wet paint at rest, 0.001 for water and over 1000 for paint that holds a brush mark")
        USUAL(1.0e-3F, 1.0e+4F);
    float drying PARAMETER(parameter_unit_second, 1.0F, 1.0e+8F, "Time a film 100 um deep takes to dry") USUAL(200.0F, 2000.0F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Pigment fine enough to travel that a wash gathers where it ends, over what lies in its middle, for a dark edge") USUAL(0.0F, 2.0F);
    float rim_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.01F, "Width of that edge at half its height. Under two pixels it keeps its amount over two") USUAL(1.0e-4F, 5.0e-4F);
    float spreading PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance colors spread into each other in still water") USUAL(0.0F, 5.0e-3F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the way water takes, at every size, which breaks fronts and rims") USUAL(0.2F, 0.9F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.5F, "Angle the sheet is tilted by") USUAL(0.0F, 0.6F);
    float fall PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction downhill on the sheet, from the right toward the bottom");
    uint32_t seed SEED("Draw of the ways water takes");
} imaging_paint_water;

typedef struct imaging_paint_round {
    float cell MEANING("Side of a cell of the grid, meters");
    float seconds MEANING("Time that passes in one round");
    float kept MEANING("Share of the water that may stay at most, 0 for the round that dries the sheet");
    uint32_t stride MEANING("Cells between two that exchange paint");
    uint32_t scale MEANING("Draw of the ways, one for each scale");
} imaging_paint_round;

// --- [WORK]

typedef struct SUBJECT(form) imaging_paint_wash {
    float mix PARAMETER(parameter_unit_one,
        0.0F,
        1000.0F,
        "Share of each of the palette's pigments in the paint of a drawing, or micrometers of each in a wash with neither drawing nor picture")[imaging_paint_limit_pigments];
    float strength PARAMETER(parameter_unit_one, 0.0F, 16.0F, "Factor on the pigment, 0 for clean water") USUAL(0.0F, 2.0F);
    float water PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of water laid with it. A drawing states its own, up to this") USUAL(3.0e-5F, 1.0e-3F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which that depth varies from place to place") USUAL(0.0F, 0.8F);
    float pooling PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between the deeper pools") USUAL(5.0e-3F, 0.1F);
    float ending PARAMETER(parameter_unit_one, 0.01F, 16.0F, "Change of pigment between neighbors, as a share of what they hold, at which a wash painted from a picture ends") USUAL(0.1F, 1.0F);
    float bare PARAMETER(parameter_unit_micrometer, 0.0F, 100.0F, "Pigment under which a picture leaves the sheet dry") USUAL(0.0F, 0.1F);
    float stirring PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loose pigment below that the brush stirs up again");
    float blotting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the water, and of what floats in it, taken away again");
    uint32_t seed SEED("Draw of the pools");
} imaging_paint_wash;

typedef struct SUBJECT(form) imaging_paint_brush {
    float mix PARAMETER(parameter_unit_one,
        0.0F,
        1000.0F,
        "Share of each of the palette's pigments in the paint of a brush that follows a drawing. A brush that paints a picture mixes its own for each stroke")[imaging_paint_limit_pigments];
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Width of the mark under full pressure") USUAL(5.0e-4F, 0.05F);
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of wet paint a full brush lays, 0 for a clean brush that only moves what lies there") USUAL(2.0e-5F, 1.5e-3F);
    float pigment PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Volume of pigment in that wet paint. A palette that does not cover thins it by itself where it paints a picture") USUAL(0.005F, 0.4F);
    float spending PARAMETER(parameter_unit_meter, 1.0e-4F, 100.0F, "Distance over which a full brush empties to a third. A nearly empty one catches the high tooth alone") USUAL(0.02F, 1.0F);
    float bristle PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance between bristles") USUAL(1.0e-4F, 1.0e-3F);
    float furrow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film the bristles plough into ridges") USUAL(0.1F, 0.7F);
    float bead PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Paint pushed up at the sides of the mark, over the film") USUAL(0.0F, 1.5F);
    float streaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the load differs from bristle to bristle") USUAL(0.0F, 0.6F);
    float rounding PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "How much lighter its sides press than its middle, 0 for a flat brush held flat, near 1 for a round or worn one. A drying stroke opens there first");
    float lifting PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Pressure at which the last bristle comes down. A light touch below it paints with some of them") USUAL(0.0F, 0.7F);
    packed_float2 pickup LANES("light", "full")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wet paint under it the brush takes up, 0 to 1, under the lightest touch and under full pressure");
    packed_float2 mingling LANES("light", "full")
        PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of what it took up that it lays down again in its mark, 0 to 1, under the lightest touch and under full pressure");
    float carrying PARAMETER(parameter_unit_meter, 1.0e-4F, 10.0F, "Distance over which it keeps what it took up") USUAL(2.0e-3F, 0.1F);
    float stacking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the paint below that the mark covers without mixing, 0 for a wash and 1 for stiff paint");
    float length PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Longest stroke that paints a picture, over the width") USUAL(3.0F, 8.0F);
    float spacing PARAMETER(parameter_unit_one, 0.25F, 8.0F, "Distance between strokes that paint a picture, over the width, and never under a sixth of their length") USUAL(0.6F, 1.5F);
    float tolerance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Difference in color from the picture below which a place is left alone, in Oklab. 0 covers everything") USUAL(0.0F, 0.12F);
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the hand where the picture has no form of its own");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which strokes turn along the form of the picture");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Largest turn of a stroke from that direction") USUAL(0.0F, 0.6F);
    packed_float3 variation LANES("lightness", "chroma", "hue")
        PARAMETER(parameter_unit_one, 0.0F, 6.2832F, "Largest change of lightness, of chroma as a share and of hue in radians from stroke to stroke");
    uint32_t refill PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Strokes painted before the brush is loaded again") USUAL(1.0F, 8.0F);
    float dirt PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last stroke's color still in the brush when it starts the next one");
    uint32_t seed SEED("Draw of the hand");
} imaging_paint_brush;

typedef enum __attribute__((enum_extensibility(closed))) imaging_paint_step_kind : uint32_t {
    imaging_paint_step_kind_wash MEANING("Water, with or without pigment. Clean water is a drop, stirring and blotting lift paint"),
    imaging_paint_step_kind_brush MEANING("Marks of a loaded brush"),
    imaging_paint_step_kind_glaze MEANING("The dry painting becomes the ground of the layers after it, out of reach of their water")
} imaging_paint_step_kind;

typedef struct SUBJECT(form) imaging_paint_step {
    imaging_paint_step_kind kind;
    uint32_t drawing PARAMETER(parameter_unit_one, 0, imaging_paint_limit_drawings, "Drawn stroke it follows, counted from 1. 0 follows the picture, or covers the sheet where there is none");
    float seconds PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time the paint then runs before the next step. Past the time it takes to dry, it is dry. A glaze is dry already");
    imaging_paint_wash wash;
    imaging_paint_brush brush;
} imaging_paint_step;

typedef struct imaging_paint_view {
    Sheet_light light MEANING("Lamp over the finished sheet");
    float pixel;
    float binder;
    float roughness;
} imaging_paint_view;

typedef enum __attribute__((enum_extensibility(open))) imaging_paint_role : uint32_t {
    imaging_paint_role_shown MEANING("The finished picture, premultiplied linear Rec.709"),
    imaging_paint_role_surface MEANING("Height of the paint in meters, its slope to the right and down, and roughness"),
    imaging_paint_role_painting
    MEANING("The painting after the last step, for a caller who paints on. Planes of floating pigment, of settled pigment, then height, water and wet share, in micrometers"),
    imaging_paint_role_ground MEANING("What is dry below it, as reflectance in eight bands on two planes"),
    imaging_paint_role_painted_before MEANING("A painting to go on from"),
    imaging_paint_role_ground_before,
    imaging_paint_role_picture MEANING("Picture to paint from, premultiplied linear Rec.709"),
    imaging_paint_role_relief MEANING("Height of the bare sheet over the painting in meters, as a formed sheet or a print gives it, or the prepared picture its tooth repeats"),
    imaging_paint_role_regions MEANING("A number for each region. Paint stays inside its own"),
    imaging_paint_role_form MEANING("Direction of form as a structure tensor, for strokes that turn along another form than that of the picture"),
    imaging_paint_role_air MEANING("Air over the wet sheet, meters per second to the right and down"),
    imaging_paint_role_mixtures MEANING("Films of pigment for each color of the picture"),
    imaging_paint_role_drawings
    MEANING("First of the drawn strokes. Each takes two roles: what it leaves (micrometers of pigment, micrometers of water, load, coverage), then its contact (meters along, "
            "place across from -1 to 1, pressure, heading in radians)")
} imaging_paint_role;

static_assert(sizeof(imaging_paint_pigment) == sizeof(metal_pigment) + 16U && sizeof(imaging_paint_palette) == 8U * sizeof(imaging_paint_pigment) + 16U && alignof(imaging_paint_palette) == 4U);
static_assert(sizeof(imaging_paint_sheet) == 24U + sizeof(paper_tooth) && sizeof(imaging_paint_water) == 36U && sizeof(imaging_paint_round) == 20U && sizeof(imaging_paint_wash) == 68U
              && sizeof(imaging_paint_brush) == 144U);
static_assert(sizeof(imaging_paint_step) == 12U + sizeof(imaging_paint_wash) + sizeof(imaging_paint_brush) && alignof(imaging_paint_step) == 4U);
static_assert(imaging_paint_role_drawings + 2U * imaging_paint_limit_drawings <= 64U);

#ifdef __METAL_VERSION__

// --- [STATE]

struct Paint_film {
    metal::array<float4, imaging_paint_limit_planes> planes;

    template <typename Plane>
    static auto of(const uint count, const Plane plane) -> Paint_film {
        return fold(Steps<imaging_paint_limit_planes>(count), Paint_film{}, [&](const uint index, Paint_film held) {
            held.planes[index] = plane(index);
            return held;
        });
    }

    template <typename Curve>
    auto mapped(const Curve curve) const -> Paint_film {
        return {{{curve(0U, planes[0]), curve(1U, planes[1])}}};
    }

    auto total() const -> float { return metal::dot(planes[0] + planes[1], float4(1.0F)); }

    friend auto operator+(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] + b.planes[0], a.planes[1] + b.planes[1]}}}; }

    friend auto operator-(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] - b.planes[0], a.planes[1] - b.planes[1]}}}; }

    friend auto operator*(const Paint_film a, const Paint_film b) -> Paint_film { return {{{a.planes[0] * b.planes[0], a.planes[1] * b.planes[1]}}}; }

    friend auto operator*(const Paint_film a, const float amount) -> Paint_film { return {{{a.planes[0] * amount, a.planes[1] * amount}}}; }
};

struct Painted {
    Paint_film floating;
    Paint_film settled;
    float height;
    float water;
    float wet;
};

struct Paints {
    metal::texture2d<float, metal::access::read> table;
    uint planes;

    auto lanes(const uint column) const -> Paint_film {
        return Paint_film::of(planes, [&](const uint plane) { return table.read(uint2(column, imaging_paint_limit_pigments + plane)); });
    }

    auto sinking() const -> Paint_film { return lanes(0U); }

    auto loose() const -> Paint_film { return lanes(1U); }

    auto unit() const -> Paint_film { return lanes(3U); }

    auto depth(const Paint_film amounts) const -> float { return (amounts * lanes(2U)).total(); }

    auto film(const Paint_film amounts) const -> Pigment {
        return fold(Steps<imaging_paint_limit_pigments>(4U * planes), Pigment{0.0F, 0.0F}, [&](const uint index, const Pigment held) {
            const float amount = amounts.planes[index / 4U][index % 4U];
            const auto added = [&] {
                const auto band = [&](const uint column) { return table.read(uint2(column, index)); };
                return held + Pigment{{band(0U), band(1U)}, {band(2U), band(3U)}} * amount;
            };
            return amount > 0.0F ? added() : held;
        });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANES]

template <typename Texture>
static inline auto paint_planes(const Texture painting) -> uint {
    return (painting.get_array_size() - 1U) / 2U;
}

static inline auto painted_at(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at) -> Painted {
    const uint planes = paint_planes(painting);
    const float4 sheet = painting.read(at, 2U * planes);
    return {
        Paint_film::of(planes, [&](const uint plane) { return painting.read(at, plane); }),
        Paint_film::of(planes, [&](const uint plane) { return painting.read(at, planes + plane); }),
        sheet.x,
        sheet.y,
        sheet.z
    };
}

static inline auto write_painted(const metal::texture2d_array<float, metal::access::write> output, const Painted paint, const uint2 at) -> void {
    const uint planes = paint_planes(output);
    each(Steps<imaging_paint_limit_planes>(planes), [&](const uint plane) {
        output.write(paint.floating.planes[plane], at, plane);
        output.write(paint.settled.planes[plane], at, planes + plane);
    });
    output.write(float4(paint.height, paint.water, paint.wet, 0.0F), at, 2U * planes);
}

static inline auto paint_ground(const metal::texture2d_array<float, metal::access::read> ground, const uint2 at) -> Band_spectrum { return {ground.read(at, 0U), ground.read(at, 1U)}; }

// --- [COLOR]

static inline auto paint_color(const Paints paints, const Paint_film amounts, const Band_spectrum ground, const float binder) -> float3 {
    return paints.film(amounts).over(ground).mapped([&](const float4 within) { return saunderson_external(within, binder); }).color();
}

template <typename Mixtures>
static inline auto paint_matching(const Mixtures mixtures, const float3 color, const uint planes) -> Paint_film {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(imaging_paint_table_side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(imaging_paint_table_side - 2U)));
    return Paint_film::of(planes, [&](const uint plane) {
        return tetrahedral(at - float3(low), [&](const uint3 step) { return mixtures.read(uint2(low.x + step.x + imaging_paint_table_side * (low.y + step.y), low.z + step.z), plane); });
    });
}

// --- [TOOTH]

static inline auto paint_prominence(const metal::texture2d_array<float, metal::access::read> painting, const uint2 at, const float pixel) -> float {
    constexpr float surroundings = 1.0e-3F;
    constexpr uint taps = 8U;
    const uint sheet = painting.get_array_size() - 1U;
    const int2 farthest = int2(texture_extent(painting)) - 1;
    const float reach = metal::max(surroundings / pixel, 1.0F);
    const float around = fold(Steps<taps>(), 0.0F, [&](const uint tap, const float held) {
        const int2 place = metal::clamp(int2(at) + int2(metal::rint(reach * fibonacci_point(tap, taps).disc())), int2(0), farthest);
        return held + painting.read(uint2(place), sheet).x / float(taps);
    });
    return painting.read(at, sheet).x - around;
}

static inline auto paint_column(const float prominence, const float water) -> float {
    const float around = water + metal::abs(prominence);
    return 1.0F - safe_div(prominence * water, around * around);
}

static inline auto paint_contact(const float prominence, const float reach) -> float {
    const float softness = 5.0F + 0.25F * reach;
    return metal::smoothstep(-softness, softness, prominence + reach);
}

#else

typedef struct SUBJECT(form) imaging_paint_work {
    imaging_paint_palette palette;
    imaging_paint_sheet sheet;
    imaging_paint_water water;
    Sheet_light light MEANING("Lamp over the finished sheet, all ambient for its color alone");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Deepest water still on a painting it goes on from");
    uint32_t labeled MEANING("1 where the picture of regions holds integers, 0 where it holds numbers");
    const imaging_paint_step* _Nullable steps MEANING("What is done to the sheet, in order");
    uint32_t step_count;
} imaging_paint_work;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t imaging_paint_plan(
    const imaging_paint_work* _Nonnull work, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif
