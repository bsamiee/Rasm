#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/folding.h"
#include "sheet_light.h"
#include "tearing.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum Paper_limit { paper_limit_folds = 64U, paper_limit_curls = 8U, paper_limit_waves = 16U, paper_limit_marks = 32U } Paper_limit;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MARKS]

typedef struct SUBJECT(age) Paper_marks {
    Scattered_marks scattered;
    float height PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height a mark stands over the sheet, below 0 for a dent") USUAL(0.0F, 1.0e-3F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning inside a mark") USUAL(0.0F, 3.0F);
    float charring PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Dark matter in it, as its absorption over the scattering of the sheet") USUAL(0.0F, 0.5F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the line where it dried") USUAL(0.0F, 2.0F);
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of that line") USUAL(2.0e-4F, 1.0e-3F);
    float water PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Water or paste still in it, which clears the sheet. Below 0 air, which keeps out that of the marks before it");
    float carrying PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance it carried ink that dissolves, along the direction of the marks") USUAL(0.0F, 0.02F);
} Paper_marks;

ROWS(Paper_marks);

// --- [STOCK]

typedef struct SUBJECT(color) Paper_stock {
    metal_sampled_spectrum reflectance MEANING("Reflectance of a thick stack of the bare sheet");
    packed_float3 dye PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Optical density of the stock's own dye, 0 for the sheet as measured") LANES("red", "green", "blue");
    float weight PARAMETER(parameter_unit_kilogram_per_square_meter, 0.001F, 2.0F, "Weight of a square meter of the sheet") USUAL(0.04F, 0.35F);
    float density PARAMETER(parameter_unit_kilogram_per_cubic_meter, 100.0F, 1600.0F, "Weight of a cubic meter of it, which with the weight gives the caliper") USUAL(500.0F, 1200.0F);
    float scattering PARAMETER(parameter_unit_square_meter_per_kilogram, 1.0F, 200.0F, "Light its fibers and fillers turn back, as ISO 9416 measures it") USUAL(20.0F, 80.0F);
    float spread PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0e-5F, 1.5e-4F);
    float grain PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the machine laid the fibers in, which rips and waves follow");
    paper_tooth tooth MEANING("Height of the bare face, laid along the grain. A picture handed over without a repeat is that height in meters over the whole sheet");
    float fiber PARAMETER(parameter_unit_meter, 1.0e-6F, 0.01F, "Length by which fibers stand out of a torn edge or a worn fold") USUAL(5.0e-5F, 3.0e-4F);
    float formation PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of the weight from the clumping of fibers, seen against light");
    float formation_size PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Size of one clump");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Roundness of the ridges a crushed sheet keeps, 0 for a stock that creases sharp") USUAL(0.1F, 1.0F);
    float crossing PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Distance from a crossing of two folds within which both lose more of their print") USUAL(0.002F, 0.006F);
    Paper_marks flecks MEANING("Dark fibers and shives of the pulp");
} Paper_stock;

// --- [ROWS]

typedef struct SUBJECT(form) Paper_curl {
    packed_float2 from PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Line the sheet bends at, from the sheet's center. What lies to its left turns up") LANES("across", "down");
    packed_float2 to PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "End of that line") LANES("across", "down");
    packed_float2 radius PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the bend at either end of that line. Two values turn a corner up as a cone") LANES("from", "to");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle the sheet turns through, under a quarter turn a lifted corner and a half turn a flap lying back up") USUAL(0.1F, 3.1415927F);
} Paper_curl;

ROWS(Paper_curl);

typedef struct SUBJECT(form) Paper_waves {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height, the height of one wrinkle, or half the depth of a flute") USUAL(0.0F, 2.0e-3F);
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between waves");
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a wave, 0 for flutes that run evenly across the sheet");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the waves run in, from the grain of the stock");
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "0 for swells, larger for narrow wrinkles with flat sheet between them");
} Paper_waves;

ROWS(Paper_waves);

// --- [PRESSING]

