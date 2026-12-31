#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/paper.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/folding.h"

#include "variation.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_paper_limit : uint32_t {
    imaging_paper_limit_folds = 64U,
    imaging_paper_limit_curls = 8U,
    imaging_paper_limit_rips = 16U,
    imaging_paper_limit_rip_points = 1024U,
    imaging_paper_limit_fasteners = 32U,
    imaging_paper_limit_waves = 16U,
    imaging_paper_limit_marks = 32U
} imaging_paper_limit;

enum : uint32_t {
    imaging_rip_table_steps = 256U,
    imaging_rip_table_run = 16U,
    imaging_rip_table_runs = imaging_rip_table_steps / imaging_rip_table_run,
    imaging_rip_table_width MEANING("Points of the path, then the circle around each run of them, then the length of the whole, the side torn away and whether it starts inside the sheet") =
            imaging_rip_table_steps
        + imaging_rip_table_runs + 1U
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [MARKS]

typedef struct SUBJECT(age) imaging_paper_marks {
    imaging_scattered_marks scattered;
    float height PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height a mark stands over the sheet, below 0 for a dent") USUAL(0.0F, 1.0e-3F);
    float browning PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning inside a mark") USUAL(0.0F, 3.0F);
    float charring PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Dark matter in it, as its absorption over the scattering of the sheet") USUAL(0.0F, 0.5F);
    float rim PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the line where it dried") USUAL(0.0F, 2.0F);
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance from its darkest place inward over which that line fades to 1/e") USUAL(2.0e-4F, 4.0e-3F);
    float rim_inset PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance inside the edge at which it is darkest, 0 for a line darkest at the edge itself") USUAL(0.0F, 1.0e-3F);
    float water PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Water or paste still in it, which clears the sheet. Below 0 air, which keeps out that of the marks before it");
    float carrying PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Distance it carried ink that dissolves, along the direction of the marks") USUAL(0.0F, 0.02F);
} imaging_paper_marks;

ROWS(imaging_paper_marks);

// --- [STOCK]

typedef struct SUBJECT(color) imaging_paper_stock {
    shading_spectrum_table reflectance MEANING("Reflectance of a thick stack of the bare sheet");
    packed_float3 dye PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Optical density of the stock's own dye, 0 for the sheet as measured") LANES("red", "green", "blue");
    shading_paper_grade grade;
    float spread PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Mean distance light travels sideways inside the sheet") USUAL(3.0e-5F, 1.5e-4F);
    shading_paper_tooth tooth MEANING("Height of the bare face, laid along the grain. A picture handed over without a repeat is that height in meters over the whole sheet");
    float fiber PARAMETER(parameter_unit_meter, 1.0e-6F, 0.01F, "Length by which fibers stand out of a torn edge or a worn fold") USUAL(5.0e-5F, 3.0e-4F);
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the bare sheet");
    float relaxation PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance from a crease to where the sheet lies flat again") USUAL(0.005F, 0.08F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Roundness of the ridges a crushed sheet keeps, 0 for a stock that creases sharp") USUAL(0.1F, 1.0F);
    float crossing PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Distance from a crossing of two folds within which both lose more of their print") USUAL(0.002F, 0.006F);
    imaging_paper_marks flecks MEANING("Dark fibers and shives of the pulp");
} imaging_paper_stock;

// --- [BENDING]

typedef struct SUBJECT(form) imaging_paper_curl {
    packed_float2 from PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Line the sheet bends at, from the sheet's center. What lies to its left turns up") LANES("across", "down");
    packed_float2 to PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "End of that line") LANES("across", "down");
    packed_float2 radius PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of the bend at either end of that line. Two values turn a corner up as a cone") LANES("from", "to");
    float turn PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Angle the sheet turns through, under a quarter turn a lifted corner and a half turn a flap lying back up") USUAL(0.1F, 3.1415927F);
} imaging_paper_curl;

ROWS(imaging_paper_curl);

typedef struct SUBJECT(form) imaging_paper_waves {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height, the height of one wrinkle, or half the depth of a flute") USUAL(0.0F, 2.0e-3F);
    float width PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Distance between waves");
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a wave, 0 for flutes that run evenly across the sheet");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction the waves run in, from the grain of the stock") USUAL(-3.1415927F, 3.1415927F);
    float sharpness PARAMETER(parameter_unit_one, 0.0F, 64.0F, "0 for swells, larger for narrow wrinkles with flat sheet between them");
} imaging_paper_waves;

ROWS(imaging_paper_waves);

// --- [TEARING]

