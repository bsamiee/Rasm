#pragma once

#include "graphics/effects/coverage.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/exposure.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/textures.h"
#ifndef __METAL_VERSION__
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __cplusplus
#define COSTS(taps, reads) enum : uint32_t { least_taps = taps, visits = reads, slabs = 0U };
#else
#define COSTS(taps, reads)
#endif

typedef enum __attribute__((enum_extensibility(open))) effect_transition_limit : uint32_t {
    effect_transition_limit_fronts = 4U,
    effect_transition_limit_taps = 256U,
    effect_transition_limit_steps = 256U,
    effect_transition_limit_folds = 64U,
    effect_transition_limit_prisms = 512U,
    effect_transition_limit_shards = 1024U,
    effect_transition_limit_corners = 8U,
    effect_transition_limit_visits = 32768U,
    effect_transition_limit_meetings = 67108864U,
    effect_transition_limit_tile = 32U,
    effect_transition_limit_grain = 64U,
    effect_transition_limit_lanes = 32U
} effect_transition_limit;

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_role : uint32_t {
    effect_transition_role_first MEANING("Picture that leaves, stored as the frame says"),
    effect_transition_role_second MEANING("Picture that arrives"),
    effect_transition_role_motion MEANING("Motion from the first picture to the second in shares of the frame, right and down, which a morph follows and a flow can"),
    effect_transition_role_returning MEANING("Motion from the second picture back to the first"),
    effect_transition_role_confidence MEANING("Share of that motion to trust, in red. Full trust without it"),
    effect_transition_role_first_depth MEANING("Depth of the first picture from 0 at its nearest point to 1, in red, for the parallax"),
    effect_transition_role_second_depth,
    effect_transition_role_guide MEANING("Moment each place changes, in red, where the guide of the wipe reads a picture"),
    effect_transition_role_picture MEANING("The finished picture"),
    effect_transition_role_arrival MEANING(
        "Share of the transition at which each place starts to change, how fast that share rises to the right and down in one meter, and the number of the piece the "
        "place belongs to, 0 for none, for whatever follows the change")
} effect_transition_role;

// --- [PICTURES]

typedef struct effect_transition_frame {
    simd_float4 surround MEANING("Light beside a picture that does not fill the frame, linear and premultiplied");
    packed_float4 window MEANING("Rectangle of the output the pictures fill, as origin and size in shares of it, beside which the output stays clear. Empty for the whole output");
    metal_pixel_encoding source MEANING("Form of the first picture. One with mip levels is linear and premultiplied");
    metal_pixel_encoding destination;
    metal_pixel_encoding output;
    picture_fit fit MEANING("How a picture of another shape meets the frame");
    float side PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of the short side, which every other length is measured against. 0 for one meter") USUAL(0.02F, 10.0F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Weight brighter light gains in a blur, per unit of luminance") USUAL(0.0F, 4.0F);
    uint32_t taps PARAMETER(parameter_unit_one, 1U, effect_transition_limit_taps, "Moments and lens points one pixel averages") USUAL(1U, 32U);
    uint32_t seed MEANING("Draw of every random choice");
    uint32_t index MEANING("Number of the shown frame, so noise moves between frames");
    uint32_t mirrored MEANING("1 to run the change from right to left, with the pictures upright");
    uint32_t reserved[3];
} effect_transition_frame;

typedef struct effect_transition_timing {
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition done, eased by the host. 0 is the first picture and 1 the second");
    float rate PARAMETER(parameter_unit_per_second, -__FLT_MAX__, __FLT_MAX__, "Change of progress in a second at this moment, which motion blur follows. 0 at rest");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the transition the last piece waits, where the picture moves in pieces");
    packed_float2 ease PARAMETER(parameter_unit_one, -2.0F, 1.0F, "How far each place slows as it starts and ends its own change. 0 is even, 1 comes to rest, below 0 rushes");
    packed_float3 delay PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Start of red, green and blue, in shares of the transition");
    imaging_shutter shutter MEANING("Exposure around progress");
    float seconds PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Length of the transition") USUAL(0.1F, 5.0F);
} effect_transition_timing;

// --- [CAMERA]

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_border : uint32_t { effect_transition_border_mirrored, effect_transition_border_open } effect_transition_border;

typedef struct effect_transition_dissolve {
    packed_float2 leaving PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the first picture fading out, in shares of the transition. Both 0 to keep it");
    packed_float2 arriving PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the second picture fading in. Both 0 for one that waits behind the first");
} effect_transition_dissolve;

typedef struct effect_transition_camera {
    simd_float4 veil MEANING("Linear light the pictures pass through at the middle, with its share in alpha");
    packed_float2 center PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point a zoom and a roll hold still, in shares of the frame");
    packed_float2 travel PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Path of the camera across the transition, in frames. 1 lays the pictures side by side");
    packed_float2 parallax PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Shift of the nearest point across the transition, right and down, where the pictures have depth") USUAL(-0.2F, 0.2F);
    effect_transition_dissolve dissolve;
    metal_iris_parameters iris;
    float perspective PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    float zoom PARAMETER(parameter_unit_stop, -8.0F, 8.0F, "Doublings of size across the transition");
    float roll PARAMETER(parameter_unit_radian, -64.0F, 64.0F, "Turn of the camera across the transition");
    float defocus PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the blur at the middle") USUAL(0.0F, 0.1F);
    float exposure PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Exposure gained at the middle");
    float mosaic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Pitch of the sensor at the middle. Below one pixel keeps every pixel") USUAL(0.0F, 0.1F);
    uint32_t mosaic_steps PARAMETER(parameter_unit_one, 0U, 64U, "Sizes that pitch steps through on its way to the middle. 0 for an even change");
    uint32_t steps PARAMETER(parameter_unit_one, 4U, effect_transition_limit_steps, "Depths each ray visits for the parallax");
    effect_transition_border border MEANING("What the camera sees beside a picture");
    uint32_t reserved[3];
} effect_transition_camera;

// --- [CHANGE]