typedef struct SUBJECT(relief) Paper_plate_mark {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the plate from the sheet's center") LANES("across", "down");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of the plate, 0 for none") LANES("width", "height");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the plate on the sheet");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth to which the plate pressed the damp sheet") USUAL(1.0e-4F, 5.0e-4F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius the corners of the plate were filed to") USUAL(5.0e-4F, 4.0e-3F);
    float bevel PARAMETER(parameter_unit_meter, 1.0e-5F, 0.02F, "Width of the slope its beveled edge leaves") USUAL(5.0e-4F, 2.5e-3F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth it pressed flat");
} Paper_plate_mark;

typedef struct SUBJECT(age) Paper_rubbing {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the tracks of a baren, spoon or bone folder, 0 for none") USUAL(1.0e-3F, 4.0e-3F);
    float swing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Radius of the arcs the hand rubbed in") USUAL(0.02F, 0.08F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth of a track") USUAL(0.0F, 4.0e-5F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth a track pressed flat, which leaves it glossy");
} Paper_rubbing;

// --- [LOSS]

typedef struct SUBJECT(age) Paper_burn {
    packed_float4 sides PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth burned away from each edge") LANES("left", "top", "right", "bottom");
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of a hole burned through, from the sheet's center") LANES("across", "down");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean radius of that hole, 0 for none");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between tongues of the flame");
    float charring PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Char at the front, as its absorption over the scattering of the sheet") USUAL(0.5F, 4.0F);
    float char_reach PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance behind the front over which char falls to a third") USUAL(4.0e-4F, 3.0e-3F);
    float tar PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Tar at the front, in the same measure for blue light") USUAL(1.0F, 4.0F);
    float tar_reach PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Distance over which tar falls to a third") USUAL(8.0e-4F, 5.0e-3F);
    float plateau PARAMETER(parameter_unit_one, 0.0F, 5.0F, "Tar in the even yellow band behind it") USUAL(0.05F, 0.5F);
    float plateau_reach PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance from the front to where that band ends in a toothed line") USUAL(0.003F, 0.015F);
    float tooth PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Length of the teeth of that line, which follow the fibers") USUAL(6.0e-4F, 2.0e-3F);
    float flake PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between the splits that part the char into flakes, 0 for none") USUAL(0.004F, 0.02F);
    float flake_lift PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height to which the edges of a flake curl") USUAL(0.0F, 1.5e-3F);
} Paper_burn;

typedef struct SUBJECT(age) Paper_age {
    packed_float3 color COLOR("Color white paper takes after one unit of browning");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid");
    float edge PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, where air and light reach first");
    float edge_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance over which that fades");
    float crease PARAMETER(parameter_unit_one, 0.0F, 40.0F, "Browning gathered in the broken face of folds, 0 for fresh ones, which are paler than the sheet") USUAL(0.0F, 10.0F);
    float grime PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Dirt gathered there, as its absorption over the scattering of the sheet") USUAL(0.0F, 0.3F);
} Paper_age;

typedef struct SUBJECT(form) Paper_punches {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of a filing hole, 0 for none");
    float spacing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Distance between holes down the left edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the holes from the left edge");
    uint32_t count PARAMETER(parameter_unit_one, 0, 64, "Holes down that edge");
} Paper_punches;

// --- [SHEET]

typedef struct SUBJECT(relief) Paper_sheet {
    packed_float2 size PARAMETER(parameter_unit_meter, 1.0e-4F, 100.0F, "Width and height of the whole sheet") LANES("width", "height");
    uint32_t fold_count SUPPLIED("Rows of Sheet_crease that follow this record in the same buffer, in the order of folding");
    uint32_t curl_count SUPPLIED("Rows of Paper_curl after them");
    uint32_t rip_count SUPPLIED("Rows of Paper_rip after them");
    uint32_t point_count SUPPLIED("Rows of Rip_point after them");
    uint32_t fastener_count SUPPLIED("Rows of Paper_fastener after them");
    uint32_t wave_count SUPPLIED("Rows of Paper_waves after them");
    uint32_t mark_count SUPPLIED("Rows of Paper_marks after them, in the order they came to the sheet");
    metal_seed_parameters seed MEANING("Draw of fibers, spots, drops and torn edges. Folds, rips and fasteners stay where they were made");
    float contact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that returns through the sheet from what lies behind it, 1 pasted down or on a pile, 0 hanging free");
    float duplex PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink printed on the back too, the same print turned over");
    Sheet_crushing crushing;
    Paper_plate_mark plate_mark;
    Paper_rubbing rubbing;
    Paper_tear tear;
    Paper_burn burn;
    Paper_age age;
    Paper_punches punches;
    Sheet_light light;
} Paper_sheet;

typedef struct Whole_sheet {
    Paper_sheet paper;
    Sheet_crease_rows folds MEANING("Creases in the order of folding");
    Paper_curl_rows curls;
    Paper_rip_rows rips;
    Rip_point_rows points MEANING("Points of the drawn rips");
    Paper_fastener_rows fasteners;
    Paper_waves_rows waves MEANING("Swells, wrinkles, cockle and flutes");
    Paper_marks_rows marks MEANING("Stains, drops, runs, pleats, ridges, bubbles and specks, in the order they came to the sheet");
} Whole_sheet;

typedef struct SUBJECT(relief) Imaging_sheet_light {
    Sheet_light light;
    float texel_size PARAMETER(parameter_unit_meter, 1.0e-7F, 0.1F, "Width of sheet one pixel shows");
    float highest PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Height of the tallest flap or fold over the sheet around it, for which shadows are sought. 0 for none");
} Imaging_sheet_light;

typedef enum Sheet_scatter_constant { sheet_scatter_constant_down MEANING("1 to average down the sheet, 0 across it") } Sheet_scatter_constant;

static_assert(sizeof(Paper_marks) == 88U && sizeof(Paper_stock) == 268U && alignof(Paper_stock) == 4U);
static_assert(sizeof(Paper_curl) == 28U && sizeof(Paper_waves) == 20U && sizeof(Paper_plate_mark) == 36U && sizeof(Paper_rubbing) == 16U);
static_assert(sizeof(Paper_burn) == 68U && sizeof(Paper_age) == 32U && sizeof(Paper_punches) == 16U);
static_assert(sizeof(Paper_sheet) == 312U && alignof(Paper_sheet) == 4U && sizeof(Imaging_sheet_light) == 36U);

#ifdef __METAL_VERSION__

// --- [ROWS]

struct Paper_rows {
    const device Paper_sheet* sheet;

    auto folds() const -> const device Sheet_crease* { return reinterpret_cast<const device Sheet_crease*>(sheet + 1); }

    auto curls() const -> const device Paper_curl* { return reinterpret_cast<const device Paper_curl*>(folds() + sheet->fold_count); }

    auto rips() const -> const device Paper_rip* { return reinterpret_cast<const device Paper_rip*>(curls() + sheet->curl_count); }

    auto points() const -> const device Rip_point* { return reinterpret_cast<const device Rip_point*>(rips() + sheet->rip_count); }

    auto fasteners() const -> const device Paper_fastener* { return reinterpret_cast<const device Paper_fastener*>(points() + sheet->point_count); }

    auto waves() const -> const device Paper_waves* { return reinterpret_cast<const device Paper_waves*>(fasteners() + sheet->fastener_count); }

    auto marks() const -> const device Paper_marks* { return reinterpret_cast<const device Paper_marks*>(waves() + sheet->wave_count); }
};

// --- [LIGHT]

struct Paper_body {
    Band_spectrum absorption;
    Band_spectrum scattering;

    auto stained(const Band_spectrum ratio, const float dose) const -> Paper_body { return {absorption + scattering * ratio * dose, scattering}; }

    auto thinned(const float share) const -> Paper_body { return {absorption * share, scattering * share}; }

    auto reflected(const Band_spectrum ground) const -> Band_spectrum {
        return {kubelka_munk_reflectance(absorption.shorter, scattering.shorter, ground.shorter), kubelka_munk_reflectance(absorption.longer, scattering.longer, ground.longer)};
    }

    auto passed() const -> Band_spectrum {
        return absorption.mapped(scattering, [](const float4 absorbed, const float4 turned) { return kubelka_munk_transmittance(absorbed, turned); });
    }
};

// --- [FORM]

struct Sheet_cut {
    float inside MEANING("Distance into the sheet from its nearest edge, below 0 where it is gone");
    float bare;
    float left MEANING("Share of the sheet's weight left where it split");
    float height;
    float2 slope;
    float front MEANING("Distance behind the front of a burn, infinite without one");
    float along MEANING("Distance along that front");
    float2 heading MEANING("Direction in which that grows");
};

struct Sheet_relief {
    float height;
    float2 slope;

    friend auto operator+(const Sheet_relief a, const Sheet_relief b) -> Sheet_relief { return {a.height + b.height, a.slope + b.slope}; }
};

struct Marked_sheet {
    Sheet_relief relief;
    float browning;
    float charred;
    float water;
};

struct Curled_place {
    float2 point MEANING("Place on the sheet laid flat");
    float height;
    float2 slope;
    float2 heading;
    float stretch MEANING("Rate at which that place moves with the pixel along the heading, below 0 on a flap that came back");
    float face MEANING("1 for the front and -1 for the back, 0 past the bend where nothing lies");
};

struct Sheet_form {
    float height;
    float2 slope;
    float inside;
    float2 shift;
    float bare;
    float left;
    float browning;
    float tar;
    float charred;
    float water;
    float face;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STOCK]

template <typename Stock>
static inline auto caliper(const Stock& stock) -> float {
    return stock.weight / stock.density;
}

template <typename Stock>
static inline auto sheet_body(const Stock& stock) -> Paper_body {
    const Band_spectrum stack = Band_spectrum::sampled(stock.reflectance) * Band_spectrum::reflecting(metal::exp10(-float3(stock.dye)));
    const Band_spectrum scattering(stock.scattering * stock.weight);
    return {stack.mapped([](const float4 seen) { return kubelka_munk_ratio(metal::clamp(seen, 0.0F, 1.0F)); }) * scattering, scattering};
}

static inline auto tooth_of(const Paper_stock stock, const metal::texture2d<float> heights, const float2 point, const float texel, const metal_seed_parameters draw) -> Paper_relief {
    const metal::float2x2 along = rotation(-stock.grain);
    const auto own = with<&paper_tooth::seed>(stock.tooth, stock.tooth.seed + as_type<uint>(draw.seed) + draw.draw + draw.stream);
    const Paper_relief laid = own(along * point, along * texel, heights);
    return {laid.seen.pulled_back(along), laid.whole.pulled_back(along)};
}

// --- [WAVES]

static inline auto swell(const float2 point, const float2 size, const float angle, const uint field) -> Dual<2> {
    const metal::float2x2 frame = rotation(-angle);
    const float4 noise = gradient_noise<float4>(float2(frame * point / size), field);
    return {noise.w, metal::transpose(frame) * (noise.xy / size)};
}

static inline auto waved(const Paper_waves waves, const float grain, const float2 point, const uint field) -> Sheet_relief {
    const float angle = grain + waves.angle;
    const auto fluted = [&]() -> Sheet_relief {
        const float2 across = float2(-metal::sin(angle), metal::cos(angle));
        const float rate = math_tau / waves.width;
        const float2 turn = bearing(metal::dot(point, across) * rate);
        return {waves.height * turn.x, -waves.height * rate * turn.y * across};
    };
    const auto drawn = [&]() -> Sheet_relief {
        const Dual<2> swelling = swell(point, float2(waves.length, waves.width), angle, field);
        const auto wrinkle = [&] {
            const Dual<2> crest = exp(-(swelling * swelling) * Dual<2>(waves.sharpness * waves.sharpness));
            const Dual<2> envelope = saturate(swell(point, float2(waves.length), 0.0F, branch(field, 1U)) - Dual<2>(0.25F));
            return crest * envelope;
        };
        const Dual<2> level = waves.sharpness > 0.0F ? wrinkle() : swelling;
        return {level.value * waves.height, level.slope * waves.height};
    };
    return waves.height <= 0.0F ? Sheet_relief{0.0F, float2(0.0F)} : waves.length > 0.0F ? drawn() : fluted();
}

// --- [PRESSING]

static inline auto plate_marked(const Paper_plate_mark mark, const float2 point) -> float4 {
    const auto pressed = [&] {
        const metal::float2x2 frame = rotation(-mark.turn);
        const auto place = Dual_vector<2, 2>::variables(frame * (point - float2(mark.center)));
        const Dual<2> distance = rounded_box(0.5F * float2(mark.size), mark.corner)(place[0], place[1]).distance;
        const Dual<2> down = smoothstep(0.0F, 1.0F, -distance / Dual<2>(mark.bevel));
        const float bulge = distance.value > 0.0F ? 0.12F * mark.depth * metal::exp(-distance.value / mark.bevel) : 0.0F;
        const float2 slope = -mark.depth * down.slope - bulge / mark.bevel * distance.slope;
        return float4(bulge - mark.depth * down.value, metal::transpose(frame) * slope, 1.0F - mark.flattening * down.value);
    };
    return mark.size[0] > 0.0F && mark.depth > 0.0F ? pressed() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

static inline auto rubbed(const Paper_rubbing rubbing, const float2 point, const float texel, const uint field) -> float4 {
    const auto tracked = [&] {
        const float2 at = point / rubbing.swing;
        const int2 home = int2(metal::floor(at));
        const float4 nearest = fold(Steps<9U>(), float4(0.0F, 0.0F, INFINITY, 0.0F), [&](const uint index, const float4 held) {
            const int2 owner = home + int2(int(index % 3U), int(index / 3U)) - 1;
            const float2 offset = at - float2(owner) - unit_draws(owner, field).xy;
            const float squared = metal::length_squared(offset);
            return squared < held.z ? float4(offset, squared, 0.0F) : held;
        });
        const float distance = metal::sqrt(nearest.z) * rubbing.swing;
        const float rate = math_tau / rubbing.pitch;
        const float seen = frequency_clamp(texel / rubbing.pitch);
        const float2 turn = bearing(distance * rate) * seen;
        return float4(-0.5F * rubbing.depth * (1.0F + turn.x), 0.5F * rubbing.depth * rate * turn.y * safe_normalize(nearest.xy), 1.0F - rubbing.flattening * (0.5F + 0.5F * turn.x));
    };
    return rubbing.pitch > 0.0F ? tracked() : float4(0.0F, 0.0F, 0.0F, 1.0F);
}

// --- [LOSS]

static inline auto edge_depths(const float2 size, const float2 point) -> float4 { return float4(point + 0.5F * size, 0.5F * size - point); }

static inline auto stained(const Paper_marks marks, const float2 point, const float texel, const uint field, const Marked_sheet held) -> Marked_sheet {
    const Mark_cover found = scattered(marks.scattered, point, texel, field, marks.rim_width);
    const float water = marks.water * found.covered;
    return {
        held.relief + Sheet_relief{marks.height * found.level, marks.height * found.slope},
        held.browning + marks.browning * found.covered + marks.rim * found.rim,
        held.charred + marks.charring * found.covered,
        water < 0.0F ? held.water * (1.0F + water) : metal::max(held.water, water)
    };
}

static inline auto carried_away(const Paper_rows rows, const float2 point, const float texel, const uint field) -> float3 {
    return fold(Steps<paper_limit_marks>(rows.sheet->mark_count), float3(0.0F), [&](const uint index, const float3 held) {
        const Paper_marks marks = rows.marks()[index];
        const auto washed = [&] { return float3(marks.carrying * bearing(marks.scattered.angle), scattered(marks.scattered, point, texel, branch(field, index)).covered); };
        const float3 found = marks.carrying > 0.0F ? washed() : float3(0.0F);
        return found.z > held.z ? found : held;
    });
}

template <typename Paths>
[[gnu::always_inline]] static inline auto sheet_cut(
    const Paper_rows rows, const Paths paths, const float2 grain, const float2 point, const float fibers, const float strands, const float fiber, const float texel, const uint field) -> Sheet_cut {
    const device Paper_sheet& sheet = *rows.sheet;
    const float fray = fiber * (fibers + strands);
    const float4 sides = edge_depths(float2(sheet.size), point);

    const float4 torn(sheet.tear.sides);
    const auto ragged = [&]() -> Sheet_cut {
        const float4 depths = sides - ragged_depths(torn, point, sheet.tear.wander, texel, branch(field, 0U));
        const float4 cores = ragged_depths(metal::select(float4(0.0F), float4(2.0F * sheet.tear.core), torn > 0.0F), point, 0.3F * sheet.tear.wander, texel, branch(field, 1U));
        const float4 frayed = metal::select(float4(0.0F), float4(fray), torn > 0.0F);
        const float printed = least(depths - cores - frayed);
        const float edge = least(depths - 0.5F * frayed);
        return {
            edge,
            shape_coverage(printed, texel),
            printed < 0.0F ? metal::mix(0.35F, 1.0F, metal::saturate(safe_div(edge, edge - printed, 1.0F))) : 1.0F,
            0.0F,
            float2(0.0F),
            INFINITY,
            0.0F,
            float2(0.0F)
        };
    };
    const Sheet_cut trimmed = metal::any(torn > 0.0F) ? ragged() : Sheet_cut{least(sides), 0.0F, 1.0F, 0.0F, float2(0.0F), INFINITY, 0.0F, float2(0.0F)};

    const float fastened_by = fold(Steps<tearing_limit_fasteners>(sheet.rip_count > 0U ? sheet.fastener_count : 0U), INFINITY, [&](const uint index, const float held) {
        const Paper_fastener fastener = rows.fasteners()[index];
        return metal::min(held, fastener_distance(fastener, point));
    });
    const Sheet_cut ripped_apart = fold(Steps<tearing_limit_rips>(sheet.rip_count), trimmed, [&](const uint index, const Sheet_cut held) -> Sheet_cut {
        const Paper_rip rip = rows.rips()[index];
        const Rip_place place = ripped(rip, index, paths, point, grain, 0.5F * fray, texel, branch(field, 8U + index));
        const float kept = rip.action == rip_action_removed ? metal::max(place.inside, 2.0F * rip.core - fastened_by + fray) : place.inside;
        const float reach = metal::max(4.0F * rip.core, 8.0F * texel);
        const float lifted = place.inside > 0.0F ? place.lift * metal::exp(-place.inside / reach) : 0.0F;
        return {
            metal::min(held.inside, kept),
            metal::max(held.bare, kept > place.inside ? 0.0F : place.bare),
            metal::min(held.left, place.left),
            held.height + lifted,
            held.slope - lifted / reach * place.toward,
            held.front,
            held.along,
            held.heading
        };
    });

    const float gaps = float(metal::max(sheet.punches.count, 1U) - 1U);
    const float row = metal::clamp(metal::rint(point.y / sheet.punches.spacing + 0.5F * gaps), 0.0F, gaps) - 0.5F * gaps;
    const float punched = sheet.punches.radius > 0.0F ? metal::distance(float2(sides.x, point.y), float2(sheet.punches.inset, row * sheet.punches.spacing)) - sheet.punches.radius : INFINITY;

    const float4 fire(sheet.burn.sides);
    const bool holed = sheet.burn.radius > 0.0F;
    const auto burning = [&] {
        const float2 around = point - float2(sheet.burn.center);
        const float wander = sheet.burn.wander;
        const float4 tongues = ragged_depths(fire, point, wander, texel, branch(field, 2U));
        const float4 fronts = metal::select(float4(INFINITY), sides - tongues, fire > 0.0F);
        const float hole = holed ? metal::length(around) - sheet.burn.radius * (1.0F + 0.22F * roughened(point, wander, texel, branch(field, 3U), 1.15F)) : INFINITY;
        const float front = least(fronts);
        const float2 side = front == fronts.x || front == fronts.z ? float2(0.0F, 1.0F) : float2(1.0F, 0.0F);
        const bool round = hole < front;
        const float along = round ? sheet.burn.radius * metal::precise::atan2(around.y, around.x) : metal::dot(point, side);
        return with<&Sheet_cut::inside, &Sheet_cut::front, &Sheet_cut::along, &Sheet_cut::heading>(ripped_apart,
            metal::min3(ripped_apart.inside, punched, metal::min(front, hole) + 0.4F * fray),
            metal::min(front, hole) + 0.4F * fray,
            along,
            round ? safe_normalize(float2(-around.y, around.x)) : side);
    };
    return holed || metal::any(fire > 0.0F) ? burning() : with<&Sheet_cut::inside>(ripped_apart, metal::min(ripped_apart.inside, punched));
}

// --- [CURLS]

template <typename Reached>
[[gnu::always_inline]] static inline auto curled(const Paper_rows rows, const float2 point, const Reached reached) -> Curled_place {
    const auto bent = [&](const uint index, const Curled_place held) -> Curled_place {
        const Paper_curl curl = rows.curls()[index];
        const float2 from(curl.from);
        const float2 span = float2(curl.to) - from;
        const float extent = metal::length(span);
        const float2 along = span / extent;
        const float2 outward(along.y, -along.x);
        const float2 offset = point - from;
        const float past = metal::dot(offset, outward);
        const float radius = metal::max(metal::mix(curl.radius[0], curl.radius[1], metal::saturate(metal::dot(offset, along) / extent)), FLT_EPSILON);
        const float2 end = bearing(curl.turn);
        const float arc = radius * curl.turn;
        const float ratio = past / radius;
        constexpr float steepest = 8.0F;

        const auto flap = [&] {
            const float beyond = (past - radius * end.y) / end.x;
            const float run = arc + beyond;
            return Curled_place{
                point + (run - past) * outward, radius * (1.0F - end.x) + beyond * end.y, metal::clamp(end.y / end.x, -steepest, steepest) * outward, outward, 1.0F / end.x, metal::sign(end.x)
            };
        };
        const auto rolled = [&](const float side) {
            const float rise = metal::sqrt(metal::max(1.0F - ratio * ratio, 0.0F));
            const float run = side > 0.0F ? radius * metal::asin(ratio) : radius * (M_PI_F - metal::asin(ratio));
            const float steep = metal::min(ratio / metal::max(rise, FLT_EPSILON), steepest);
            return Curled_place{point + (run - past) * outward, radius * (1.0F - side * rise), side * steep * outward, outward, side / metal::max(rise, 1.0F / steepest), side};
        };
        const bool returns = curl.turn > M_PI_2_F;
        const float turned = radius * (returns ? 1.0F : end.y);
        const bool over = returns && past <= radius;
        const Curled_place upper = over ? past > radius * end.y ? rolled(-1.0F) : flap() : held;
        const Curled_place lower = past <= 0.0F ? held : past <= turned ? rolled(1.0F) : returns ? with<&Curled_place::face>(held, 0.0F) : flap();
        return over && reached(upper.point) ? upper : lower;
    };
    return fold(Steps<paper_limit_curls>(rows.sheet->curl_count), Curled_place{point, 0.0F, float2(0.0F), float2(1.0F, 0.0F), 1.0F, 1.0F}, bent);
}

// --- [FORM]

template <typename Paths>
[[gnu::always_inline]] static inline auto sheet_form(const Paper_rows rows, const Paths paths, const thread Paper_stock& stock, const float2 pixel, const float texel) -> Sheet_form {
    const device Paper_sheet& sheet = *rows.sheet;
    const uint field = seeded(sheet.seed);
    const float fiber = stock.fiber;
    const float2 grain = bearing(stock.grain);
    const auto fibers_at = [&](const float2 point) { return gradient_noise(branch(field, 0U))(point / fiber, texel / fiber).value; };
    const auto strands_at = [&](const float2 point) { return roughened(point, 12.0F * fiber, texel, branch(field, 1U)); };
    const auto cut_at = [&](const float2 point) { return sheet_cut(rows, paths, grain, point, fibers_at(point), strands_at(point), fiber, texel, branch(field, 2U)); };

    const Curled_place place = curled(rows, pixel, [&](const float2 point) { return cut_at(point).inside > 0.0F; });
    const float2 point = place.point;
    const float fibers = fibers_at(point);
    const float strands = strands_at(point);
    const float torn_strands = fibers + strands;
    const Sheet_cut cut = cut_at(point);

    const Sheet_stiffness stiffness{caliper(stock), stock.relaxation, stock.softness, stock.crossing};
    const Creased_sheet folded = fold(Steps<paper_limit_folds>(sheet.fold_count),
        Creased_sheet::laid(Dual<2>(point.x, float2(1.0F, 0.0F)), Dual<2>(point.y, float2(0.0F, 1.0F))),
        [&](const uint index, const thread Creased_sheet& held) __attribute__((always_inline)) { return creased(held, rows.folds()[index], stiffness); });
    const Creased_sheet crushed_sheet = crushed(folded, sheet.crushing, stiffness);
    const float crossed = metal::saturate(crushed_sheet.crossing);
    const float broken = 1.0F - metal::powr(1.0F - metal::saturate(crushed_sheet.strain), 1.0F + 3.5F * crossed);
    const float worn = broken > 0.0F ? share_below(broken, -torn_strands * M_SQRT1_2_F, texel / fiber) : 0.0F;
    const float hole = crossed > 0.0F ? (0.85F - crossed * crushed_sheet.strain) * stock.crossing + fiber * torn_strands : INFINITY;

    const float4 plate = plate_marked(sheet.plate_mark, point);
    const float4 rubbing = rubbed(sheet.rubbing, point, texel, branch(field, 3U));
    const uint strewn = branch(field, 5U);
    const Marked_sheet pulp = stained(stock.flecks, point, texel, branch(field, 4U), {{0.0F, float2(0.0F)}, 0.0F, 0.0F, 0.0F});
    const Marked_sheet marks =
        fold(Steps<paper_limit_marks>(sheet.mark_count), pulp, [&](const uint index, const Marked_sheet held) { return stained(rows.marks()[index], point, texel, branch(strewn, index), held); });

    const Paper_burn burn = sheet.burn;
    const bool burns = metal::isfinite(cut.front);
    const auto charred = [&] {
        const float behind = metal::max(cut.front, 0.0F);
        const float fallen = burn.charring * metal::exp(-behind / burn.char_reach * (1.0F + 0.3F * strands));
        const auto toothed = [&] {
            const float2 along(metal::dot(point, grain), wedge(grain, point));
            const float line = burn.plateau_reach + burn.tooth * gradient_noise(along / float2(metal::max(burn.tooth, fiber), 2.0F * fiber), branch(field, 6U));
            return burn.plateau * (shape_coverage(behind - line, metal::max(texel, fiber)) + 1.2F * tide_mark(behind - line, fiber));
        };
        return float2(fallen, burn.tar * metal::exp(-behind / burn.tar_reach) + (burn.plateau > 0.0F ? toothed() : 0.0F));
    };
    const float2 fire = burns ? charred() : float2(0.0F);
    const auto flaked = [&] {
        const float turn = cut.along / burn.flake + 0.35F * gradient_noise(float2(cut.along / burn.flake, 0.5F), branch(field, 7U));
        const float split = metal::fract(turn) - 0.5F;
        const float deep = metal::exp(-metal::max(cut.front, 0.0F) / (2.0F * burn.char_reach));
        return float3(4.0F * split * split * deep, 8.0F * split / burn.flake * deep, (0.5F - metal::abs(split)) * burn.flake - 0.12F * burn.flake * deep * deep);
    };
    const float3 flake = burns && burn.flake > 0.0F ? flaked() : float3(0.0F, 0.0F, INFINITY);

    const Sheet_relief laid{
        crushed_sheet.height.value + plate.x + rubbing.x + cut.height + burn.flake_lift * flake.x,
        crushed_sheet.height.slope + plate.yz + rubbing.yz + cut.slope + burn.flake_lift * flake.y * cut.heading
    };
    const uint swelling = branch(field, 8U);
    const Sheet_relief relief = fold(Steps<paper_limit_waves>(sheet.wave_count), laid + marks.relief, [&](const uint index, const Sheet_relief held) {
        return held + waved(rows.waves()[index], stock.grain, point, branch(swelling, index));
    });
    const auto edged = [&] { return sheet.age.edge * metal::exp(-metal::max(least(edge_depths(float2(sheet.size), point)), 0.0F) / sheet.age.edge_reach * (1.0F + 0.25F * strands)); };
    const float2 turned = place.face * (relief.slope + (place.stretch - 1.0F) * metal::dot(relief.slope, place.heading) * place.heading);
    return {
        place.height + place.face * relief.height,
        place.slope + turned,
        place.face == 0.0F ? -texel : metal::min3(cut.inside, hole, flake.z),
        point + crushed_sheet.drawn - pixel,
        metal::max(worn, cut.bare),
        cut.left * metal::mix(1.0F, 0.6F, worn),
        sheet.age.yellowing + (sheet.age.edge > 0.0F ? edged() : 0.0F) + sheet.age.crease * crushed_sheet.strain + marks.browning,
        fire.y,
        fire.x + sheet.age.grime * crushed_sheet.strain + marks.charred,
        marks.water,
        place.face < 0.0F ? -1.0F : 1.0F
    };
}

#endif