typedef struct SUBJECT(age) imaging_paper_tear {
    packed_float4 sides PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of the tear from each edge. 0 leaves a cut edge") LANES("left", "top", "right", "bottom");
    float wander PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance between large turns of the tear");
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Width of the torn inner layer left bare beside the print");
} imaging_paper_tear;

typedef enum __attribute__((enum_extensibility(closed))) imaging_rip_action : uint32_t {
    imaging_rip_action_opened MEANING("The sheet parts along the line and closes at its end or at the first fastener it meets. A line that starts inside the sheet is a gash, closed at both ends"),
    imaging_rip_action_removed MEANING("What the line closes around is torn away, or what lies to its left where it stays open. Paper under a fastener stays")
} imaging_rip_action;

typedef struct SUBJECT(form) imaging_rip_point {
    packed_float2 place PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place on the sheet, from its center") LANES("across", "down");
} imaging_rip_point;

ROWS(imaging_rip_point);

typedef struct SUBJECT(age) imaging_paper_rip {
    uint32_t first MEANING("Its first point among the points of the sheet");
    uint32_t count PARAMETER(parameter_unit_one, 2.0F, 1024.0F, "Points of the drawn line");
    imaging_rip_action action;
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Widest gap of an opened rip, at the edge it starts from or in the middle of a gash") USUAL(0.0F, 0.02F);
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which the fibers turn the rip toward the grain of the sheet, 0 holding to the drawn line") USUAL(0.2F, 0.8F);
    float straying PARAMETER(parameter_unit_meter, 1.0e-4F, 0.1F, "Distance from the drawn line at which the hand pulls the rip back to it") USUAL(1.0e-3F, 0.01F);
    float core PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Median width of the inner layer left bare where the sheet split through its thickness") USUAL(3.0e-4F, 5.0e-3F);
    float splitting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the area torn away where the face alone came off and the inner layer stayed on what it was pasted to");
    float ply PARAMETER(parameter_unit_meter,
        0.0F,
        0.5F,
        "Median distance past the border of the print at which the back of a pasted sheet tears off in its turn, by a border of its own. 0 takes face and back at once") USUAL(0.0F, 0.04F);
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height the lip of the tear stands off") USUAL(0.0F, 2.0e-3F);
} imaging_paper_rip;

ROWS(imaging_paper_rip);

typedef enum __attribute__((enum_extensibility(closed))) imaging_fastener_kind : uint32_t {
    imaging_fastener_kind_tape MEANING("Clear or colored strip with a serrated cut at each end"),
    imaging_fastener_kind_staple MEANING("Wire of the given length and thickness"),
    imaging_fastener_kind_pin MEANING("Round head"),
    imaging_fastener_kind_paste MEANING("Patch of paste behind the sheet, unseen from the front")
} imaging_fastener_kind;

typedef struct SUBJECT(age) imaging_paper_fastener {
    imaging_fastener_kind kind;
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of it from the sheet's center") LANES("across", "down");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length and width") LANES("length", "width");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction of its length") USUAL(-3.1415927F, 3.1415927F);
    packed_float4 color PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Color of the plastic, wire or head in linear Rec.709, then the share of the sheet it hides. A clear tape hides little and tints what lies under it")
        LANES("red", "green", "blue", "hiding");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of its face");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height of it above the sheet") USUAL(4.0e-5F, 1.0e-3F);
} imaging_paper_fastener;

ROWS(imaging_paper_fastener);

// --- [PRESSING]

typedef struct SUBJECT(relief) imaging_paper_plate_mark {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the plate from the sheet's center") LANES("across", "down");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of the plate, 0 for none") LANES("width", "height");
    float turn PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the plate on the sheet") USUAL(-3.1415927F, 3.1415927F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Depth to which the plate pressed the damp sheet") USUAL(1.0e-4F, 5.0e-4F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius the corners of the plate were filed to") USUAL(5.0e-4F, 4.0e-3F);
    float bevel PARAMETER(parameter_unit_meter, 1.0e-5F, 0.02F, "Width of the slope its beveled edge leaves") USUAL(5.0e-4F, 2.5e-3F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth it pressed flat");
} imaging_paper_plate_mark;

typedef struct SUBJECT(age) imaging_paper_rubbing {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Distance between the tracks of a baren, spoon or bone folder, 0 for none") USUAL(1.0e-3F, 4.0e-3F);
    float swing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Radius of the arcs the hand rubbed in") USUAL(0.02F, 0.08F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.0005F, "Depth of a track") USUAL(0.0F, 4.0e-5F);
    float flattening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the tooth a track pressed flat, which leaves it glossy");
} imaging_paper_rubbing;

// --- [LOSS]

typedef struct SUBJECT(age) imaging_paper_burn {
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
} imaging_paper_burn;

typedef struct SUBJECT(age) imaging_paper_age {
    packed_float3 color COLOR("Color white paper takes after one unit of browning");
    float yellowing PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning of the whole sheet by its own acid");
    float edge PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Browning added at the edges, where air and light reach first");
    float edge_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.5F, "Distance over which that fades");
    float crease PARAMETER(parameter_unit_one, 0.0F, 40.0F, "Browning gathered in the broken face of folds, 0 for fresh ones, which are paler than the sheet") USUAL(0.0F, 10.0F);
    float grime PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Dirt gathered there, as its absorption over the scattering of the sheet") USUAL(0.0F, 0.3F);
} imaging_paper_age;