typedef struct effect_transition_wipe {
    shader_coverage guide MEANING("Any coverage, white changing last");
    simd_float2 center PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point the wipe grows from, in shares of the frame");
    simd_float2 modes PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Half waves of a standing wave across and down the short side. Above 0 the wipe gathers on its still lines");
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Heading of the first side, and the ray a turn starts from where its center lies inside the frame");
    float corners PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Sides of the outline that grows. 0 is a circle, 1 a straight edge, 2 a slit, 4 a diamond or a square");
    float inset PARAMETER(parameter_unit_one, 0.0F, 0.95F, "How far those sides draw in to a star");
    float winding PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the wipe that runs around the center. 0 closes in, 1 sweeps like a clock, less winds a spiral, below 0 turns back");
    float turns PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Turns an arm of that spiral makes on its way out");
    float repeats PARAMETER(parameter_unit_one, 0.0F, 256.0F, "Times the wipe runs its course across the frame. Up to 1 it runs once");
    float succession PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wipe the last of those runs waits. 0 starts them together, 1 runs them one after another");
    float branches PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Channels that leave the center and fork. 0 for none");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wipe noise decides, or the disorder of the branches");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of the largest features of that noise, or distance between the finest branches. 0 for one pixel") USUAL(0.002F, 1.0F);
    float smoothness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far finer features of that noise fade. 0 leaves a rough edge, 1 one smooth wave");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Length of a feature along the heading over its width. Up to 1 it is round");
    float scatter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wipe each piece draws for itself, or each pixel without pieces");
    float cell PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the pieces that change at once. 0 for none") USUAL(0.0F, 0.5F);
    float jitter PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Disorder of the pieces, from squares to splinters");
    float growth PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the wipe each piece or branch spends opening from its middle, below 0 closing onto it");
    float cell_corners PARAMETER(parameter_unit_one, 0.0F, 64.0F, "Sides of the hole a piece opens by, 0 for a circle");
    float cell_angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Heading of the first side of that hole");
    float influence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the guide against the outline");
    uint32_t hexagonal MEANING("Six-sided pieces in place of squares");
    uint32_t inverted MEANING("Runs the wipe from its end");
} effect_transition_wipe;

typedef struct effect_transition_front {
    simd_float4 emission MEANING("Linear light at the front, with the share of the picture it hides in alpha");
    simd_float4 stain MEANING("Color light keeps passing the changed picture, with its amount in alpha");
    float duration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition one place takes to change");
    float lag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition this front trails the one before");
    float ahead PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition its light arrives early");
    float behind PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition it takes to cool");
    float breakup PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far noise breaks up its light");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of the largest features of that noise. 0 for one pixel") USUAL(0.002F, 1.0F);
    float refraction PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Shift of the picture this front changes, toward what it has yet to reach") USUAL(-0.05F, 0.05F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height the first picture stands above the second at the front that opens it") USUAL(0.0F, 0.03F);
} effect_transition_front;

typedef struct effect_transition_flow {
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Travel of a place while it changes, right and down");
    simd_float2 center PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Eye of the vortex, in shares of the frame");
    float streak PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the streaks along the drift. 0 for none") USUAL(0.0F, 0.1F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the travel between streaks");
    float advance PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Travel ahead of the front");
    float turbulence PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Farthest eddies carry a place") USUAL(0.0F, 0.1F);
    float eddy PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of an eddy. 0 for one pixel") USUAL(0.02F, 1.0F);
    float gradient PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Travel up the light of the pictures") USUAL(0.0F, 0.1F);
    float gradient_width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which that light is compared") USUAL(0.0F, 0.05F);
    float sampled PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Travel along the vectors of the map") USUAL(0.0F, 0.1F);
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Turn of the travel by eddies, by light and by map");
    float turn PARAMETER(parameter_unit_radian, -64.0F, 64.0F, "Turn at the eye of the vortex");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the vortex");
    float falloff PARAMETER(parameter_unit_one, 0.1F, 16.0F, "Power by which the vortex slows toward its rim");
} effect_transition_flow;

// --- [MATTER]

typedef struct effect_transition_stock {
    simd_float4 back MEANING("Back of the sheet, linear, with the share it hides of the picture shining through");
    simd_float4 edge MEANING("Color of the cut edge, linear, which glass gives the light it lets through, with its share on chipped rims in alpha");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the sheet, the pane or the wet film") USUAL(0.0F, 0.05F);
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Polish of the surface");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the surface. 1 reflects nothing");
    float clarity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a cracked pane lets through, bent by its thickness");
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the chipped rim along each crack") USUAL(0.0F, 0.01F);
    uint32_t reserved[3];
} effect_transition_stock;

typedef struct effect_transition_light {
    simd_float4 direction MEANING("Toward the lamp (right, down, viewer), with its angular radius in radians in w");
    simd_float4 color MEANING("Light of the lamp in highlights, linear");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light arriving from all around");
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of cast and contact shadows");
    uint32_t reserved[2];
} effect_transition_light;

// --- [SCENE]

typedef struct effect_transition_scene {
    effect_transition_frame frame;
    effect_transition_timing timing;
    uint32_t front_count PARAMETER(parameter_unit_one, 0U, effect_transition_limit_fronts, "Fronts in use. The last one opens the second picture");
    effect_transition_camera camera;
    effect_transition_wipe wipe MEANING("When each place changes");
    effect_transition_front fronts MEANING("What passes over a place in turn: chars, glows, wets, freezes, opens")[effect_transition_limit_fronts];
    effect_transition_flow flow MEANING("Where a place moves while a front changes it");
    effect_transition_stock stock MEANING("What the first picture is printed on");
    effect_transition_light light;
    COSTS(1U, 64U)
} effect_transition_scene;

// --- [GEOMETRIES]

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_geometry : uint32_t {
    effect_transition_geometry_flat MEANING("The pictures as they lie under the camera"),
    effect_transition_geometry_prisms,
    effect_transition_geometry_panels,
    effect_transition_geometry_page,
    effect_transition_geometry_curtain,
    effect_transition_geometry_melt,
    effect_transition_geometry_genie,
    effect_transition_geometry_container,
    effect_transition_geometry_morph,
    effect_transition_geometry_sand,
    effect_transition_geometry_shatter
} effect_transition_geometry;

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_edge : uint32_t {
    effect_transition_edge_bottom,
    effect_transition_edge_left,
    effect_transition_edge_top,
    effect_transition_edge_right
} effect_transition_edge;

