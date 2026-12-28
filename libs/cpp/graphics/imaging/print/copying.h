#pragma once

#include "graphics/imaging/camera/lens.h"
#include "graphics/scheduling/plan.h"
#include "graphics/shading/camera.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "sheet_light.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { scan_key_limit = 64, scan_constant_charging = 0 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SCANNER]

typedef struct SUBJECT(age) Scan_debris {
    packed_float3 color COLOR("Color of dust and hair");
    Scattered_marks dust;
    Scattered_marks hairs MEANING("Hairs and fibers");
    Scattered_marks flakes MEANING("Chips and lint, few and far larger than dust");
} Scan_debris;

typedef struct SUBJECT(tone) Scan_key {
    float travel PARAMETER(parameter_unit_meter, -2.0F, 2.0F, "Place of the lamp, from the middle of the scan, at which the sheet lies so");
    packed_float2 slip PARAMETER(parameter_unit_meter, -2.0F, 2.0F, "Way the sheet was moved by then. Moved with the lamp the picture stretches, against it a part is read twice")
        LANES("across", "along");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the sheet by then");
} Scan_key;

ROWS(Scan_key);

typedef struct SUBJECT(tone) Imaging_scan {
    packed_float3 lid COLOR("Color seen past the edge of the sheet");
    float texel_size SUPPLIED("Width of the scan one pixel covers, meters");
    packed_float2 size SUPPLIED("Width and height of the sheet on the glass, meters, 0 for one as large as the scan");
    float enlargement PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Size of the scan over that of what lies on the glass") USUAL(0.5F, 2.0F);
    packed_float2 shift PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Shift of the sheet from the middle of the glass") LANES("across", "down");
    float shift_spread PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of that shift from page to page, as each is laid on the glass by hand") USUAL(0.0F, 2.0e-3F);
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet on the glass");
    float skew_spread PARAMETER(parameter_unit_radian, 0.0F, 0.1F, "Standard deviation of that turn from page to page") USUAL(0.0F, 0.01F);
    uint32_t key_count SUPPLIED("Rows of Scan_key that follow this record, down the scan. The sheet eases from one to the next and holds the last");
    float spine PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of a book's spine, in widths of the sheet from its middle");
    float gutter PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the page above the glass at the spine, 0 for a loose sheet");
    float gutter_reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.2F, "Distance from the spine over which the page comes down");
    float lamp PARAMETER(parameter_unit_meter, 1.0e-3F, 0.1F, "Height above the glass at which the lamp's light has halved");
    float lamp_lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Angle between the lamp's light and the line of sight, which shades relief along the travel") USUAL(0.5F, 0.9F);
    float lamp_return PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a mirror sends back from the far side, 1 leaving creases without shade");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the lid over the sheet's edge, which sets how far beside it the lid is shaded or lit") USUAL(0.0F, 0.02F);
    float shadow PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of its light the lid loses beside the sheet's edge. Below 0 the light of the lamp that leaks out there under an open lid");
    float focus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur of the lens as a share of the height above the glass");
    float drag PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of the sheet's slip along the lamp's travel");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Standard deviation of its slip to the side");
    float drag_length PARAMETER(parameter_unit_meter, 1.0e-3F, 1.0F, "Travel of the lamp between slips");
    float streaks PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of gain between sensor elements");
    float streak_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.1F, "Width of a streak");
    float banding PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the lamp's light along its travel");
    float split PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Distance between the rows of the three colors, seen when the sheet slips");
    packed_float2 fringe PARAMETER(parameter_unit_meter, -0.001F, 0.001F, "Way from green to blue, and back to red, that the scanner leaves of that distance on a sheet at rest")
        LANES("across", "along") USUAL(0.0F, 1.0e-5F);
    packed_float3 veil COLOR("Light the lamp and an open lid add over the whole scan");
    float black PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the scan records as black");
    float white PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Light the scan records as white");
    Film_variation wipes MEANING("Smears a cloth leaves on the glass");
    Scan_debris debris;
    metal_seed_parameters seed MEANING("The seed names the scanner with its streaks and the scars of its drum. The stream is the dirt and the wipes on its glass, which stay until it is cleaned. The "
                                       "draw is one page, with its place, its slips and its toner");
} Imaging_scan;

