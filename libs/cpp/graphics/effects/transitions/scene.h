#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/exposure.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/star_crack.h"
#include "graphics/shading/motion.h"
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
#define COSTS(taps, reads) enum : uint32_t { least_taps = taps, visits = reads };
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
    effect_transition_limit_sites = 682U,
    effect_transition_limit_parts = 3U,
    effect_transition_limit_corners = 8U,
    effect_transition_limit_visits = 32768U,
    effect_transition_limit_meetings = 67108864U,
    effect_transition_limit_tile = 32U,
    effect_transition_limit_lanes = 32U
} effect_transition_limit;

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_role : uint32_t {
    effect_transition_role_first MEANING("Picture that leaves, stored as the frame says"),
    effect_transition_role_second MEANING("Picture that arrives"),
    effect_transition_role_motion
    MEANING("Motion the flow carries places along, as the scene says of it: a clip's flow, a renderer's vectors, a fluid or a stroke. One picture of it serves both ways"),
    effect_transition_role_returning MEANING("Motion read by the second picture, where it has one of its own back to the first"),
    effect_transition_role_first_depth MEANING("Depth of the first picture from 0 at its nearest point to 1, in red, for the parallax"),
    effect_transition_role_second_depth,
    effect_transition_role_guide MEANING("Moment in red, or for a ranked outline its distance along as a share, piece number, start and end in RGBA"),
    effect_transition_role_shards MEANING("Convex parts of the shards a pane breaks into, as effect_transition_shard, for the dust at a crack or a mesh of each"),
    effect_transition_role_poses MEANING("Where each part stands and how it moves after the last strike, as effect_transition_shard_pose"),
    effect_transition_role_picture MEANING("The finished picture"),
    effect_transition_role_arrival
    MEANING("Share of the transition at which each place starts to change, how fast that share rises to the right and down in one meter, and the number of the piece the "
            "place belongs to, 0 for none, for whatever follows the change"),
    effect_transition_role_density
    MEANING("Share of its sites a crazed pane keeps at each place, in red: small shards where it is 1, large ones where it is near 0. A field writes it once, as it stands when the pane breaks"),
    effect_transition_role_labels MEANING("Body numbers 1 through 1024 in red, zero empty. These replace sites and radial cracks. Up to 1024 rectangular parts in reading order"),
    effect_transition_role_transmitted MEANING("Light and film coverage from imaging_film_burn_role_transmitted. On a flat sheet the second picture replaces the bare lamp in holes"),
    effect_transition_role_played MEANING("Premultiplied light from imaging_video_role_seen without a display, with open_lines. On a flat sheet the second picture fills lost lines")
} effect_transition_role;

// --- [PICTURES]

typedef struct SUBJECT(motion) effect_transition_frame {
    simd_float4 surround TINT("Light beside a picture that does not fill the frame, linear and premultiplied") USUAL(0.0F, 1.0F);
    packed_float4 window PARAMETER(
        parameter_unit_one, -INFINITY, INFINITY, "Rectangle of the output the pictures fill, as origin and size in shares of it, beside which the output stays clear. Empty for the whole output")
        USUAL(0.0F, 1.0F);
    shading_color_pixel source SUPPLIED("Form of the first picture. One with mip levels is linear and premultiplied");
    shading_color_pixel destination SUPPLIED("Form of the second picture");
    shading_color_pixel output SUPPLIED("Form of the finished one");
    shading_picture_fit fit MEANING("How a picture of another shape meets the frame");
    float side PARAMETER(parameter_unit_meter, 0.0F, 1000.0F, "Length of the short side, which every other length is measured against. 0 for one meter") USUAL(0.02F, 10.0F);
    float highlights PARAMETER(parameter_unit_one, 0.0F, __FLT_MAX__, "Weight brighter light gains in a blur, per unit of luminance") USUAL(0.0F, 4.0F);
    uint32_t taps PARAMETER(parameter_unit_one, 1U, effect_transition_limit_taps, "Moments and lens points one pixel averages") USUAL(1U, 32U);
    uint32_t seed SEED("Draw of every random choice");
    uint32_t index SUPPLIED("Number of the shown frame, so noise moves between frames");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0U, 1U, "Runs the change from right to left, with the pictures upright");
    uint32_t reserved[3];
} effect_transition_frame;