typedef struct effect_transition_prisms {
    simd_float4 ground MEANING("Wall and floor behind the prisms, linear, clear at alpha 0");
    simd_float2 count PARAMETER(parameter_unit_one, 0.0F, effect_transition_limit_prisms, "Prisms across and down, in rows that follow the angle. 0 down for square ones");
    simd_float2 extent MEANING("Size of the drawing surface used to place the prism delays");
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Heading each prism turns toward");
    float turn PARAMETER(parameter_unit_radian, 0.1F, 3.1415927F, "Angle between the pictures: a quarter turn is a cube, a half turn a card");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Rise toward the eye halfway") USUAL(0.0F, 1.0F);
    float recede PARAMETER(parameter_unit_meter, 0.0F, 400.0F, "Retreat from the eye halfway") USUAL(0.0F, 2.0F);
    float mirror PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the floor returns straight on") USUAL(0.0F, 0.2F);
    uint32_t reserved[3];
    COSTS(4U, 384U)
} effect_transition_prisms;

typedef struct effect_transition_panels {
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Heading the panels close toward");
    float count PARAMETER(parameter_unit_one, 1.0F, effect_transition_limit_folds, "Folds of a screen, or leaves of a door, which has 1 or 2");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn of a door leaf about its outer edge, at least a quarter turn to leave the frame. 0 folds a screen");
    float recede PARAMETER(parameter_unit_meter, 0.0F, 400.0F, "Distance the second picture starts behind the panels") USUAL(0.0F, 2.0F);
    COSTS(4U, 192U)
} effect_transition_panels;

typedef struct effect_transition_page {
    simd_float2 corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Corner lifted first, in shares of the frame");
    float angle PARAMETER(parameter_unit_radian, -1.5707963F, 1.5707963F, "Turn of the peel away from the opposite corner");
    float radius PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Radius of the curl") USUAL(0.01F, 0.5F);
    COSTS(4U, 8U)
} effect_transition_page;

typedef struct effect_transition_curtain {
    float angle PARAMETER(parameter_unit_radian, -6.2831853F, 6.2831853F, "Heading the cloth is drawn toward");
    float folds PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Folds across the cloth");
    float fullness PARAMETER(parameter_unit_one, 1.1F, 16.0F, "Width of the cloth over the width it gathers to");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of width and depth between folds");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance the hem trails the rail") USUAL(0.0F, 0.5F);
    uint32_t leaves PARAMETER(parameter_unit_one, 1U, 2U, "1 draws the cloth to one side, 2 parts it in the middle");
    COSTS(4U, 384U)
} effect_transition_curtain;

typedef struct effect_transition_melt {
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of a run. 0 for one pixel") USUAL(0.01F, 1.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra speed of the fastest run");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 0.9F, "How far the lower part runs ahead of the upper");
    COSTS(4U, 4U)
} effect_transition_melt;

typedef struct effect_transition_genie {
    packed_float4 into MEANING("Rectangle the picture is drawn into, as origin and size in shares of the frame, which can lie outside it");
    packed_float2 near PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the side by the edge moving and narrowing, in shares of the transition");
    packed_float2 far PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the opposite side following it");
    effect_transition_edge edge MEANING("Edge the picture leaves through");
    COSTS(1U, 2U)
} effect_transition_genie;

typedef struct effect_transition_container {
    simd_float4 from_rect MEANING("Origin and size at the start, in shares of the frame");
    simd_float4 to_rect MEANING("Origin and size at the end, in shares of the frame");
    simd_float4 shadow MEANING("Linear color of the shadow, with its depth in alpha");
    float from_radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Corner at the start") USUAL(0.0F, 0.5F);
    float to_radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Corner at the end") USUAL(0.0F, 0.5F);
    float shadow_feather PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Softness of the shadow") USUAL(0.0F, 0.2F);
    uint32_t reserved;
    COSTS(1U, 2U)
} effect_transition_container;

typedef struct effect_transition_morph {
    float consistency PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Disagreement of the two flows at which trust ends, in frames");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the flow followed");
    float longest PARAMETER(parameter_unit_one, 0.0001F, 1.0F, "Longest flow followed, in frames");
    COSTS(1U, 15U)
} effect_transition_morph;

typedef struct effect_transition_sand {
    simd_float2 wind PARAMETER(parameter_unit_meter_per_second, -100.0F, 100.0F, "Air that carries the grains, right and down");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of a grain, up to 64 pixels. 0 for one pixel") USUAL(0.0005F, 0.01F);
    float gravity PARAMETER(parameter_unit_meter_per_second_squared, -100.0F, 100.0F, "Pull downward");
    float settling PARAMETER(parameter_unit_meter_per_second, 0.01F, 100.0F, "Speed at which air holds a grain falling on Earth. 0.5 for dust, 8 for coarse sand");
    float variety PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of that speed between grains");
    float turbulence PARAMETER(parameter_unit_meter_per_second, 0.0F, 10.0F, "Fastest eddies carry a grain aside");
    float eddy PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Size of those eddies");
    float clearing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition over which the last grains leave");
    uint32_t reserved;
} effect_transition_sand;

typedef struct effect_transition_shatter {
    simd_float2 impact PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point struck, in shares of the frame");
    float energy PARAMETER(parameter_unit_joule, 0.0F, 1000.0F, "Energy of the blow that goes into cracks. More of it makes more and smaller pieces") USUAL(0.2F, 5.0F);
    float toughness PARAMETER(parameter_unit_joule_per_square_meter, 0.1F, 10000.0F, "Energy a square meter of crack takes. 8 for glass, 100 for acrylic") USUAL(4.0F, 200.0F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the angles and lengths of cracks");
    float rupture PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the transition the cracks take to reach the farthest corner");
    float hold PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Longest share of the transition a cracked piece still clings");
    float settle PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Angle by which clinging pieces lean once cracked");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance from the point struck over which the speed of the pieces halves");
    float tumble PARAMETER(parameter_unit_radian_per_second, 0.0F, 100.0F, "Fastest turning of a piece");
    float gravity PARAMETER(parameter_unit_meter_per_second_squared, 0.0F, 100.0F, "Pull downward, raised for pieces that would not leave the frame in time");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance of the second picture behind the pane");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, 100.0F, "Speed of the pieces at the point struck");
    float push PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the speed toward the viewer, the rest leaving along the pane");
    float bounce PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Speed pieces keep after they strike each other");
    uint32_t steps PARAMETER(parameter_unit_one,
        1U,
        effect_transition_limit_steps,
        "Steps the whole flight is solved in, which times the square of the shards stays within the limit of meetings. 1 is exact while nothing bounces");
    uint32_t shards PARAMETER(parameter_unit_one, 1U, effect_transition_limit_shards, "Shards held in the buffers. Cracks spread until they need more, from 24 up");
    uint32_t reserved;
} effect_transition_shatter;

