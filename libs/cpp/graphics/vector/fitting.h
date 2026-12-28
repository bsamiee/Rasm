#pragma once

#include <stddef.h>
#include <stdint.h>

#include "graphics/scheduling/plan.h"
#include "graphics/shading/parameter.h"
#include "paths.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct vector_smoothing {
    float window PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time over which a place is averaged. 0 keeps every place the hand was seen at. It needs the times of the samples") USUAL(0.0F, 0.4F);
    float trimmed PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the places in the window that lie farthest out and are left out of the average") USUAL(0.0F, 0.4F);
    float returned PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wobble taken out that is given back") USUAL(0.0F, 0.5F);
    float corner PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Least turn that stays a corner. A half turn keeps none") USUAL(0.6F, 1.2F);
    float tolerance PARAMETER(parameter_unit_drawing, 0.0F, INFINITY, "Farthest a curve lies from the smoothed hand");
    uint32_t closed MEANING("1 where the end joins the start");
} vector_smoothing;

typedef struct vector_hand {
    float unit PARAMETER(parameter_unit_meter, 0.0F, INFINITY, "Meters of paper for one unit of the paths");
    float duration PARAMETER(parameter_unit_second, 0.0F, 600.0F, "Time a straight line of 0.1 m takes") USUAL(0.2F, 0.5F);
    float lengthening PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Power by which that time grows with the length. 1 draws at one speed, 0 in one time") USUAL(0.24F, 0.56F);
    float bending PARAMETER(
        parameter_unit_meter_per_second, 0.0F, 10.0F, "Speed in a steady bend of 1 mm radius, which grows with the radius to the power 2/3. 0 for a hand that keeps its speed in bends")
        USUAL(0.02F, 0.04F);
    float pace PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Speed along a straight line at the start and after each fifth of its time, against its peak") USUAL(0.1F, 1.0F)[6];
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure of the line once the pen has settled");
    float pressure_spread PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that pressure from path to path, as a share of it") USUAL(0.09F, 0.3F);
    float landing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure as the pen touches, as a share of the line's") USUAL(0.19F, 0.44F);
    float settling PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time until the pen presses in full") USUAL(0.0F, 0.2F);
    float lifting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Pressure as the pen leaves, as a share of the line's") USUAL(0.45F, 1.0F);
    float release PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time over which the pressure drops to it") USUAL(0.0F, 0.02F);
    float wavering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of the pressure within a line") USUAL(0.05F, 0.1F);
    float memory PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time after which that waver has forgotten itself") USUAL(0.05F, 0.07F);
    float bow PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Height of the arc a straight line bends into, as a share of its length") USUAL(0.0F, 0.011F);
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of the hand from its way, slow and fast together. A faster hand draws the same wobble longer") USUAL(0.0F, 0.00014F);
    float altitude PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Angle between the pen and the page") USUAL(0.89F, 1.08F);
    float azimuth PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the pen leans in at the origin of the page");
    float azimuth_drift PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Radians by which that direction turns for each meter to the right") USUAL(0.0F, 1.48F);
    float sway PARAMETER(parameter_unit_radian, 0.0F, 1.0F, "Deviation of both angles within a line") USUAL(0.03F, 0.07F);
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the pen about its own length");
    float twist PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the roll within a line") USUAL(0.044F, 0.11F);
    uint32_t seed SEED("Another hand drawing the same paths. The seed of a path keeps its own line");
} vector_hand;

static_assert(sizeof(vector_smoothing) == 24U && alignof(vector_smoothing) == 4U);
static_assert(sizeof(vector_hand) == 108U && alignof(vector_hand) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Turns the places a hand was seen at into one path of curves and returns the bytes that takes. Storage of that size, aligned to 8 bytes, starts with the vector_paths made. "
                         "Corners stay corners whatever the window. Samples are null, or one for each point, and come back with their pressure, angles and time at their distance along the "
                         "path") size_t vector_paths_fit(const packed_float2* points,
    const vector_pen_sample* _Nullable samples,
    size_t count,
    const vector_smoothing* smoothing,
    void* _Nullable storage,
    size_t size,
    scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Draws paths as a hand would and returns the bytes that takes, in storage laid out as above. Every contour gets a time from its length and its bends, and samples of "
                         "pressure and angles from that time. With bow or wobble the paths stray as the hand does, and without either they keep their own curves") size_t
    vector_paths_draw_by_hand(const vector_paths* paths, const vector_hand* hand, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