typedef struct SUBJECT(motion) effect_transition_timing {
    float progress PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition done, eased by the host. 0 is the first picture and 1 the second") SUPPLIED("Moment shown");
    float rate PARAMETER(parameter_unit_per_second, -__FLT_MAX__, __FLT_MAX__, "Change of progress in a second at this moment, which motion blur follows. 0 at rest") SUPPLIED("Pace of that moment");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the transition the last piece waits, where the picture moves in pieces");
    packed_float2 ease PARAMETER(parameter_unit_one, -2.0F, 1.0F, "How far each place slows as it starts and ends its own change. 0 is even, 1 comes to rest, below 0 rushes");
    packed_float3 delay PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Start of red, green and blue, in shares of the transition");
    imaging_shutter shutter MEANING("Exposure around progress");
    float seconds PARAMETER(parameter_unit_second, 0.0F, 3600.0F, "Length of the transition") USUAL(0.1F, 5.0F);
} effect_transition_timing;

// --- [CAMERA]

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_border : uint32_t { effect_transition_border_mirrored, effect_transition_border_open } effect_transition_border;

typedef struct SUBJECT(motion) effect_transition_dissolve {
    packed_float2 leaving PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the first picture fading out, in shares of the transition. Both 0 to keep it");
    packed_float2 arriving PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the second picture fading in. Both 0 for one that waits behind the first");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the dissolve printed in optical density instead of linear light");
} effect_transition_dissolve;

typedef struct SUBJECT(motion) effect_transition_camera {
    simd_float4 veil TINT("Linear light the pictures pass through at the middle, with its share in alpha") USUAL(0.0F, 1.0F);
    packed_float2 center PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Point a zoom and a roll hold still, in shares of the frame");
    packed_float2 travel PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Path of the camera across the transition, in frames. 1 lays the pictures side by side");
    packed_float2 parallax PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Shift of the nearest point across the transition, right and down, where the pictures have depth") USUAL(-0.2F, 0.2F);
    effect_transition_dissolve dissolve;
    imaging_iris iris;
    float perspective PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    float zoom PARAMETER(parameter_unit_stop, -8.0F, 8.0F, "Doublings of size across the transition");
    float roll PARAMETER(parameter_unit_radian, -64.0F, 64.0F, "Turn of the camera across the transition");
    float defocus PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the blur at the middle") USUAL(0.0F, 0.1F);
    float focus PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Plane in focus, in front of the sheet when positive. Depth pictures run from the sheet back by one short side");
    float exposure PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Exposure gained at the middle");
    float mosaic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Pitch of the sensor at the middle. Below one pixel keeps every pixel") USUAL(0.0F, 0.1F);
    uint32_t mosaic_steps PARAMETER(parameter_unit_one, 0U, 64U, "Sizes that pitch steps through on its way to the middle. 0 for an even change");
    uint32_t steps PARAMETER(parameter_unit_one, 4U, effect_transition_limit_steps, "Depths each ray visits for the parallax");
    effect_transition_border border MEANING("What the camera sees beside a picture");
} effect_transition_camera;

// --- [CHANGE]

typedef struct SUBJECT(motion) effect_transition_wipe {
    simd_float2 center PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Point the wipe grows from, in shares of the frame") USUAL(0.0F, 1.0F);
    simd_float2 modes PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Half waves of a standing wave across and down the short side. Above 0 the wipe gathers on its still lines");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading of the first side, and the ray a turn starts from where its center lies inside the frame")
        USUAL(-3.1415927F, 3.1415927F);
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
    float cell_angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading of the first side of that hole") USUAL(-3.1415927F, 3.1415927F);
    float influence PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the guide against the outline");
    packed_float2 light PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light of the first picture, by its sRGB level, that changes first and last. Equal numbers read the guide picture instead");
    uint32_t hexagonal PARAMETER(parameter_unit_one, 0U, 1U, "Six-sided pieces in place of squares");
    uint32_t inverted PARAMETER(parameter_unit_one, 0U, 1U, "Runs the wipe from its end");
    uint32_t ranked PARAMETER(parameter_unit_one, 0U, 1U, "Read the guide by distance along each outline between its own start and end, keeping its piece number");
    float speed PARAMETER(parameter_unit_meter_per_second,
        0.0F,
        100.0F,
        "Speed of the outline across the print, setting the duration. With cells it sets the spread from each site within the stated seconds. Zero keeps the stated seconds and whole pieces");
    float drift PARAMETER(parameter_unit_one, -0.25F, 0.25F, "Drift along the grain as a fraction of the spread speed there");
} effect_transition_wipe;