typedef struct SUBJECT(form) imaging_paper_punches {
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Radius of a filing hole, 0 for none");
    float spacing PARAMETER(parameter_unit_meter, 1.0e-3F, 0.5F, "Distance between holes down the left edge");
    float inset PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the holes from the left edge");
    uint32_t count PARAMETER(parameter_unit_one, 0, 64, "Holes down that edge");
} imaging_paper_punches;

// --- [SHEET]

typedef struct SUBJECT(relief) imaging_paper_sheet {
    packed_float2 size PARAMETER(parameter_unit_meter, 1.0e-4F, 100.0F, "Width and height of the whole sheet") LANES("width", "height");
    shading_random_seed seed MEANING("Draw of fibers, spots, drops and torn edges. Folds, rips and fasteners stay where they were made");
    float contact PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Light that returns through the sheet from what lies behind it, 1 pasted down or on a pile, 0 hanging free, where light from behind comes through");
    float duplex PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the ink printed on the back too, the same print turned over");
    shading_sheet_crushing crushing;
    imaging_paper_plate_mark plate_mark;
    imaging_paper_rubbing rubbing;
    imaging_paper_tear tear;
    imaging_paper_burn burn;
    imaging_paper_age age;
    imaging_paper_punches punches;
} imaging_paper_sheet;

typedef struct imaging_whole_sheet {
    imaging_paper_sheet paper;
    shading_sheet_crease_rows folds MEANING("Creases in the order of folding");
    imaging_paper_curl_rows curls;
    imaging_paper_rip_rows rips;
    imaging_rip_point_rows points MEANING("Points of the drawn rips");
    imaging_paper_fastener_rows fasteners;
    imaging_paper_waves_rows waves MEANING("Swells, wrinkles, cockle and flutes");
    imaging_paper_marks_rows marks MEANING("Stains, drops, runs, pleats, ridges, bubbles and specks, in the order they came to the sheet");
} imaging_whole_sheet;

static_assert(sizeof(imaging_paper_marks) == 92U && sizeof(imaging_paper_stock) == 276U && alignof(imaging_paper_stock) == 4U);
static_assert(sizeof(imaging_rip_point) == 8U && alignof(imaging_rip_point) == 4U && sizeof(imaging_paper_tear) == 24U && sizeof(imaging_paper_rip) == 40U && sizeof(imaging_paper_fastener) == 48U
              && alignof(imaging_paper_fastener) == 4U);
static_assert(sizeof(imaging_paper_curl) == 28U && sizeof(imaging_paper_waves) == 20U && sizeof(imaging_paper_plate_mark) == 36U && sizeof(imaging_paper_rubbing) == 16U);
static_assert(sizeof(imaging_paper_burn) == 68U && sizeof(imaging_paper_age) == 32U && sizeof(imaging_paper_punches) == 16U);
static_assert(sizeof(imaging_paper_sheet) == 256U && alignof(imaging_paper_sheet) == 4U && sizeof(imaging_whole_sheet) == 368U && alignof(imaging_whole_sheet) == 8U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto tooth_of(const imaging_paper_stock& stock, const metal::texture2d<float> heights, const float2 point, const float texel, const shading_random_seed draw) -> Paper_relief {
    const metal::float2x2 along = rotation(-stock.grade.grain);
    const auto own = with<&shading_paper_tooth::seed>(stock.tooth, stock.tooth.seed + as_type<uint>(draw.seed) + draw.draw + draw.stream);
    const Paper_relief laid = own(along * point, along * texel, heights);
    return {laid.seen.pulled_back(along), laid.whole.pulled_back(along)};
}

static inline auto swell(const float2 point, const float2 size, const float angle, const uint field) -> Dual<2> {
    const metal::float2x2 frame = rotation(-angle);
    const float4 noise = gradient_noise<float4>(float2(frame * point / size), field);
    return {noise.w, metal::transpose(frame) * (noise.xy / size)};
}

#endif