// --- [TRANSITION]

typedef struct effect_transition {
    effect_transition_scene scene;
    effect_transition_geometry geometry MEANING("How the sheet that bears the first picture moves");
    uint32_t reserved[3];

    union {
        effect_transition_prisms prisms;
        effect_transition_panels panels;
        effect_transition_page page;
        effect_transition_curtain curtain;
        effect_transition_melt melt;
        effect_transition_genie genie;
        effect_transition_container container;
        effect_transition_morph morph;
        effect_transition_sand sand;
        effect_transition_shatter shatter;
    };
} effect_transition;

static_assert(sizeof(effect_transition_frame) == 96U && alignof(effect_transition_frame) == 16U);
static_assert(sizeof(effect_transition_timing) == 60U && alignof(effect_transition_timing) == 4U);
static_assert(sizeof(effect_transition_dissolve) == 16U && alignof(effect_transition_dissolve) == 4U);
static_assert(sizeof(effect_transition_camera) == 128U && alignof(effect_transition_camera) == 16U);
static_assert(sizeof(effect_transition_wipe) == 160U && alignof(effect_transition_wipe) == 16U);
static_assert(sizeof(effect_transition_front) == 64U && alignof(effect_transition_front) == 16U);
static_assert(sizeof(effect_transition_flow) == 64U && alignof(effect_transition_flow) == 8U);
static_assert(sizeof(effect_transition_stock) == 64U && alignof(effect_transition_stock) == 16U);
static_assert(sizeof(effect_transition_light) == 48U && alignof(effect_transition_light) == 16U);
static_assert(sizeof(effect_transition_scene) == 880U && alignof(effect_transition_scene) == 16U);
static_assert(sizeof(effect_transition_prisms) == 64U && alignof(effect_transition_prisms) == 16U);
static_assert(sizeof(effect_transition_panels) == 16U && alignof(effect_transition_panels) == 4U);
static_assert(sizeof(effect_transition_page) == 16U && alignof(effect_transition_page) == 8U);
static_assert(sizeof(effect_transition_curtain) == 24U && alignof(effect_transition_curtain) == 4U);
static_assert(sizeof(effect_transition_melt) == 12U && alignof(effect_transition_melt) == 4U);
static_assert(sizeof(effect_transition_genie) == 36U && alignof(effect_transition_genie) == 4U);
static_assert(sizeof(effect_transition_container) == 64U && alignof(effect_transition_container) == 16U);
static_assert(sizeof(effect_transition_morph) == 12U && alignof(effect_transition_morph) == 4U);
static_assert(sizeof(effect_transition_sand) == 40U && alignof(effect_transition_sand) == 8U);
static_assert(sizeof(effect_transition_shatter) == 72U && alignof(effect_transition_shatter) == 8U);
static_assert(sizeof(effect_transition) == 976U && alignof(effect_transition) == 16U && __builtin_offsetof(effect_transition, prisms) == 896U);

#undef COSTS

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

// --- [SHARED]

static inline float effect_transition_stepped(const float share, const uint32_t steps) {
    const float scaled = share * (float)steps;
    const uint32_t passed = (uint32_t)scaled;
    return steps > 0U ? (float)(passed + (scaled > (float)passed ? 1U : 0U)) / (float)steps : share;
}

static inline simd_float2 effect_transition_counted(const simd_float2 count, const simd_float2 extent) {
    const simd_float2 squared = {count.x, (float)(uint32_t)(count.x * extent.y / extent.x + 0.5F)};
    return count.y > 0.0F ? count : squared;
}

#ifndef __METAL_VERSION__

// --- [PRESETS] -------------------------------------------------------------------------

#define KEY_LAMP .direction = {-0.42F, -0.5F, 0.75F, 0.1F}, .color = {1.0F, 1.0F, 1.0F, 1.0F}
#define CENTERED .center = {0.5F, 0.5F}
#define CROSSING(start, end) .dissolve = {.leaving = {start, end}, .arriving = {start, end}}
#define GLASS_PANE(clearness) \
    .scene = { \
        .frame = {.side = 1.0F, .taps = 16U}, \
        .timing = {.shutter = {.seconds = 0.028F, .opening = 0.3F, .closing = 0.3F}, .seconds = 1.4F}, \
        .camera = {.perspective = 0.45F}, \
        .stock = {.back = {0.25F, 0.28F, 0.28F, 1.0F}, .edge = {0.72F, 0.86F, 0.82F, 0.5F}, .thickness = 0.006F, .roughness = 0.12F, .ior = 1.5F, .clarity = clearness, .bevel = 0.004F}, \
        .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.6F} \
    }
#define GLASS_WEB .toughness = 8.0F, .irregularity = 0.9F, .rupture = 0.12F, .hold = 0.35F, .settle = 0.05F, .reach = 0.35F, .tumble = 7.0F, .gravity = 9.81F, .depth = 0.12F

// --- [WIPES]