typedef struct SUBJECT(motion) effect_transition_front {
    simd_float4 emission TINT("Linear light at the front, with the share of the picture it hides in alpha") USUAL(0.0F, 16.0F);
    simd_float4 stain COLOR("Color light keeps passing the changed picture, with its amount in alpha");
    float duration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition one place takes to change");
    float lag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition this front trails the one before");
    float ahead PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition its light arrives early");
    float behind PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the transition it takes to cool");
    float breakup PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far noise breaks up its light");
    float grain PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of the largest features of that noise. 0 for one pixel") USUAL(0.002F, 1.0F);
    float refraction PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Shift of the picture this front changes, toward what it has yet to reach") USUAL(-0.05F, 0.05F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Height the sheet stands at the edge the last front opens") USUAL(0.0F, 0.03F);
} effect_transition_front;

typedef struct SUBJECT(motion) effect_transition_flow {
    simd_float2 drift PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Travel of a place while it changes, right and down");
    simd_float2 center PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Eye of the vortex, in shares of the frame");
    float streak PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of the streaks along the drift. 0 for none") USUAL(0.0F, 0.1F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the travel between streaks");
    float advance PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Travel ahead of the front");
    float turbulence PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Farthest eddies carry a place") USUAL(0.0F, 0.1F);
    float eddy PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Size of an eddy. 0 for one pixel") USUAL(0.02F, 1.0F);
    float gradient PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Travel up the light of the pictures") USUAL(0.0F, 0.1F);
    float gradient_width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which that light is compared") USUAL(0.0F, 0.05F);
    float carried PARAMETER(parameter_unit_one, -64.0F, 64.0F, "Share of the motion between the pictures a place is carried along. 1 morphs one into the other") USUAL(0.0F, 2.0F);
    float consistency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Disagreement of the motions there and back at which trust in them ends, in frames. 0 to trust any") USUAL(0.0F, 0.1F);
    float longest PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Longest motion followed, in frames. 0 for any");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Turn of the travel by eddies, by light and by motion") USUAL(-3.1415927F, 3.1415927F);
    float turn PARAMETER(parameter_unit_radian, -64.0F, 64.0F, "Turn at the eye of the vortex");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Radius of the vortex");
    float falloff PARAMETER(parameter_unit_one, 0.1F, 16.0F, "Power by which the vortex slows toward its rim");
} effect_transition_flow;

// --- [MATTER]

typedef struct SUBJECT(relief) effect_transition_stock {
    simd_float4 back COLOR("Back of the sheet, linear, with the share it hides of the picture shining through");
    simd_float4 edge COLOR("Color of the cut edge, linear, which glass gives the light it lets through, with its share on chipped rims in alpha");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the sheet, the pane or the wet film") USUAL(0.0F, 0.05F);
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Polish of the surface");
    float ior PARAMETER(parameter_unit_one, 1.0F, 3.0F, "Refractive index of the surface. 1 reflects nothing");
    float clarity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a cracked pane lets through, bent by its thickness");
    float bevel PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Width of the chipped rim along each crack") USUAL(0.0F, 0.01F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Excursion of a torn edge or a chipped rim");
    float fiber PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Scale of a torn fiber or chip, down to one pixel");
    uint32_t reserved;
} effect_transition_stock;

typedef struct SUBJECT(light) effect_transition_light {
    simd_float4 direction PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Toward the lamp (right, down, viewer), with its angular radius in radians in w") USUAL(-1.0F, 1.0F);
    simd_float4 color TINT("Light of the lamp in highlights, linear") USUAL(0.0F, 1.0F);
    float ambient PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light arriving from all around");
    float shadow PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of cast and contact shadows");
    uint32_t reserved[2];
} effect_transition_light;

// --- [SCENE]

