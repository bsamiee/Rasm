#pragma once

#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "paper.h"
#include "sheet_light.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/imaging/filters/downsampling.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { scan_key_limit = 64 };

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
    float texel_size SUPPLIED("Width of sheet one pixel shows, meters");
    packed_float2 size SUPPLIED("Width and height of the sheet on the glass, meters");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet on the glass");
    uint32_t key_count SUPPLIED("Rows of Scan_key that follow this record, down the scan. The sheet eases from one to the next and holds the last");
    float spine PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of a book's spine, in widths of the sheet from its middle");
    float gutter PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the page above the glass at the spine, 0 for a loose sheet");
    float gutter_reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.2F, "Distance from the spine over which the page comes down");
    float lamp PARAMETER(parameter_unit_meter, 1.0e-3F, 0.1F, "Height above the glass at which the lamp's light has halved");
    float lamp_lean PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Angle between the lamp's light and the line of sight, which shades relief along the travel") USUAL(0.5F, 0.9F);
    float lamp_return PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a mirror sends back from the far side, 1 leaving creases without shade");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the lid over the sheet's edge, which sets the width of the shadow there");
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light the sheet's edge takes from the lid beside it");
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
    metal_seed_parameters seed MEANING("The seed names the scanner with its streaks. The draw is one page, with its own dirt, wipes and slips");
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
    packed_float2 aim PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place on the page in the middle of the photograph") LANES("across", "down");
    float distance PARAMETER(parameter_unit_meter, 0.02F, 10.0F, "Distance from the lens to that place") USUAL(0.15F, 0.8F);
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 1.4F, "Lean of the phone from looking straight down");
    float turn PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Side of the page the phone leans toward");
    float roll PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the photograph around the line of sight");
    float view PARAMETER(parameter_unit_radian, 0.05F, 2.6F, "Angle the longer side of the photograph takes in") USUAL(0.6F, 1.4F);
    float focus PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Blur of the lens as a share of the distance from the plane in focus");
    float spine PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Place of the spine, in widths of the spread from its middle");
    float rise PARAMETER(parameter_unit_meter, 0.0F, 0.08F, "Height of the hump each page makes beside the spine, 0 for a loose sheet") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 1.0e-3F, 0.3F, "Distance from the spine to the top of that hump") USUAL(0.01F, 0.05F);
    packed_float3 ground COLOR("Color of what the page lies on, linear Rec.709");
    Sheet_light light;
    Page_shadow shadow;
} Imaging_page_photograph;

// --- [COPIER]

typedef struct SUBJECT(tone) Photocopier {
    float texel_size SUPPLIED("Width of sheet one pixel shows, meters");
    float blur PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Spread of the lens and the charge on the drum");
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
    float enlargement PARAMETER(parameter_unit_one, 0.25F, 4.0F, "Scale of each copy") USUAL(0.99F, 1.01F);
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the sheet in each copy") USUAL(-0.02F, 0.02F);
    float skew_spread PARAMETER(parameter_unit_radian, 0.0F, 0.1F, "Standard deviation of that turn from one copy to the next, as each is laid on the glass by hand") USUAL(0.0F, 0.01F);
    packed_float2 shift PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Shift of the sheet in each copy") LANES("across", "down");
    float shift_spread PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Standard deviation of that shift from one copy to the next") USUAL(0.0F, 2.0e-3F);
    float open_lid PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Darkness copied past the edge of the original");
    float lid_reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance past the edge over which light from the sheet still brightens an open lid") USUAL(0.0F, 0.02F);
    Scan_debris glass MEANING("Dirt on the glass, which stays in its place through a run of copies");
    metal_seed_parameters seed MEANING("The seed names the machine with its scars and dirt. The draw is one copy, with its own toner, slip and skew");
} Photocopier;

static_assert(sizeof(Scan_debris) == 192U && alignof(Scan_debris) == 4U && sizeof(Scan_key) == 16U && sizeof(Imaging_scan) == 344U);
static_assert(sizeof(Page_shadow) == 32U && sizeof(Imaging_page_photograph) == 124U && sizeof(Photocopier) == 416U);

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