PRESET effect_transition effect_transition_crossfade = {.scene = {.timing = {.seconds = 0.4F}, .camera = {CENTERED, CROSSING(0.0F, 1.0F)}}};
PRESET effect_transition effect_transition_linear_wipe = {.scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .wipe = {CENTERED, .corners = 1.0F}, .fronts = {{.duration = 0.08F}}}};
PRESET effect_transition effect_transition_iris_wipe = {.scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .wipe = {CENTERED}, .fronts = {{.duration = 0.02F}}}};
PRESET effect_transition effect_transition_star_wipe = {
    .scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .wipe = {CENTERED, .angle = -0.9424778F, .corners = 5.0F, .inset = 0.55F}, .fronts = {{.duration = 0.02F}}}
};
PRESET effect_transition effect_transition_clock_wipe = {
    .scene = {.timing = {.seconds = 0.8F}, .front_count = 1U, .wipe = {CENTERED, .angle = -1.5707963F, .winding = 1.0F}, .fronts = {{.duration = 0.02F}}}
};
PRESET effect_transition effect_transition_spiral = {.scene = {.timing = {.seconds = 0.9F}, .front_count = 1U, .wipe = {CENTERED, .winding = 0.45F, .turns = 2.5F}, .fronts = {{.duration = 0.04F}}}};
PRESET effect_transition effect_transition_blinds = {.scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .wipe = {CENTERED, .corners = 1.0F, .repeats = 9.0F}, .fronts = {{.duration = 0.05F}}}};
PRESET effect_transition effect_transition_honeycomb = {
    .scene = {
        .timing = {.seconds = 0.8F},
        .front_count = 1U,
        .wipe = {CENTERED, .angle = 0.6F, .corners = 1.0F, .cell = 0.1F, .growth = 0.35F, .cell_corners = 6.0F, .hexagonal = 1U},
        .fronts = {{.duration = 0.02F}}
    }
};
PRESET effect_transition effect_transition_splinters = {
    .scene = {.timing = {.seconds = 0.8F}, .front_count = 1U, .wipe = {CENTERED, .angle = 0.4F, .corners = 1.0F, .scatter = 0.5F, .cell = 0.12F, .jitter = 1.0F}, .fronts = {{.duration = 0.06F}}}
};
PRESET effect_transition effect_transition_burn = {
    .scene = {
        .frame = {.side = 0.05F},
        .timing = {.seconds = 2.2F},
        .front_count = 2U,
        .wipe = {CENTERED, .angle = 0.5F, .corners = 1.0F, .roughness = 0.55F, .grain = 0.0125F},
        .fronts =
            {{.emission = {0.0F, 0.0F, 0.0F, 0.3F}, .stain = {0.05F, 0.025F, 0.012F, 1.0F}, .duration = 0.02F, .ahead = 0.08F, .behind = 0.06F},
                {.emission = {14.0F, 3.2F, 0.35F, 0.2F}, .duration = 0.008F, .lag = 0.05F, .ahead = 0.02F, .behind = 0.012F, .breakup = 0.7F, .grain = 0.002F, .relief = 0.0003F}},
        .stock = {.roughness = 0.6F, .ior = 1.5F},
        .light = {KEY_LAMP, .ambient = 0.5F, .shadow = 0.6F}
    }
};
PRESET effect_transition effect_transition_discharge = {
    .scene = {
        .timing = {.seconds = 1.8F},
        .front_count = 2U,
        .wipe = {.center = {0.5F, 1.0F}, .branches = 7.0F, .roughness = 0.5F, .grain = 0.07F, .growth = 0.45F},
        .fronts = {
            {.emission = {2.4F, 5.0F, 14.0F, 0.0F}, .stain = {0.08F, 0.05F, 0.04F, 0.9F}, .duration = 0.01F, .ahead = 0.015F, .behind = 0.05F},
            {.emission = {3.0F, 0.7F, 0.1F, 0.0F}, .duration = 0.01F, .lag = 0.12F, .behind = 0.02F}
        }
    }
};
PRESET effect_transition effect_transition_tear = {
    .scene = {
        .timing = {.seconds = 0.9F},
        .front_count = 1U,
        .wipe = {CENTERED, .angle = 0.25F, .corners = 1.0F, .roughness = 0.12F, .grain = 0.2F},
        .fronts = {{.emission = {0.85F, 0.83F, 0.79F, 1.0F}, .duration = 0.002F, .ahead = 0.012F, .breakup = 0.4F, .grain = 0.025F, .relief = 0.008F}},
        .stock = {.roughness = 0.9F, .ior = 1.5F},
        .light = {KEY_LAMP, .ambient = 0.5F, .shadow = 0.7F}
    }
};
PRESET effect_transition effect_transition_ink = {
    .scene = {
        .timing = {.seconds = 1.8F},
        .front_count = 2U,
        .wipe = {CENTERED, .roughness = 0.6F, .grain = 0.33F},
        .fronts = {{.stain = {0.02F, 0.02F, 0.05F, 1.0F}, .duration = 0.05F, .ahead = 0.04F, .behind = 0.2F}, {.duration = 0.18F, .lag = 0.16F}},
        .flow = {.turbulence = 0.022F, .eddy = 0.2F}
    }
};
PRESET effect_transition effect_transition_smoke = {
    .scene = {
        .timing = {.seconds = 1.6F},
        .front_count = 1U,
        .wipe = {CENTERED, .angle = -1.5707963F, .corners = 1.0F, .roughness = 0.75F, .grain = 0.33F},
        .fronts = {{.emission = {0.25F, 0.25F, 0.27F, 0.6F}, .duration = 0.3F, .ahead = 0.12F, .behind = 0.2F, .breakup = 0.6F, .grain = 0.2F}},
        .flow = {.turbulence = 0.045F, .eddy = 0.33F}
    }
};
PRESET effect_transition effect_transition_wind = {
    .scene = {
        .timing = {.seconds = 0.8F},
        .front_count = 1U,
        .wipe = {CENTERED, .corners = 1.0F, .roughness = 0.35F, .grain = 0.017F, .stretch = 16.0F},
        .fronts = {{.duration = 0.1F}},
        .flow = {.drift = {0.15F, 0.0F}, .streak = 0.006F, .unevenness = 1.0F}
    }
};
PRESET effect_transition effect_transition_meniscus = {
    .scene = {
        .timing = {.seconds = 0.9F},
        .front_count = 2U,
        .wipe = {CENTERED, .corners = 1.0F, .roughness = 0.1F, .grain = 0.33F, .smoothness = 1.0F},
        .fronts =
            {{.duration = 0.01F, .ahead = 0.04F, .refraction = 0.024F},
                {.emission = {0.5F, 0.55F, 0.6F, 0.0F}, .duration = 0.01F, .ahead = 0.04F, .behind = 0.04F, .refraction = -0.024F, .relief = 0.01F}},
        .stock = {.roughness = 0.08F, .ior = 1.5F},
        .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.4F}
    }
};
PRESET effect_transition effect_transition_sound_figure = {
    .scene = {.timing = {.seconds = 1.4F}, .front_count = 1U, .wipe = {CENTERED, .modes = {3.0F, 5.0F}, .roughness = 0.08F, .grain = 0.005F}, .fronts = {{.duration = 0.03F}}}
};
PRESET effect_transition effect_transition_swirl = {
    .scene = {.timing = {.seconds = 0.9F}, .front_count = 1U, .fronts = {{.duration = 1.0F}}, .flow = {CENTERED, .turn = 8.0F, .radius = 0.75F, .falloff = 2.0F}}
};