typedef struct SUBJECT(motion) effect_transition_scene {
    effect_transition_frame frame;
    effect_transition_timing timing;
    uint32_t front_count COUNTS("fronts");
    effect_transition_camera camera;
    effect_transition_wipe wipe MEANING("When each place changes");
    effect_transition_flow flow MEANING("Where a place moves while a front changes it");
    effect_transition_front fronts MEANING("What passes over a place in turn, on whatever sheet bears the first picture: chars, glows, wets, freezes, opens. The last one opens what lies behind it")
    [effect_transition_limit_fronts];
    shading_motion_field motion SUPPLIED("What the vectors of the picture of motion mean. The whole transition is one second of their clip. A span of 0 for no motion");
    shading_motion_field returning SUPPLIED("The same for the motion the second picture reads");
    effect_transition_stock stock MEANING("What the first picture is printed on, whatever moves it");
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
    effect_transition_geometry_shatter
} effect_transition_geometry;

typedef enum __attribute__((enum_extensibility(closed))) effect_transition_edge : uint32_t {
    effect_transition_edge_bottom,
    effect_transition_edge_left,
    effect_transition_edge_top,
    effect_transition_edge_right
} effect_transition_edge;

typedef struct SUBJECT(form) effect_transition_prisms {
    simd_float4 ground COLOR("Wall and floor behind the prisms, linear, clear at alpha 0");
    simd_float2 count PARAMETER(parameter_unit_one, 0.0F, effect_transition_limit_prisms, "Prisms across and down, in rows that follow the angle. 0 down for square ones");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading each prism turns toward") USUAL(-3.1415927F, 3.1415927F);
    float turn PARAMETER(parameter_unit_radian, 0.1F, 3.1415927F, "Angle between the pictures: a quarter turn is a cube, a half turn a card");
    float lift PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Rise toward the eye halfway") USUAL(0.0F, 1.0F);
    float recede PARAMETER(parameter_unit_meter, 0.0F, 400.0F, "Retreat from the eye halfway") USUAL(0.0F, 2.0F);
    float mirror PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the floor returns straight on") USUAL(0.0F, 0.2F);
    uint32_t reserved;
    COSTS(4U, 384U)
} effect_transition_prisms;

typedef struct SUBJECT(form) effect_transition_panels {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading the panels close toward") USUAL(-3.1415927F, 3.1415927F);
    float count PARAMETER(parameter_unit_one, 1.0F, effect_transition_limit_folds, "Folds of a screen, or leaves of a door, which has 1 or 2");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Turn of a door leaf about its outer edge, at least a quarter turn to leave the frame. 0 folds a screen");
    float recede PARAMETER(parameter_unit_meter, 0.0F, 400.0F, "Distance the second picture starts behind the panels") USUAL(0.0F, 2.0F);
    uint32_t folded PARAMETER(parameter_unit_one, 0U, 1U, "Fold the half toward the heading over its mate about the middle crease");
    COSTS(4U, 192U)
} effect_transition_panels;

typedef struct SUBJECT(form) effect_transition_page {
    simd_float2 corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Corner lifted first, in shares of the frame");
    float angle PARAMETER(parameter_unit_radian, -1.5707963F, 1.5707963F, "Turn of the peel away from the opposite corner");
    float radius PARAMETER(parameter_unit_meter, 0.0001F, 100.0F, "Radius of the curl") USUAL(0.01F, 0.5F);
    COSTS(4U, 8U)
} effect_transition_page;

typedef struct SUBJECT(form) effect_transition_curtain {
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Heading the cloth is drawn toward") USUAL(-3.1415927F, 3.1415927F);
    float folds PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Folds across the cloth");
    float fullness PARAMETER(parameter_unit_one, 1.1F, 16.0F, "Width of the cloth over the width it gathers to");
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of width and depth between folds");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance the hem trails the rail") USUAL(0.0F, 0.5F);
    uint32_t leaves PARAMETER(parameter_unit_one, 1U, 2U, "1 draws the cloth to one side, 2 parts it in the middle");
    COSTS(4U, 384U)
} effect_transition_curtain;

typedef struct SUBJECT(motion) effect_transition_melt {
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width of a run. 0 for one pixel") USUAL(0.01F, 1.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Extra speed of the fastest run");
    float stretch PARAMETER(parameter_unit_one, 0.0F, 0.9F, "How far the lower part runs ahead of the upper");
    uint32_t torn PARAMETER(parameter_unit_one, 0U, 1U, "Each run falls as a strip of paper, with matching torn edges");
    COSTS(4U, 4U)
} effect_transition_melt;