// --- [PHOTOGRAPH]

typedef struct SUBJECT(tone) Page_shadow {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of the phone, hand or head over the page") LANES("across", "down");
    packed_float2 size PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Its width and height, 0 for none") LANES("width", "height");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Its turn over the page");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of its corners");
    float height PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Distance from the page to it, which with the size of the lamp softens the edge");
    float darkness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp's light it takes away");
} Page_shadow;

typedef struct SUBJECT(tone) Imaging_page_photograph {
    packed_float2 size SUPPLIED("Width and height of the page or the open spread, meters");
    packed_float2 aim PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place on the page the lens looks at") LANES("across", "down");
    float distance PARAMETER(parameter_unit_meter, 0.02F, 100.0F, "Distance from the lens to that place") USUAL(0.15F, 3.0F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Lean of the phone from looking straight down");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Side of the page the phone leans toward");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the photograph around the line of sight");
    shading_camera_lens projection MEANING("Lens as it draws the page. The plan takes the pixels from the photograph asked for, and the image plane from the focus where its size is 0");
    Lens_focus focus MEANING("Sharp at the place the lens looks at where its distance is 0");
    float spine PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the spine, in widths of the spread from its middle");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.08F, "Height of the hump each page makes beside the spine, 0 for a loose sheet") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.3F, "Distance from the spine to the top of that hump") USUAL(0.01F, 0.05F);
    packed_float3 ground COLOR("Color of what the page lies on, linear Rec.709");
    Sheet_light light;
    Page_shadow shadow;
} Imaging_page_photograph;

// --- [COPIER]

typedef struct SUBJECT(tone) Photocopier {
    float blur PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of the charge on the drum");
    float exposure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness of the original from which toner sticks. Low values print dark");
    float contrast PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Steepness of toner against charge");
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of charge a wide solid loses to its surroundings, which hollows it out");
    float starvation_reach PARAMETER(parameter_unit_meter, 1.0e-4F, 0.02F, "Distance over which an edge still draws toner") USUAL(1.0e-3F, 4.0e-3F);
    float grain PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of charge between toner clumps");
    float grain_size PARAMETER(parameter_unit_meter, 1.0e-5F, 0.001F, "Size of a clump") USUAL(4.0e-5F, 1.5e-4F);
    Scattered_marks stray MEANING("Stray specks of toner");
    float stray_reach PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance from a dark edge within which toner scatters four times as thick") USUAL(0.0F, 1.0e-3F);
    Scattered_marks scars MEANING("Scars of the drum");
    float drum_length PARAMETER(parameter_unit_meter, 0.01F, 1.0F, "Circumference of the drum, after which its scars repeat");
    float supply PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Toner left in the machine, which lowers every charge");
    Film_variation fading MEANING("Bands of an uneven supply");
} Photocopier;

// --- [ROLES]

typedef enum __attribute__((enum_extensibility(closed))) Imaging_scan_role : uint32_t {
    imaging_scan_role_reflectance MEANING("What the sheet turns back with coverage in alpha, or any finished picture, linear Rec.709 and premultiplied"),
    imaging_scan_role_relief MEANING("Height of the sheet, its slope and coverage, as print_role_surface holds them. A flat picture has none"),
    imaging_scan_role_specular MEANING("Light its face mirrors, then its roughness, as print_role_specular holds them. A photograph shows it"),
    imaging_scan_role_transmission MEANING("Light it passes from behind, then the metal in its face, as print_role_transmission holds them. A photograph shows it"),
    imaging_scan_role_charge MEANING("Darkness the drum holds before toner, of the last copy"),
    imaging_scan_role_picture
    MEANING("The scan, the photograph or the last copy, linear. imaging_sensor_plan records a photograph as a sensor would, and imaging_print_plan lays a copy on a sheet as print_role_toner")
} Imaging_scan_role;

static_assert(sizeof(Scan_debris) == 192U && alignof(Scan_debris) == 4U && sizeof(Scan_key) == 16U && sizeof(Imaging_scan) == 364U && sizeof(Photocopier) == 176U);
static_assert(sizeof(Page_shadow) == 32U && sizeof(Imaging_page_photograph) == 116U + sizeof(shading_camera_lens) + sizeof(Lens_focus));

#ifndef __METAL_VERSION__

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [CAPTURES]

typedef struct Scanned_picture {
    Imaging_scan scan;
    Scan_key_rows keys MEANING("Ways the sheet was moved while the lamp traveled, down the scan. Copies made from the first lie still");
    const Photocopier* _Nullable copier MEANING("Drum that prints what the scan reads. Null for the scan alone");
    uint32_t copies PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Copies made one from another, each a page of its own. 0 without a copier") USUAL(1.0F, 8.0F);
    uint32_t columns SUPPLIED("Pixels of the sheet or picture on the glass, over its whole size");
    uint32_t rows SUPPLIED("Rows of them");
} Scanned_picture;

typedef struct Photographed_page {
    Imaging_page_photograph photograph;
    uint32_t columns SUPPLIED("Pixels of the page or spread, over its whole size");
    uint32_t rows SUPPLIED("Rows of them");
} Photographed_page;

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Passes that scan a sheet or any picture, or copy it, each copy made from the one before") size_t imaging_scan_plan(
    const Scanned_picture* scanned, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

[[gnu::nothrow]] MEANING("Passes that photograph a page, an open book or a wall of sheets") size_t imaging_page_photograph_plan(
    const Photographed_page* photographed, const scheduling_request* request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif

#endif

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto softened(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    constexpr metal::sampler linear(metal::coord::normalized, metal::filter::linear, metal::mip_filter::nearest, metal::address::clamp_to_edge);
    constexpr float spline = 1.0F / 3.0F;
    const float variance = deviation * deviation;
    const float level = metal::min(cubic_bspline_level(variance, imaging_downsample_variance), float(picture.get_num_mip_levels() - 1U));
    const auto smoothed = [&](const float held) {
        const float2 size = float2(texture_extent(picture, uint(held)));
        return cubic_bspline_taps([&](const float2 at, const float weight) { return picture.sample(linear, at / size, metal::level(held)) * weight; }, uv * size - 0.5F, bool2(true));
    };
    const float finer = metal::floor(level);
    const float share = variance < spline ? variance / spline : level - finer;
    const float4 near = variance < spline ? picture.sample(linear, uv, metal::level(0.0F)) : smoothed(finer);
    return share > 0.0F ? metal::mix(near, smoothed(variance < spline ? 0.0F : finer + 1.0F), share) : near;
}

static inline auto settled_debris(const Scan_debris debris, const float2 point, const float texel, const uint field) -> float {
    const auto settled = [&](const Scattered_marks marks, const uint stream) { return scattered(marks, point, texel, branch(field, stream)).covered; };
    return metal::max3(settled(debris.dust, 9U), settled(debris.hairs, 10U), settled(debris.flakes, 17U));
}

static inline auto page_picture(const metal::texture2d<float, metal::access::sample> picture, const float2 uv, const float deviation) -> float4 {
    constexpr float box = 0.29F;
    const float2 past = (metal::abs(uv - 0.5F) - 0.5F) * float2(texture_extent(picture));
    const float width = metal::max(deviation, box);
    return metal::all(past < 4.0F * width) ? softened(picture, uv, deviation) * (normal_survival(past.x / width) * normal_survival(past.y / width)) : float4(0.0F);
}

#endif