PRESET effect_transition effect_transition_displacement = {.scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .fronts = {{.duration = 1.0F}}, .flow = {.turbulence = 0.03F, .eddy = 0.125F}}};
PRESET effect_transition effect_transition_squeeze = {
    .scene = {.timing = {.seconds = 0.6F}, .front_count = 1U, .wipe = {CENTERED, .angle = -0.15F, .corners = 1.0F}, .fronts = {{.duration = 0.09F}}, .flow = {.drift = {-0.5F, 0.0F}}}
};
PRESET effect_transition effect_transition_closing_grid = {
    .scene = {
        .timing = {.seconds = 0.7F},
        .front_count = 1U,
        .wipe = {CENTERED, .angle = 0.7853982F, .corners = 1.0F, .cell = 0.03F, .growth = -0.7F, .cell_corners = 4.0F, .cell_angle = 0.7853982F},
        .fronts = {{.duration = 0.03F}}
    }
};
PRESET effect_transition effect_transition_rising_dust = {
    .scene = {
        .timing = {.seconds = 1.2F},
        .front_count = 1U,
        .wipe = {CENTERED, .angle = -1.5707963F, .corners = 1.0F, .roughness = 0.85F, .grain = 0.2F},
        .fronts = {{.duration = 0.1F}},
        .flow = {.turbulence = 0.04F, .eddy = 0.2F}
    }
};
PRESET effect_transition effect_transition_glass_clusters = {
    .scene = {
        .timing = {.seconds = 0.9F},
        .front_count = 2U,
        .wipe = {.guide = {.shape = {0.18F, 0.09F, 0.75F, 0.0F}, .kind = shader_coverage_kind_clusters}, CENTERED, .corners = 1.0F, .influence = 0.18F},
        .fronts = {{.duration = 0.08F, .ahead = 0.01F, .refraction = 0.011F}, {.emission = {0.25F, 0.25F, 0.25F, 0.25F}, .duration = 0.08F, .behind = 0.01F, .refraction = -0.011F}}
    }
};

// --- [CAMERAS]

PRESET effect_transition effect_transition_push = {.scene = {.timing = {.seconds = 0.5F}, .camera = {CENTERED, .travel = {1.0F, 0.0F}, .border = effect_transition_border_open}}};
PRESET effect_transition effect_transition_whip = {
    .scene = {
        .frame = {.taps = 24U}, .timing = {.shutter = {.seconds = 0.042F, .opening = 0.3F, .closing = 0.3F}, .seconds = 0.35F}, .camera = {CENTERED, .travel = {2.0F, 0.0F}, CROSSING(0.35F, 0.65F)}
    }
};
PRESET effect_transition effect_transition_zoom = {
    .scene = {.frame = {.taps = 24U}, .timing = {.shutter = {.seconds = 0.07F, .opening = 0.3F, .closing = 0.3F}, .seconds = 0.5F}, .camera = {CENTERED, CROSSING(0.325F, 0.675F), .zoom = 2.5F}}
};
PRESET effect_transition effect_transition_spin = {
    .scene = {
        .frame = {.taps = 24U}, .timing = {.shutter = {.seconds = 0.072F, .opening = 0.3F, .closing = 0.3F}, .seconds = 0.6F}, .camera = {CENTERED, CROSSING(0.35F, 0.65F), .zoom = 1.2F, .roll = 2.2F}
    }
};
PRESET effect_transition effect_transition_defocus = {
    .scene = {
        .frame = {.highlights = 3.0F, .taps = 48U},
        .timing = {.seconds = 0.7F},
        .camera = {CENTERED, CROSSING(0.3F, 0.7F), .iris = {.blades = 6, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F}, .defocus = 0.05F}
    }
};
PRESET effect_transition effect_transition_flash = {.scene = {.timing = {.seconds = 0.4F}, .camera = {CENTERED, CROSSING(0.375F, 0.625F), .exposure = 4.0F}}};
PRESET effect_transition effect_transition_dip = {.scene = {.timing = {.seconds = 0.8F}, .camera = {.veil = {0.0F, 0.0F, 0.0F, 1.0F}, CENTERED, CROSSING(0.5F, 0.5F)}}};
PRESET effect_transition effect_transition_light_leak = {.scene = {.timing = {.seconds = 0.8F}, .camera = {.veil = {6.0F, 1.6F, 0.25F, 0.85F}, CENTERED, CROSSING(0.3F, 0.7F), .exposure = 1.0F}}};
PRESET effect_transition effect_transition_pixelate = {.scene = {.timing = {.seconds = 0.6F}, .camera = {CENTERED, CROSSING(0.25F, 0.75F), .mosaic = 0.04F}}};
PRESET effect_transition effect_transition_glitch = {
    .scene = {.timing = {.delay = {0.0F, 0.06F, 0.12F}, .seconds = 0.4F}, .camera = {CENTERED, .travel = {1.0F, 0.0F}, .mosaic = 0.0055F, .border = effect_transition_border_open}}
};
PRESET effect_transition effect_transition_depth = {.scene = {.timing = {.seconds = 0.8F}, .camera = {CENTERED, .parallax = {0.075F, 0.0F}, CROSSING(0.0F, 1.0F), .steps = 24U}}};

// --- [MOVING_SHEETS]