typedef struct SUBJECT(motion) effect_transition_genie {
    packed_float4 into PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Rectangle the picture is drawn into, as origin and size in shares of the frame, which can lie outside it") USUAL(0.0F, 1.0F);
    packed_float2 near PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the side by the edge moving and narrowing, in shares of the transition");
    packed_float2 far PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Start and end of the opposite side following it");
    effect_transition_edge edge MEANING("Edge the picture leaves through");
    float kept PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that rectangle's depth the picture still fills at the end. 0 draws it into the edge, 1 lands it there whole");
    COSTS(1U, 2U)
} effect_transition_genie;

typedef struct SUBJECT(form) effect_transition_container {
    simd_float4 from_rect PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Origin and size at the start, in shares of the frame") USUAL(0.0F, 1.0F);
    simd_float4 to_rect PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Origin and size at the end, in shares of the frame") USUAL(0.0F, 1.0F);
    simd_float4 shadow COLOR("Linear color of the shadow, with its depth in alpha");
    float from_radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Corner at the start") USUAL(0.0F, 0.5F);
    float to_radius PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Corner at the end") USUAL(0.0F, 0.5F);
    float shadow_feather PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Softness of the shadow") USUAL(0.0F, 0.2F);
    uint32_t drawn PARAMETER(parameter_unit_one, 0U, 1U, "Use signed distances to the two drawn boundaries in the guide's red and green, negative inside, in shares of the short side of the box");
    COSTS(1U, 2U)
} effect_transition_container;

typedef struct SUBJECT(motion) effect_transition_shatter {
    field_star_crack cracks
        MEANING("How the pane cracks about the place it is struck, from the middle of the frame. Every crack runs to the edge. With no number of them stated, the energy decides it");
    uint32_t sites PARAMETER(
        parameter_unit_one, 0U, effect_transition_limit_sites, "Shards the pane crazes into all over, each around a site of its own, as toughened glass does. 0 for the cracks around the blow")
        USUAL(16U, 400U);
    float evenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How evenly those sites lie, from chance to a grid");
    float concentration PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far they draw in to the place struck, which leaves small shards there and large ones far away");
    float energy PARAMETER(parameter_unit_joule, 0.0F, 1000.0F, "Energy of the blow that goes into cracks. More of it makes more and smaller pieces") USUAL(0.2F, 5.0F);
    float toughness PARAMETER(parameter_unit_joule_per_square_meter, 0.1F, 10000.0F, "Energy a square meter of crack takes. 8 for glass, 100 for acrylic") USUAL(4.0F, 200.0F);
    float time_scale PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Seconds of fracture and flight in one second of playback. Zero keeps real time");
    float crack_speed PARAMETER(parameter_unit_meter_per_second, 0.0F, 10000.0F, "Speed of the crack from the blow. Zero uses the rupture share");
    float rupture PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of the transition the cracks take to reach the farthest corner");
    float hold PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Longest share of the transition a cracked piece still clings");
    float settle PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Angle by which clinging pieces lean once cracked");
    float reach PARAMETER(parameter_unit_meter, 0.001F, 100.0F, "Distance from the point struck over which the speed of the pieces halves");
    float tumble PARAMETER(parameter_unit_radian_per_second, 0.0F, 100.0F, "Fastest turning of a piece");
    float gravity PARAMETER(parameter_unit_meter_per_second_squared, 0.0F, 100.0F, "Pull downward during flight");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance of the second picture behind the pane");
    float speed PARAMETER(parameter_unit_meter_per_second, 0.0F, 100.0F, "Speed of the pieces at the point struck");
    float push PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Share of the speed toward the viewer, the rest leaving along the pane");
    float bounce PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Speed pieces keep after they strike each other");
    uint32_t steps PARAMETER(parameter_unit_one, 1U, effect_transition_limit_steps, "Moments of the flight at which pieces can strike each other, where they bounce");
    COSTS(4U, 64U)
} effect_transition_shatter;

// --- [TRANSITION]