PRESET effect_transition effect_transition_cube = {
    .scene =
        {.timing = {.seconds = 0.9F},
            .camera = {.perspective = 0.45F},
            .stock = {.edge = {0.1F, 0.1F, 0.1F, 1.0F}, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_prisms,
    .prisms = {.ground = {0.012F, 0.012F, 0.015F, 1.0F}, .count = {1.0F, 1.0F}, .angle = 3.1415927F, .turn = 1.5707963F, .recede = 0.55F, .mirror = 0.12F}
};
PRESET effect_transition effect_transition_cards = {
    .scene =
        {.timing = {.stagger = 0.5F, .ease = {1.0F, 1.0F}, .seconds = 1.1F},
            .camera = {.perspective = 0.5F},
            .wipe = {CENTERED, .angle = 0.5F, .corners = 1.0F},
            .stock = {.edge = {0.6F, 0.6F, 0.58F, 1.0F}, .thickness = 0.012F, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_prisms,
    .prisms = {.ground = {0.02F, 0.02F, 0.025F, 1.0F}, .count = {6.0F, 4.0F}, .turn = 3.1415927F, .lift = 0.12F}
};
PRESET effect_transition effect_transition_slats = {
    .scene =
        {.timing = {.stagger = 0.55F, .seconds = 1.0F},
            .camera = {.perspective = 0.3F},
            .wipe = {CENTERED, .corners = 1.0F},
            .stock = {.edge = {0.05F, 0.05F, 0.05F, 1.0F}, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_prisms,
    .prisms = {.ground = {0.02F, 0.02F, 0.02F, 1.0F}, .count = {9.0F, 1.0F}, .turn = 2.0943951F}
};
PRESET effect_transition effect_transition_doors = {
    .scene =
        {.frame = {.surround = {0.0F, 0.0F, 0.0F, 1.0F}},
            .timing = {.seconds = 1.0F},
            .camera = {.perspective = 0.55F},
            .stock = {.back = {0.2F, 0.12F, 0.07F, 1.0F}, .thickness = 0.02F, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_panels,
    .panels = {.count = 2.0F, .swing = 1.75F, .recede = 0.8F}
};
PRESET effect_transition effect_transition_folding_screen = {
    .scene =
        {.timing = {.seconds = 0.9F},
            .camera = {.perspective = 0.45F},
            .stock = {.back = {0.8F, 0.78F, 0.74F, 0.85F}, .thickness = 0.006F, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_panels,
    .panels = {.count = 6.0F}
};
PRESET effect_transition effect_transition_page_peel = {
    .scene =
        {.timing = {.seconds = 0.9F},
            .camera = {.perspective = 0.35F},
            .stock = {.back = {0.8F, 0.78F, 0.74F, 0.85F}, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_page,
    .page = {.corner = {1.0F, 1.0F}, .radius = 0.13F}
};
PRESET effect_transition effect_transition_book_page = {
    .scene =
        {.timing = {.seconds = 0.9F},
            .camera = {.perspective = 0.35F},
            .stock = {.back = {0.8F, 0.78F, 0.74F, 0.85F}, .roughness = 0.3F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_page,
    .page = {.corner = {1.0F, 1.0F}, .angle = 0.75F, .radius = 0.2F}
};
PRESET effect_transition effect_transition_drawn_curtain = {
    .scene = {.timing = {.seconds = 1.3F}, .camera = {.perspective = 0.4F}, .stock = {.roughness = 0.6F, .ior = 1.5F}, .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_curtain,
    .curtain = {.folds = 9.0F, .fullness = 5.0F, .irregularity = 0.8F, .sway = 0.25F, .leaves = 1U}
};
PRESET effect_transition effect_transition_stage_curtain = {
    .scene = {.timing = {.seconds = 1.6F}, .camera = {.perspective = 0.4F}, .stock = {.roughness = 0.6F, .ior = 1.5F}, .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.75F}},
    .geometry = effect_transition_geometry_curtain,
    .curtain = {.folds = 14.0F, .fullness = 5.0F, .irregularity = 0.8F, .sway = 0.2F, .leaves = 2U}
};
PRESET effect_transition effect_transition_melting_paint = {
    .scene = {.timing = {.seconds = 1.6F}, .stock = {.thickness = 0.02F, .roughness = 0.2F, .ior = 1.5F}, .light = {KEY_LAMP, .ambient = 0.4F, .shadow = 0.6F}},
    .geometry = effect_transition_geometry_melt,
    .melt = {.run = 0.17F, .unevenness = 1.4F, .stretch = 0.45F}
};
PRESET effect_transition effect_transition_dock = {
    .scene = {.timing = {.seconds = 0.5F}, .camera = {.dissolve = {.leaving = {0.85F, 1.0F}}}},
    .geometry = effect_transition_geometry_genie,
    .genie = {.into = {0.46F, 1.0F, 0.08F, 0.0F}, .near = {0.0F, 1.0F}, .far = {0.0F, 1.0F}}
};
PRESET effect_transition effect_transition_motion_morph = {
    .scene = {.timing = {.seconds = 0.8F}}, .geometry = effect_transition_geometry_morph, .morph = {.consistency = 0.015F, .strength = 1.0F, .longest = 0.4F}
};
PRESET effect_transition effect_transition_coarse_sand = {
    .scene =
        {.frame = {.side = 1.2F},
            .timing = {.stagger = 0.6F, .seconds = 1.2F},
            .wipe = {CENTERED, .angle = 0.4F, .corners = 1.0F, .roughness = 0.35F, .grain = 0.24F},
            .stock = {.roughness = 0.8F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.5F, .shadow = 0.6F}},
    .geometry = effect_transition_geometry_sand,
    .sand = {.wind = {1.6F, -0.2F}, .grain = 0.0022F, .gravity = 9.81F, .settling = 3.0F, .variety = 0.8F, .turbulence = 0.12F, .eddy = 0.35F, .clearing = 0.12F}
};
PRESET effect_transition effect_transition_dust = {
    .scene =
        {.frame = {.side = 1.2F},
            .timing = {.stagger = 0.62F, .seconds = 1.5F},
            .wipe = {CENTERED, .angle = 3.1415927F, .corners = 1.0F, .roughness = 0.4F, .grain = 0.3F},
            .stock = {.roughness = 0.9F, .ior = 1.5F},
            .light = {KEY_LAMP, .ambient = 0.7F, .shadow = 0.2F}},
    .geometry = effect_transition_geometry_sand,
    .sand = {.wind = {2.2F, -0.9F}, .grain = 0.0017F, .gravity = 9.81F, .settling = 0.25F, .variety = 1.0F, .turbulence = 0.35F, .eddy = 0.3F, .clearing = 0.3F}
};
PRESET effect_transition effect_transition_breaking_pane = {
    GLASS_PANE(0.0F),
    .geometry = effect_transition_geometry_shatter,
    .shatter = {.impact = {0.42F, 0.45F}, .energy = 1.6F, GLASS_WEB, .speed = 2.6F, .push = 0.55F, .steps = 1U, .shards = effect_transition_limit_shards}
};
PRESET effect_transition effect_transition_breaking_window = {
    GLASS_PANE(0.75F),
    .geometry = effect_transition_geometry_shatter,
    .shatter = {.impact = {0.65F, 0.35F}, .energy = 1.0F, GLASS_WEB, .speed = 2.6F, .push = 0.55F, .steps = 1U, .shards = effect_transition_limit_shards}
};
PRESET effect_transition effect_transition_blast = {
    GLASS_PANE(0.0F),
    .geometry = effect_transition_geometry_shatter,
    .shatter = {.impact = {0.5F, 0.8F}, .energy = 1.6F, GLASS_WEB, .speed = 4.0F, .push = -0.3F, .bounce = 0.4F, .steps = 48U, .shards = effect_transition_limit_shards}
};

#undef CENTERED
#undef CROSSING
#undef GLASS_PANE
#undef GLASS_WEB
#undef KEY_LAMP

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Farthest a place of the finished picture reads from itself, right and down, in the unit of the extent")

static inline packed_float2 effect_transition_reach(const effect_transition* _Nonnull transition, const packed_float2 extent) {
    const effect_transition_scene* const scene = &transition->scene;
    const effect_transition_camera* const camera = &scene->camera;
    const effect_transition_flow* const flow = &scene->flow;
    const float unit = __builtin_fminf(extent.x, extent.y) / (scene->frame.side > 0.0F ? scene->frame.side : 1.0F);
    const bool sheeted = transition->geometry != effect_transition_geometry_flat;
    const bool traveling = camera->travel.x != 0.0F || camera->travel.y != 0.0F || camera->zoom != 0.0F || camera->roll != 0.0F;
    const float refracted =
        __builtin_fabsf(scene->fronts[0].refraction) + __builtin_fabsf(scene->fronts[1].refraction) + __builtin_fabsf(scene->fronts[2].refraction) + __builtin_fabsf(scene->fronts[3].refraction);
    const float stirred = __builtin_fabsf(flow->advance) + flow->turbulence + flow->gradient + flow->gradient_width + flow->sampled + (flow->turn != 0.0F ? 2.0F * flow->radius : 0.0F);
    const float grouped = scene->wipe.influence > 0.0F && scene->wipe.guide.kind == shader_coverage_kind_light ? 1.5F * scene->wipe.cell : 0.0F;
    const float around = camera->defocus + camera->mosaic + refracted + stirred + grouped;
    const packed_float2 near = {
        __builtin_fminf(extent.x, unit * (around + __builtin_fabsf(flow->drift.x) + __builtin_fabsf(camera->parallax.x))),
        __builtin_fminf(extent.y, unit * (around + __builtin_fabsf(flow->drift.y) + __builtin_fabsf(camera->parallax.y)))
    };
    return sheeted || traveling ? extent : near;
}

MEANING("Widest place of a picture one pixel of the finished picture covers, in pixels of the extent, by which a host makes its mip levels. 1 where nothing shrinks")

static inline float effect_transition_footprint(const effect_transition* _Nonnull transition, const packed_float2 extent) {
    const effect_transition_scene* const scene = &transition->scene;
    const effect_transition_camera* const camera = &scene->camera;
    const float progress = scene->timing.progress;
    const float middle = 4.0F * progress * (1.0F - progress);
    const float unit = __builtin_fminf(extent.x, extent.y) / (scene->frame.side > 0.0F ? scene->frame.side : 1.0F);
    const float taps = __builtin_fmaxf((float)scene->frame.taps, 1.0F);
    const float blurred = unit * __builtin_fmaxf(camera->mosaic * effect_transition_stepped(middle, camera->mosaic_steps), camera->defocus * middle * __builtin_sqrtf(3.1415927F / taps));
    const float zoomed = __builtin_exp2f(__builtin_fmaxf(-camera->zoom * progress, camera->zoom * (1.0F - progress)));
    const float across = transition->container.from_rect.z + (transition->container.to_rect.z - transition->container.from_rect.z) * progress;
    const float down = transition->container.from_rect.w + (transition->container.to_rect.w - transition->container.from_rect.w) * progress;
    switch (transition->geometry) {
    case effect_transition_geometry_flat:
        return __builtin_fmaxf(blurred, 1.0F) * zoomed;
    case effect_transition_geometry_genie:
        return 1.0F / __builtin_fmaxf(1.0F + (transition->genie.into.z - 1.0F) * progress, 1.0F / __builtin_fmaxf(extent.x, extent.y));
    case effect_transition_geometry_container:
        return 1.0F / __builtin_fmaxf(__builtin_fmaxf(across, down), 1.0F / __builtin_fmaxf(extent.x, extent.y));
    case effect_transition_geometry_prisms:
        return 1.0F + camera->perspective * transition->prisms.recede * unit / __builtin_fminf(extent.x, extent.y) * middle;
    case effect_transition_geometry_panels:
        return 1.0F + camera->perspective * transition->panels.recede * unit / __builtin_fminf(extent.x, extent.y) * (1.0F - progress) * (1.0F - progress);
    case effect_transition_geometry_page:
    case effect_transition_geometry_curtain:
    case effect_transition_geometry_melt:
    case effect_transition_geometry_morph:
    case effect_transition_geometry_sand:
    case effect_transition_geometry_shatter:
        return 1.0F;
    }
}

MEANING("Passes that carry one picture into the next. Answers the bytes the plan takes, 0 for a transition it cannot carry")
[[gnu::nothrow]] size_t effect_transition_plan(
    const effect_transition* _Nonnull transition, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#pragma clang diagnostic pop

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