typedef struct effect_transition {
    effect_transition_scene scene;
    effect_transition_geometry geometry MEANING("How the sheet that bears the first picture moves");
    uint32_t reserved[3];

    union __attribute__((swift_attr("BitwiseCopyable"))) {
        effect_transition_prisms prisms;
        effect_transition_panels panels;
        effect_transition_page page;
        effect_transition_curtain curtain;
        effect_transition_melt melt;
        effect_transition_genie genie;
        effect_transition_container container;
        effect_transition_shatter shatter;
    };
} effect_transition;

static_assert(sizeof(effect_transition_frame) == 96U && alignof(effect_transition_frame) == 16U);
static_assert(sizeof(effect_transition_timing) == 60U && alignof(effect_transition_timing) == 4U);
static_assert(sizeof(effect_transition_dissolve) == 20U && alignof(effect_transition_dissolve) == 4U);
static_assert(sizeof(effect_transition_camera) == 144U && alignof(effect_transition_camera) == 16U);
static_assert(sizeof(effect_transition_wipe) == 120U && alignof(effect_transition_wipe) == 8U);
static_assert(sizeof(effect_transition_front) == 64U && alignof(effect_transition_front) == 16U);
static_assert(sizeof(effect_transition_flow) == 72U && alignof(effect_transition_flow) == 8U);
static_assert(sizeof(effect_transition_stock) == 64U && alignof(effect_transition_stock) == 16U);
static_assert(sizeof(effect_transition_light) == 48U && alignof(effect_transition_light) == 16U);
static_assert(sizeof(effect_transition_scene) == 928U && alignof(effect_transition_scene) == 16U);
static_assert(sizeof(effect_transition_prisms) == 48U && alignof(effect_transition_prisms) == 16U);
static_assert(sizeof(effect_transition_panels) == 20U && alignof(effect_transition_panels) == 4U);
static_assert(sizeof(effect_transition_page) == 16U && alignof(effect_transition_page) == 8U);
static_assert(sizeof(effect_transition_curtain) == 24U && alignof(effect_transition_curtain) == 4U);
static_assert(sizeof(effect_transition_melt) == 16U && alignof(effect_transition_melt) == 4U);
static_assert(sizeof(effect_transition_genie) == 40U && alignof(effect_transition_genie) == 4U);
static_assert(sizeof(effect_transition_container) == 64U && alignof(effect_transition_container) == 16U);
static_assert(sizeof(effect_transition_shatter) == 140U && alignof(effect_transition_shatter) == 4U);
static_assert(sizeof(effect_transition) == 1088U && alignof(effect_transition) == 16U && __builtin_offsetof(effect_transition, prisms) == 944U);

#undef COSTS

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline float effect_transition_stepped(const float share, const uint32_t steps) {
    const float scaled = share * STATIC_CAST(float, steps);
    const uint32_t passed = STATIC_CAST(uint32_t, scaled);
    return steps > 0U ? STATIC_CAST(float, passed + (scaled > STATIC_CAST(float, passed) ? 1U : 0U)) / STATIC_CAST(float, steps) : share;
}

#ifndef __METAL_VERSION__

[[gnu::nothrow]]
MEANING("Seconds for the outline to cross the given frame at its speed, including the time each front takes. With cells or zero speed, the stated seconds") float effect_transition_duration(
    const effect_transition_scene* _Nonnull scene, float width, float height);

MEANING("Farthest a place of the finished picture reads from itself, right and down, in the unit of the extent") static inline packed_float2 effect_transition_reach(
    const effect_transition* _Nonnull transition, const packed_float2 extent) {
    const effect_transition_scene* const scene = &transition->scene;
    const effect_transition_camera* const camera = &scene->camera;
    const effect_transition_flow* const flow = &scene->flow;
    const float unit = __builtin_fminf(extent.x, extent.y) / (scene->frame.side > 0.0F ? scene->frame.side : 1.0F);
    const bool sheeted = transition->geometry != effect_transition_geometry_flat;
    const bool traveling = camera->travel.x != 0.0F || camera->travel.y != 0.0F || camera->zoom != 0.0F || camera->roll != 0.0F || flow->carried != 0.0F;
    const float refracted =
        __builtin_fabsf(scene->fronts[0].refraction) + __builtin_fabsf(scene->fronts[1].refraction) + __builtin_fabsf(scene->fronts[2].refraction) + __builtin_fabsf(scene->fronts[3].refraction);
    const float stirred = __builtin_fabsf(flow->advance) + flow->turbulence + flow->gradient + flow->gradient_width + (flow->turn != 0.0F ? 2.0F * flow->radius : 0.0F);
    const float grouped = scene->wipe.influence > 0.0F && __builtin_fabsf(scene->wipe.light.y - scene->wipe.light.x) > 0.0F ? 1.5F * scene->wipe.cell : 0.0F;
    const float opening = camera->defocus * (1.0F + camera->iris.play) / (camera->iris.squeeze > 0.0F ? __builtin_fminf(camera->iris.squeeze, 1.0F) : 1.0F);
    const float around = opening * (1.0F + __builtin_fabsf(camera->focus) * unit / __builtin_fminf(extent.x, extent.y)) + camera->mosaic + refracted + stirred + grouped;
    const packed_float2 near = {
        __builtin_fminf(extent.x, unit * (around + __builtin_fabsf(flow->drift.x) + __builtin_fabsf(camera->parallax.x))),
        __builtin_fminf(extent.y, unit * (around + __builtin_fabsf(flow->drift.y) + __builtin_fabsf(camera->parallax.y)))
    };
    return sheeted || traveling ? extent : near;
}

MEANING("Widest place of a picture one pixel of the finished picture covers, in pixels of the extent, by which a host makes its mip levels. 1 where nothing shrinks") static inline float
effect_transition_footprint(const effect_transition* _Nonnull transition, const packed_float2 extent) {
    const effect_transition_scene* const scene = &transition->scene;
    const effect_transition_camera* const camera = &scene->camera;
    const float progress = scene->timing.progress;
    const float middle = 4.0F * progress * (1.0F - progress);
    const float side = scene->frame.side > 0.0F ? scene->frame.side : 1.0F;
    const float unit = __builtin_fminf(extent.x, extent.y) / side;
    const float taps = __builtin_fmaxf(STATIC_CAST(float, scene->frame.taps), 1.0F);
    const float blurred = unit * __builtin_fmaxf(camera->mosaic * effect_transition_stepped(middle, camera->mosaic_steps), camera->defocus * middle * __builtin_sqrtf(3.1415927F / taps));
    const float zoomed = __builtin_exp2f(__builtin_fmaxf(-camera->zoom * progress, camera->zoom * (1.0F - progress)));
    const float across = transition->container.from_rect.z + (transition->container.to_rect.z - transition->container.from_rect.z) * progress;
    const float down = transition->container.from_rect.w + (transition->container.to_rect.w - transition->container.from_rect.w) * progress;
    const effect_transition_genie* const genie = &transition->genie;
    const bool sideways = genie->edge == effect_transition_edge_left || genie->edge == effect_transition_edge_right;
    const float narrowed = 1.0F + ((sideways ? genie->into.w : genie->into.z) - 1.0F) * progress;
    const float shortened = genie->kept > 0.0F ? 1.0F + (genie->kept * (sideways ? genie->into.z : genie->into.w) - 1.0F) * progress : 1.0F;
    switch (transition->geometry) {
    case effect_transition_geometry_flat:
        return __builtin_fmaxf(blurred, 1.0F) * zoomed;
    case effect_transition_geometry_genie:
        return 1.0F / __builtin_fmaxf(__builtin_fminf(narrowed, shortened), 1.0F / __builtin_fmaxf(extent.x, extent.y));
    case effect_transition_geometry_container:
        return 1.0F / __builtin_fmaxf(__builtin_fmaxf(across, down), 1.0F / __builtin_fmaxf(extent.x, extent.y));
    case effect_transition_geometry_prisms:
        return 1.0F + camera->perspective * transition->prisms.recede / side * middle;
    case effect_transition_geometry_panels:
        return 1.0F + camera->perspective * transition->panels.recede / side * (1.0F - progress) * (1.0F - progress);
    case effect_transition_geometry_page:
    case effect_transition_geometry_curtain:
    case effect_transition_geometry_melt:
    case effect_transition_geometry_shatter:
        return 1.0F;
    }
}

[[gnu::nothrow]] MEANING("Passes that carry one picture into the next. Answers the bytes the plan takes, 0 for a transition it cannot carry") size_t effect_transition_plan(
    const effect_transition* _Nonnull transition, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif
