#pragma once

#ifdef __METAL_VERSION__
#include <metal_stdlib>
#else
#include <stdint.h>
#endif

#include "coverage.h"
#include "graphics/imaging/camera/aperture.h"
#include "graphics/imaging/camera/motion_blur.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

#ifdef __METAL_VERSION__
struct Transition_location;
#define TRANSITION(taps, reads) \
    enum : uint { least_taps = taps, visits = reads, slabs = 0U }; \
    template <typename Pictures> \
    auto operator()(const Transition_location at, const Pictures pictures) const->float4;
#define SHARED_TRANSITION(taps, reads) \
    TRANSITION(taps, reads) \
    template <typename Shots, typename Pictures> \
    auto exposed(const Shots shots, const Pictures pictures) const -> metal::float2x4;
#else
#define TRANSITION(taps, reads)
#define SHARED_TRANSITION(taps, reads)
#endif

// --- [FRAME]

typedef enum __attribute__((enum_extensibility(open))) shader_transition_limit : uint32_t {
    shader_transition_limit_taps = 256U,
    shader_transition_limit_steps = 256U,
    shader_transition_limit_folds = 64U,
    shader_transition_limit_prisms = 512U,
    shader_transition_limit_shards = 1024U,
    shader_transition_limit_corners = 8U,
    shader_transition_limit_visits = 32768U,
    shader_transition_limit_meetings = 67108864U,
    shader_transition_limit_tile = 32U
} shader_transition_limit;

enum { shader_transition_lanes = 32U, shader_prism_samples = 4U };

typedef enum __attribute__((enum_extensibility(closed))) shader_picture_fit : uint32_t { shader_picture_fit_stretched, shader_picture_fit_contained, shader_picture_fit_covering } shader_picture_fit;

typedef struct shader_transition_frame {
    simd_float4 surround MEANING("Light beside a picture that does not fill the frame, linear and premultiplied");
    metal_shutter shutter MEANING("Exposure around progress. Its interval is the length of the transition in seconds");
    float progress PARAMETER("1", 0.0F, 1.0F, "Time through the transition, eased by the host. 0 is the first picture and 1 the second");
    metal_pixel_encoding source MEANING("Form of the first picture. One with mip levels is linear and premultiplied");
    metal_pixel_encoding destination;
    metal_pixel_encoding output;
    packed_float3 delay PARAMETER("1", 0.0F, 0.95F, "Start of red, green and blue, in shares of the transition");
    float highlights PARAMETER("1", 0.0F, __FLT_MAX__, "Weight brighter light gains in a blur, per unit of luminance") USUAL(0.0F, 4.0F);
    shader_picture_fit fit MEANING("How a picture of another shape meets the frame");
    uint32_t taps PARAMETER("1", 1U, 256U, "Moments and lens points one pixel averages") USUAL(1U, 32U);
    uint32_t seed MEANING("Draw of every random choice");
    uint32_t index MEANING("Number of the shown frame, so noise moves between frames");
    uint32_t reserved[2];
} shader_transition_frame;

typedef struct shader_transition_light {
    simd_float4 direction MEANING("Toward the lamp (right, down, viewer), with its angular radius in radians in w");
    simd_float4 color MEANING("Light of the lamp in highlights, linear");
    float ambient PARAMETER("1", 0.0F, 1.0F, "Share of the light arriving from all around");
    float roughness PARAMETER("1", 0.02F, 1.0F, "Polish of the surface");
    float ior PARAMETER("1", 1.0F, 3.0F, "Refractive index of the surface. 1 reflects nothing");
    float shadow PARAMETER("1", 0.0F, 1.0F, "Depth of cast and contact shadows");
} shader_transition_light;

static_assert(sizeof(shader_transition_frame) == 112U && alignof(shader_transition_frame) == 16U);
static_assert(sizeof(shader_transition_light) == 48U && alignof(shader_transition_light) == 16U);

// --- [ORDERS]

typedef struct shader_order {
    shader_coverage coverage MEANING("Any coverage, white changing last");
    simd_float2 center PARAMETER("1", 0.0F, 1.0F, "Point the order grows from, in shares of the frame");
    simd_float2 modes PARAMETER("1", 0.0F, 32.0F, "Half waves of a standing wave across and down the short side. Above 0 the order gathers on its still lines");
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading of the first side, and the ray a turn starts from where its center lies inside the frame");
    float corners PARAMETER("1", 0.0F, 64.0F, "Sides of the outline that grows. 0 is a circle, 1 a straight edge, 2 a slit, 4 a diamond or a square");
    float inset PARAMETER("1", 0.0F, 0.95F, "How far those sides draw in to a star");
    float winding PARAMETER("1", -1.0F, 1.0F, "Share of the order that runs around the center. 0 closes in, 1 sweeps like a clock, less winds a spiral, below 0 turns back");
    float turns PARAMETER("1", 0.0F, 32.0F, "Turns an arm of that spiral makes on its way out");
    float repeats PARAMETER("1", 0.0F, 256.0F, "Times the order runs its course across the frame. Up to 1 it runs once");
    float stagger PARAMETER("1", 0.0F, 1.0F, "Share of the order the last of those runs waits. 0 starts them together, 1 runs them one after another");
    float branches PARAMETER("1", 0.0F, 64.0F, "Channels that leave the center and fork. 0 for none");
    float roughness PARAMETER("1", 0.0F, 1.0F, "Share of the order noise decides, or the disorder of the branches");
    float grain PARAMETER("1", 0.1F, 4096.0F, "Features of that noise along the short side");
    float smoothness PARAMETER("1", 0.0F, 1.0F, "How far finer features of that noise fade. 0 leaves a rough edge, 1 one smooth wave");
    float stretch PARAMETER("1", 0.0F, 64.0F, "Length of a feature along the heading over its width. Up to 1 it is round");
    float scatter PARAMETER("1", 0.0F, 1.0F, "Share of the order each piece draws for itself, or each pixel without pieces");
    float cell PARAMETER("1", 0.0F, 1.0F, "Width of the pieces that share one order, in short sides. 0 for none");
    float jitter PARAMETER("1", 0.0F, 1.0F, "Disorder of the pieces, from squares to splinters");
    float growth PARAMETER("1", -1.0F, 1.0F, "Share of the order each piece or branch spends opening from its middle, below 0 closing onto it");
    float cell_corners PARAMETER("1", 0.0F, 64.0F, "Sides of the hole a piece opens by, 0 for a circle");
    float cell_angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading of the first side of that hole");
    float influence PARAMETER("1", 0.0F, 1.0F, "Share of the coverage against the outline");
    uint32_t hexagonal MEANING("Six-sided pieces in place of squares");
    uint32_t inverted MEANING("Runs the order from its end");
} shader_order;

typedef struct shader_front {
    simd_float4 emission MEANING("Linear light at the front, with the share of the picture it hides in alpha");
    simd_float4 stain MEANING("Color light keeps passing the changed picture, with its amount in alpha");
    float duration PARAMETER("1", 0.0F, 1.0F, "Share of the transition one point takes to change");
    float lag PARAMETER("1", 0.0F, 1.0F, "Share of the transition this front trails the one before");
    float ahead PARAMETER("1", 0.0F, 1.0F, "Share of the transition its light arrives early");
    float behind PARAMETER("1", 0.0F, 1.0F, "Share of the transition it takes to cool");
    float breakup PARAMETER("1", 0.0F, 1.0F, "How far noise breaks up its light");
    float grain PARAMETER("1", 0.1F, 4096.0F, "Features of that noise along the short side");
    float refraction PARAMETER("px", -1024.0F, 1024.0F, "Shift of the picture this front changes, toward what it has yet to reach");
    float relief PARAMETER("1", 0.0F, 1.0F, "Height the first picture stands above the second at this front, in short sides") USUAL(0.0F, 0.03F);
} shader_front;

typedef struct shader_flow {
    simd_float2 drift PARAMETER("px", -8192.0F, 8192.0F, "Travel of a point while it changes, right and down");
    simd_float2 center PARAMETER("1", 0.0F, 1.0F, "Eye of the vortex, in shares of the frame");
    float streaks PARAMETER("1", 0.0F, 4096.0F, "Streaks across the drift along the short side");
    float unevenness PARAMETER("1", 0.0F, 1.0F, "Spread of the travel between streaks");
    float advance PARAMETER("px", -8192.0F, 8192.0F, "Travel ahead of the front");
    float turbulence PARAMETER("px", 0.0F, 8192.0F, "Farthest eddies carry a point");
    float eddies PARAMETER("1", 0.1F, 4096.0F, "Eddies along the short side");
    float gradient PARAMETER("px", 0.0F, 8192.0F, "Travel up the light of the pictures");
    float gradient_width PARAMETER("px", 0.0F, 1024.0F, "Distance over which that light is compared");
    float sampled PARAMETER("px", 0.0F, 8192.0F, "Travel along the vectors of the map");
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Turn of the travel by eddies, by light and by map");
    float turn PARAMETER("rad", -64.0F, 64.0F, "Turn at the eye of the vortex");
    float radius PARAMETER("1", 0.0F, 4.0F, "Radius of the vortex, in short sides");
    float falloff PARAMETER("1", 0.1F, 16.0F, "Power by which the vortex slows toward its rim");
} shader_flow;

typedef struct shader_order_transition {
    shader_transition_frame frame;
    shader_order order;
    shader_front leading MEANING("Changes the first picture: chars, wets, freezes");
    shader_front trailing MEANING("Opens the second picture");
    shader_flow flow;
    shader_transition_light light;
    SHARED_TRANSITION(1U, 64U)
} shader_order_transition;

static_assert(sizeof(shader_order) == 160U && alignof(shader_order) == 16U);
static_assert(sizeof(shader_front) == 64U && alignof(shader_front) == 16U);
static_assert(sizeof(shader_flow) == 64U && alignof(shader_flow) == 8U);
static_assert(sizeof(shader_order_transition) == 512U && alignof(shader_order_transition) == 16U);

// --- [MOTION]

typedef enum __attribute__((enum_extensibility(closed))) shader_picture_edge : uint32_t { shader_picture_edge_mirrored, shader_picture_edge_open } shader_picture_edge;

typedef struct shader_camera_transition {
    shader_transition_frame frame;
    simd_float4 veil MEANING("Linear light the pictures pass through at the middle, with its share in alpha");
    simd_float2 center PARAMETER("1", 0.0F, 1.0F, "Point a zoom and a roll hold still, in shares of the frame");
    simd_float2 travel PARAMETER("1", -64.0F, 64.0F, "Path of the camera across the transition, in frames. 1 lays the pictures side by side");
    metal_iris_parameters iris;
    float zoom PARAMETER("stop", -8.0F, 8.0F, "Doublings of size across the transition");
    float roll PARAMETER("rad", -64.0F, 64.0F, "Turn of the camera across the transition");
    float defocus PARAMETER("1", 0.0F, 1.0F, "Radius of the blur at the middle, in short sides") USUAL(0.0F, 0.1F);
    float exposure PARAMETER("stop", -16.0F, 16.0F, "Exposure gained at the middle");
    float mosaic PARAMETER("px", 0.0F, 1024.0F, "Pitch of the sensor at the middle. Below 1 keeps every pixel");
    float dissolve PARAMETER("1", 0.0F, 1.0F, "Share of the transition over which the pictures mix");
    shader_picture_edge edge MEANING("What the camera sees beside a picture");
    uint32_t reserved[3];
    TRANSITION(1U, 2U)
} shader_camera_transition;

typedef struct shader_container_transition {
    shader_transition_frame frame;
    simd_float4 from_rect MEANING("Origin and size at the start, in shares of the frame");
    simd_float4 to_rect MEANING("Origin and size at the end, in shares of the frame");
    simd_float4 shadow MEANING("Linear color of the shadow, with its depth in alpha");
    float from_radius PARAMETER("px", 0.0F, 4096.0F, "Corner at the start");
    float to_radius PARAMETER("px", 0.0F, 4096.0F, "Corner at the end");
    float dissolve PARAMETER("1", 0.0F, 1.0F, "Share of the transition over which the pictures mix");
    float shadow_feather PARAMETER("px", 0.0F, 1024.0F, "Softness of the shadow");
    TRANSITION(1U, 2U)
} shader_container_transition;

typedef struct shader_genie_transition {
    shader_transition_frame frame;
    float target PARAMETER("1", 0.0F, 1.0F, "Point across that edge the picture leaves through");
    float pinch PARAMETER("1", 0.0F, 0.99F, "Width lost at the neck");
    float lift PARAMETER("1", 0.0F, 0.99F, "Share of the way the far edge falls");
    uint32_t edge PARAMETER("1", 0U, 3U, "Quarter turns clockwise from the bottom edge to the one the picture leaves through");
    TRANSITION(1U, 2U)
} shader_genie_transition;

typedef struct shader_morph_transition {
    shader_transition_frame frame;
    float consistency PARAMETER("1", 0.0001F, 1.0F, "Disagreement of the two flows at which trust ends, in frames");
    float strength PARAMETER("1", 0.0F, 1.0F, "Share of the flow followed");
    float longest PARAMETER("1", 0.0001F, 1.0F, "Longest flow followed, in frames");
    uint32_t reserved;
    TRANSITION(1U, 15U)
} shader_morph_transition;

typedef struct shader_parallax_transition {
    shader_transition_frame frame;
    float distance PARAMETER("px", 0.0F, 8192.0F, "Shift of the nearest point");
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading of the shift");
    uint32_t steps PARAMETER("1", 4U, 256U, "Depths each ray visits");
    uint32_t reserved;
    TRANSITION(1U, 514U)
} shader_parallax_transition;

static_assert(sizeof(shader_camera_transition) == 208U && alignof(shader_camera_transition) == 16U);
static_assert(sizeof(shader_container_transition) == 176U && alignof(shader_container_transition) == 16U);
static_assert(sizeof(shader_genie_transition) == 128U && alignof(shader_genie_transition) == 16U);
static_assert(sizeof(shader_morph_transition) == 128U && alignof(shader_morph_transition) == 16U);
static_assert(sizeof(shader_parallax_transition) == 128U && alignof(shader_parallax_transition) == 16U);

// --- [PLANES]

typedef struct shader_prism_transition {
    shader_transition_frame frame;
    shader_order order MEANING("Which prisms turn first");
    shader_transition_light light;
    simd_float4 ground MEANING("Wall and floor behind the prisms, linear, clear at alpha 0");
    simd_float4 side MEANING("Color of the cut edges, linear");
    simd_float2 count PARAMETER("1", 1.0F, shader_transition_limit_prisms, "Prisms across and down, in rows that follow the angle");
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading each prism turns toward");
    float turn PARAMETER("rad", 0.1F, 3.1415927F, "Angle between the pictures: a quarter turn is a cube, a half turn a card");
    float perspective PARAMETER("1", 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    float thickness PARAMETER("1", 0.0F, 0.5F, "Thickness of a card, in short sides, at most its width");
    float stagger PARAMETER("1", 0.0F, 0.95F, "Share of the transition the last prism waits");
    float lift PARAMETER("1", 0.0F, 1.0F, "Rise toward the eye halfway, in short sides");
    float recede PARAMETER("1", 0.0F, 4.0F, "Retreat from the eye halfway, in short sides");
    float mirror PARAMETER("1", 0.0F, 1.0F, "Share of light the floor returns straight on") USUAL(0.0F, 0.2F);
    simd_float2 extent MEANING("Size of the drawing surface used to place the prism delays");
    TRANSITION(shader_prism_samples, 384U)
} shader_prism_transition;

typedef struct shader_panel_transition {
    shader_transition_frame frame;
    shader_transition_light light;
    simd_float4 back MEANING("Back of the panels, linear, with the share it hides of the picture shining through");
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading the panels close toward");
    float count PARAMETER("1", 1.0F, 64.0F, "Folds of a screen, or leaves of a door, which has 1 or 2");
    float swing PARAMETER("rad", 0.0F, 3.1415927F, "Turn of a door leaf about its outer edge, at least a quarter turn to leave the frame. 0 folds a screen");
    float perspective PARAMETER("1", 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    float thickness PARAMETER("1", 0.0F, 0.5F, "Thickness of a panel, in short sides");
    float recede PARAMETER("1", 0.0F, 4.0F, "Distance the second picture starts behind the panels, in short sides");
    uint32_t reserved[2];
    TRANSITION(4U, 192U)
} shader_panel_transition;

typedef struct shader_page_transition {
    shader_transition_frame frame;
    shader_transition_light light;
    simd_float4 back MEANING("Back of the page, linear, with the share it hides of the picture shining through");
    simd_float2 corner PARAMETER("1", 0.0F, 1.0F, "Corner lifted first, in shares of the frame");
    float angle PARAMETER("rad", -1.5707963F, 1.5707963F, "Turn of the peel away from the opposite corner");
    float radius PARAMETER("1", 0.001F, 2.0F, "Radius of the curl, in short sides");
    float perspective PARAMETER("1", 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    uint32_t reserved[3];
    TRANSITION(4U, 8U)
} shader_page_transition;

typedef struct shader_cloth_transition {
    shader_transition_frame frame;
    shader_transition_light light;
    float angle PARAMETER("rad", -6.2831853F, 6.2831853F, "Heading the cloth is drawn toward");
    float folds PARAMETER("1", 1.0F, 64.0F, "Folds across the cloth");
    float fullness PARAMETER("1", 1.1F, 16.0F, "Width of the cloth over the width it gathers to");
    float irregularity PARAMETER("1", 0.0F, 1.0F, "Spread of width and depth between folds");
    float sway PARAMETER("1", 0.0F, 1.0F, "Distance the hem trails the rail, in short sides");
    float perspective PARAMETER("1", 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    uint32_t leaves PARAMETER("1", 1U, 2U, "1 draws the cloth to one side, 2 parts it in the middle");
    uint32_t reserved;
    TRANSITION(4U, 384U)
} shader_cloth_transition;

static_assert(sizeof(shader_prism_transition) == 400U && alignof(shader_prism_transition) == 16U);
static_assert(sizeof(shader_panel_transition) == 208U && alignof(shader_panel_transition) == 16U);
static_assert(sizeof(shader_page_transition) == 208U && alignof(shader_page_transition) == 16U);
static_assert(sizeof(shader_cloth_transition) == 192U && alignof(shader_cloth_transition) == 16U);

// --- [MATTER]

typedef struct shader_shatter_transition {
    shader_transition_frame frame;
    shader_transition_light light;
    simd_float4 edge MEANING("Color light takes from the pane, linear, seen on its broken edges and, by the share in alpha, on its chipped rims");
    simd_float4 back MEANING("Back of the pane, linear, with the share it hides of the picture shining through");
    simd_float2 impact PARAMETER("1", 0.0F, 1.0F, "Point struck, in shares of the frame");
    float energy PARAMETER("J", 0.0F, 1000.0F, "Energy of the blow that goes into cracks. More of it makes more and smaller pieces") USUAL(0.2F, 5.0F);
    float toughness PARAMETER("J/m2", 0.1F, 10000.0F, "Energy a square meter of crack takes. 8 for glass, 100 for acrylic") USUAL(4.0F, 200.0F);
    float side PARAMETER("m", 0.01F, 100.0F, "Short side of the pane") USUAL(0.2F, 3.0F);
    float thickness PARAMETER("m", 0.0F, 1.0F, "Thickness of the pane") USUAL(0.002F, 0.02F);
    float irregularity PARAMETER("1", 0.0F, 1.0F, "Spread of the angles and lengths of cracks");
    float rupture PARAMETER("1", 0.0F, 0.9F, "Share of the transition the cracks take to reach the farthest corner");
    float hold PARAMETER("1", 0.0F, 0.9F, "Longest share of the transition a cracked piece still clings");
    float settle PARAMETER("rad", 0.0F, 0.5F, "Angle by which clinging pieces lean once cracked");
    float reach PARAMETER("m", 0.001F, 100.0F, "Distance from the point struck over which the speed of the pieces halves");
    float tumble PARAMETER("rad/s", 0.0F, 100.0F, "Fastest turning of a piece");
    float gravity PARAMETER("m/s2", 0.0F, 100.0F, "Pull downward, raised for pieces that would not leave the frame in time");
    float bevel PARAMETER("m", 0.0F, 0.1F, "Width of the chipped rim along each crack");
    float depth PARAMETER("m", 0.0F, 10.0F, "Distance of the second picture behind the pane");
    float perspective PARAMETER("1", 0.0F, 1.0F, "Short side of the frame over the distance of the eye");
    float speed PARAMETER("m/s", 0.0F, 100.0F, "Speed of the pieces at the point struck");
    float push PARAMETER("1", -1.0F, 1.0F, "Share of the speed toward the viewer, the rest leaving along the pane");
    float bounce PARAMETER("1", 0.0F, 1.0F, "Speed pieces keep after they strike each other");
    float clarity PARAMETER("1", 0.0F, 1.0F, "Share of the light the cracked pane lets through, bent by its thickness");
    simd_float2 fade PARAMETER("1", 0.0F, 1.0F, "Start and end of the pieces fading out, in shares of the transition");
    float reveal PARAMETER("1", 0.0F, 1.0F, "Share of the transition the second picture takes to light up");
    uint32_t steps PARAMETER("1", 1U, 256U, "Steps the whole flight is solved in, which times the square of the shards stays within the limit of meetings. 1 is exact while nothing bounces");
    uint32_t shards PARAMETER("1", 1U, 1024U, "Shards held in the buffers. Cracks spread until they need more, from 24 up");
    uint32_t reserved[3];
} shader_shatter_transition;

typedef struct shader_shard {
    packed_float2 outline[shader_transition_limit_corners];
    packed_float2 home MEANING("Middle on the pane, in short sides");
    float radius MEANING("Farthest corner from the middle, 0 for no shard");
    float release MEANING("Seconds until it comes loose");
    float fall MEANING("Pull downward that brings it out of the frame in time, in short sides a second squared");
    uint32_t corners;
    uint32_t rim MEANING("Edges of the original shard present in this convex piece, one bit per edge");
} shader_shard;

typedef struct shader_shard_pose {
    packed_float3 position MEANING("Middle, in short sides from the middle of the frame");
    packed_float3 velocity MEANING("Short sides a second");
    packed_float3 spin MEANING("Radians a second");
    metal_packed_quaternion attitude;
} shader_shard_pose;

typedef struct shader_shard_geometry {
    simd_float4 sphere;
    simd_float4 edges[shader_transition_limit_corners];
    float sweep;
    uint32_t reserved[3];
} shader_shard_geometry;

typedef struct shader_shard_layer {
    packed_float4 color;
    float depth;
    uint32_t next;
    uint32_t index;
} shader_shard_layer;

typedef struct shader_sand_transition {
    shader_transition_frame frame;
    shader_order order MEANING("Which grains come loose first");
    shader_transition_light light;
    simd_float2 wind PARAMETER("m/s", -100.0F, 100.0F, "Air that carries the grains, right and down");
    float grain PARAMETER("px", 1.0F, 64.0F, "Width of a grain") USUAL(1.0F, 4.0F);
    float side PARAMETER("m", 0.01F, 100.0F, "Short side of the frame");
    float gravity PARAMETER("m/s2", -100.0F, 100.0F, "Pull downward");
    float settling PARAMETER("m/s", 0.01F, 100.0F, "Speed at which air holds a grain falling on Earth. 0.5 for dust, 8 for coarse sand");
    float variety PARAMETER("1", 0.0F, 1.0F, "Spread of that speed between grains");
    float turbulence PARAMETER("m", 0.0F, 10.0F, "Farthest eddies carry a grain aside in a second");
    float eddy PARAMETER("m", 0.001F, 10.0F, "Size of those eddies");
    float pour PARAMETER("1", 0.0F, 0.95F, "Share of the transition over which grains come loose");
    float clearing PARAMETER("1", 0.0F, 1.0F, "Share of the transition over which the last grains leave");
    uint32_t reserved;
} shader_sand_transition;

typedef struct shader_melt_transition {
    shader_transition_frame frame;
    shader_transition_light light;
    float runs PARAMETER("1", 0.1F, 256.0F, "Runs along the short side");
    float unevenness PARAMETER("1", 0.0F, 4.0F, "Extra speed of the fastest run");
    float stretch PARAMETER("1", 0.0F, 0.9F, "How far the lower part runs ahead of the upper");
    float thickness PARAMETER("1", 0.0F, 0.5F, "Thickness of the film, in short sides") USUAL(0.005F, 0.05F);
    TRANSITION(4U, 4U)
} shader_melt_transition;

static_assert(sizeof(shader_shatter_transition) == 304U && alignof(shader_shatter_transition) == 16U);
static_assert(sizeof(shader_shard) == 92U && alignof(shader_shard) == 4U);
static_assert(sizeof(shader_shard_pose) == 52U && alignof(shader_shard_pose) == 4U);
static_assert(sizeof(shader_shard_geometry) == 160U && alignof(shader_shard_geometry) == 16U);
static_assert(sizeof(shader_shard_layer) == 28U && alignof(shader_shard_layer) == 4U);
static_assert(sizeof(shader_sand_transition) == 368U && alignof(shader_sand_transition) == 16U);
static_assert(sizeof(shader_melt_transition) == 176U && alignof(shader_melt_transition) == 16U);

// --- [PRESETS] -------------------------------------------------------------------------

#define KEY_LIGHT .direction = {-0.42F, -0.5F, 0.75F, 0.1F}, .color = {1.0F, 1.0F, 1.0F, 1.0F}, .ior = 1.5F
#define GLASS_PANE \
    .toughness = 8.0F, .side = 1.0F, .thickness = 0.006F, .irregularity = 0.9F, .rupture = 0.12F, .hold = 0.35F, .settle = 0.05F, .reach = 0.35F, .tumble = 7.0F, .gravity = 9.81F, .bevel = 0.004F, \
    .depth = 0.12F, .perspective = 0.45F, .fade = {1.0F, 1.0F}

// --- [ORDERS]

PRESET shader_order_transition shader_order_transition_crossfade = {.frame = {.shutter = {.interval = 0.4F}}, .trailing = {.duration = 1.0F}};
PRESET shader_order_transition shader_order_transition_wipe = {.frame = {.shutter = {.interval = 0.6F}}, .order = {.center = {0.5F, 0.5F}, .corners = 1.0F}, .trailing = {.duration = 0.08F}};
PRESET shader_order_transition shader_order_transition_iris = {.frame = {.shutter = {.interval = 0.6F}}, .order = {.center = {0.5F, 0.5F}}, .trailing = {.duration = 0.02F}};
PRESET shader_order_transition shader_order_transition_star = {
    .frame = {.shutter = {.interval = 0.6F}}, .order = {.center = {0.5F, 0.5F}, .angle = -0.9424778F, .corners = 5.0F, .inset = 0.55F}, .trailing = {.duration = 0.02F}
};
PRESET shader_order_transition shader_order_transition_clock = {
    .frame = {.shutter = {.interval = 0.8F}}, .order = {.center = {0.5F, 0.5F}, .angle = -1.5707963F, .winding = 1.0F}, .trailing = {.duration = 0.02F}
};
PRESET shader_order_transition shader_order_transition_spiral = {
    .frame = {.shutter = {.interval = 0.9F}}, .order = {.center = {0.5F, 0.5F}, .winding = 0.45F, .turns = 2.5F}, .trailing = {.duration = 0.04F}
};
PRESET shader_order_transition shader_order_transition_blinds = {
    .frame = {.shutter = {.interval = 0.6F}}, .order = {.center = {0.5F, 0.5F}, .corners = 1.0F, .repeats = 9.0F}, .trailing = {.duration = 0.05F}
};
PRESET shader_order_transition shader_order_transition_honeycomb = {
    .frame = {.shutter = {.interval = 0.8F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 0.6F, .corners = 1.0F, .cell = 0.1F, .growth = 0.35F, .cell_corners = 6.0F, .hexagonal = 1U},
    .trailing = {.duration = 0.02F}
};
PRESET shader_order_transition shader_order_transition_splinters = {
    .frame = {.shutter = {.interval = 0.8F}}, .order = {.center = {0.5F, 0.5F}, .angle = 0.4F, .corners = 1.0F, .scatter = 0.5F, .cell = 0.12F, .jitter = 1.0F}, .trailing = {.duration = 0.06F}
};
PRESET shader_order_transition shader_order_transition_burn = {
    .frame = {.shutter = {.interval = 2.2F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 0.5F, .corners = 1.0F, .roughness = 0.55F, .grain = 4.0F},
    .leading = {.emission = {0.0F, 0.0F, 0.0F, 0.3F}, .stain = {0.05F, 0.025F, 0.012F, 1.0F}, .duration = 0.02F, .ahead = 0.08F, .behind = 0.06F},
    .trailing = {.emission = {14.0F, 3.2F, 0.35F, 0.2F}, .duration = 0.008F, .lag = 0.05F, .ahead = 0.02F, .behind = 0.012F, .breakup = 0.7F, .grain = 26.0F, .relief = 0.006F},
    .light = {KEY_LIGHT, .ambient = 0.5F, .roughness = 0.6F, .shadow = 0.6F}
};
PRESET shader_order_transition shader_order_transition_discharge = {
    .frame = {.shutter = {.interval = 1.8F}},
    .order = {.center = {0.5F, 1.0F}, .branches = 7.0F, .roughness = 0.5F, .grain = 14.0F, .growth = 0.45F},
    .leading = {.emission = {2.4F, 5.0F, 14.0F, 0.0F}, .stain = {0.08F, 0.05F, 0.04F, 0.9F}, .duration = 0.01F, .ahead = 0.015F, .behind = 0.05F},
    .trailing = {.emission = {3.0F, 0.7F, 0.1F, 0.0F}, .duration = 0.01F, .lag = 0.12F, .behind = 0.02F},
    .light = {KEY_LIGHT, .ambient = 0.5F, .roughness = 0.6F}
};
PRESET shader_order_transition shader_order_transition_tear = {
    .frame = {.shutter = {.interval = 0.9F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 0.25F, .corners = 1.0F, .roughness = 0.12F, .grain = 5.0F},
    .trailing = {.emission = {0.85F, 0.83F, 0.79F, 1.0F}, .duration = 0.002F, .ahead = 0.012F, .breakup = 0.4F, .grain = 40.0F, .relief = 0.008F},
    .light = {KEY_LIGHT, .ambient = 0.5F, .roughness = 0.9F, .shadow = 0.7F}
};
PRESET shader_order_transition shader_order_transition_ink = {
    .frame = {.shutter = {.interval = 1.8F}},
    .order = {.center = {0.5F, 0.5F}, .roughness = 0.6F, .grain = 3.0F},
    .leading = {.stain = {0.02F, 0.02F, 0.05F, 1.0F}, .duration = 0.05F, .ahead = 0.04F, .behind = 0.2F},
    .trailing = {.duration = 0.18F, .lag = 0.16F},
    .flow = {.turbulence = 24.0F, .eddies = 5.0F}
};
PRESET shader_order_transition shader_order_transition_smoke = {
    .frame = {.shutter = {.interval = 1.6F}},
    .order = {.center = {0.5F, 0.5F}, .angle = -1.5707963F, .corners = 1.0F, .roughness = 0.75F, .grain = 3.0F},
    .trailing = {.emission = {0.25F, 0.25F, 0.27F, 0.6F}, .duration = 0.3F, .ahead = 0.12F, .behind = 0.2F, .breakup = 0.6F, .grain = 5.0F},
    .flow = {.turbulence = 48.0F, .eddies = 3.0F}
};
PRESET shader_order_transition shader_order_transition_wind = {
    .frame = {.shutter = {.interval = 0.8F}},
    .order = {.center = {0.5F, 0.5F}, .corners = 1.0F, .roughness = 0.35F, .grain = 60.0F, .stretch = 16.0F},
    .trailing = {.duration = 0.1F},
    .flow = {.drift = {160.0F, 0.0F}, .streaks = 160.0F, .unevenness = 1.0F}
};
PRESET shader_order_transition shader_order_transition_meniscus = {
    .frame = {.shutter = {.interval = 0.9F}},
    .order = {.center = {0.5F, 0.5F}, .corners = 1.0F, .roughness = 0.1F, .grain = 3.0F, .smoothness = 1.0F},
    .leading = {.duration = 0.01F, .ahead = 0.04F, .refraction = 26.0F},
    .trailing = {.emission = {0.5F, 0.55F, 0.6F, 0.0F}, .duration = 0.01F, .ahead = 0.04F, .behind = 0.04F, .refraction = -26.0F, .relief = 0.01F},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.08F, .shadow = 0.4F}
};
PRESET shader_order_transition shader_order_transition_sound_figure = {
    .frame = {.shutter = {.interval = 1.4F}}, .order = {.center = {0.5F, 0.5F}, .modes = {3.0F, 5.0F}, .roughness = 0.08F, .grain = 200.0F}, .trailing = {.duration = 0.03F}
};
PRESET shader_order_transition shader_order_transition_swirl = {
    .frame = {.shutter = {.interval = 0.9F}}, .trailing = {.duration = 1.0F}, .flow = {.center = {0.5F, 0.5F}, .turn = 8.0F, .radius = 0.75F, .falloff = 2.0F}
};

// --- [MOTION]

PRESET shader_camera_transition shader_camera_transition_push = {.frame = {.shutter = {.interval = 0.5F}}, .center = {0.5F, 0.5F}, .travel = {1.0F, 0.0F}, .edge = shader_picture_edge_open};
PRESET shader_camera_transition shader_camera_transition_whip = {
    .frame = {.shutter = {.exposure = 0.042F, .interval = 0.35F, .opening = 0.3F, .closing = 0.3F}, .taps = 24U}, .center = {0.5F, 0.5F}, .travel = {2.0F, 0.0F}, .dissolve = 0.3F
};
PRESET shader_camera_transition shader_camera_transition_zoom = {
    .frame = {.shutter = {.exposure = 0.07F, .interval = 0.5F, .opening = 0.3F, .closing = 0.3F}, .taps = 24U}, .center = {0.5F, 0.5F}, .zoom = 2.5F, .dissolve = 0.35F
};
PRESET shader_camera_transition shader_camera_transition_spin = {
    .frame = {.shutter = {.exposure = 0.072F, .interval = 0.6F, .opening = 0.3F, .closing = 0.3F}, .taps = 24U}, .center = {0.5F, 0.5F}, .zoom = 1.2F, .roll = 2.2F, .dissolve = 0.3F
};
PRESET shader_camera_transition shader_camera_transition_defocus = {
    .frame = {.shutter = {.interval = 0.7F}, .highlights = 3.0F, .taps = 48U},
    .center = {0.5F, 0.5F},
    .iris = {.blades = 6, .roundness = 0.25F, .squeeze = 1.0F, .circumradius = 1.0F},
    .defocus = 0.05F,
    .dissolve = 0.4F
};
PRESET shader_camera_transition shader_camera_transition_flash = {.frame = {.shutter = {.interval = 0.4F}}, .center = {0.5F, 0.5F}, .exposure = 4.0F, .dissolve = 0.25F};
PRESET shader_camera_transition shader_camera_transition_dip = {.frame = {.shutter = {.interval = 0.8F}}, .veil = {0.0F, 0.0F, 0.0F, 1.0F}, .center = {0.5F, 0.5F}};
PRESET shader_camera_transition shader_camera_transition_light_leak = {
    .frame = {.shutter = {.interval = 0.8F}}, .veil = {6.0F, 1.6F, 0.25F, 0.85F}, .center = {0.5F, 0.5F}, .exposure = 1.0F, .dissolve = 0.4F
};
PRESET shader_camera_transition shader_camera_transition_pixelate = {.frame = {.shutter = {.interval = 0.6F}}, .center = {0.5F, 0.5F}, .mosaic = 42.0F, .dissolve = 0.5F};
PRESET shader_camera_transition shader_camera_transition_glitch = {
    .frame = {.shutter = {.interval = 0.4F}, .delay = {0.0F, 0.06F, 0.12F}}, .center = {0.5F, 0.5F}, .travel = {1.0F, 0.0F}, .mosaic = 6.0F, .edge = shader_picture_edge_open
};
PRESET shader_genie_transition shader_genie_transition_dock = {.frame = {.shutter = {.interval = 0.5F}}, .target = 0.5F, .pinch = 0.92F, .lift = 0.85F};
PRESET shader_parallax_transition shader_parallax_transition_depth = {.frame = {.shutter = {.interval = 0.8F}}, .distance = 80.0F, .steps = 24U};

// --- [PLANES]

PRESET shader_prism_transition shader_prism_transition_cube = {
    .frame = {.shutter = {.interval = 0.9F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .ground = {0.012F, 0.012F, 0.015F, 1.0F},
    .side = {0.1F, 0.1F, 0.1F, 1.0F},
    .count = {1.0F, 1.0F},
    .angle = 3.1415927F,
    .turn = 1.5707963F,
    .perspective = 0.45F,
    .recede = 0.55F,
    .mirror = 0.12F
};
PRESET shader_prism_transition shader_prism_transition_cards = {
    .frame = {.shutter = {.interval = 1.1F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 0.5F, .corners = 1.0F},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .ground = {0.02F, 0.02F, 0.025F, 1.0F},
    .side = {0.6F, 0.6F, 0.58F, 1.0F},
    .count = {6.0F, 4.0F},
    .turn = 3.1415927F,
    .perspective = 0.5F,
    .thickness = 0.012F,
    .stagger = 0.5F,
    .lift = 0.12F
};
PRESET shader_prism_transition shader_prism_transition_slats = {
    .frame = {.shutter = {.interval = 1.0F}},
    .order = {.center = {0.5F, 0.5F}, .corners = 1.0F},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .ground = {0.02F, 0.02F, 0.02F, 1.0F},
    .side = {0.05F, 0.05F, 0.05F, 1.0F},
    .count = {9.0F, 1.0F},
    .turn = 2.0943951F,
    .perspective = 0.3F,
    .stagger = 0.55F
};
PRESET shader_panel_transition shader_panel_transition_doors = {
    .frame = {.surround = {0.0F, 0.0F, 0.0F, 1.0F}, .shutter = {.interval = 1.0F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .back = {0.2F, 0.12F, 0.07F, 1.0F},
    .count = 2.0F,
    .swing = 1.75F,
    .perspective = 0.55F,
    .thickness = 0.02F,
    .recede = 0.8F
};
PRESET shader_panel_transition shader_panel_transition_screen = {
    .frame = {.shutter = {.interval = 0.9F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .back = {0.8F, 0.78F, 0.74F, 0.85F},
    .count = 6.0F,
    .perspective = 0.45F,
    .thickness = 0.006F
};
PRESET shader_page_transition shader_page_transition_corner = {
    .frame = {.shutter = {.interval = 0.9F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .back = {0.8F, 0.78F, 0.74F, 0.85F},
    .corner = {1.0F, 1.0F},
    .radius = 0.13F,
    .perspective = 0.35F
};
PRESET shader_page_transition shader_page_transition_book = {
    .frame = {.shutter = {.interval = 0.9F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.3F, .shadow = 0.75F},
    .back = {0.8F, 0.78F, 0.74F, 0.85F},
    .corner = {1.0F, 1.0F},
    .angle = 0.75F,
    .radius = 0.2F,
    .perspective = 0.35F
};
PRESET shader_cloth_transition shader_cloth_transition_curtain = {
    .frame = {.shutter = {.interval = 1.3F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.6F, .shadow = 0.75F},
    .folds = 9.0F,
    .fullness = 5.0F,
    .irregularity = 0.8F,
    .sway = 0.25F,
    .perspective = 0.4F,
    .leaves = 1U
};
PRESET shader_cloth_transition shader_cloth_transition_stage = {
    .frame = {.shutter = {.interval = 1.6F}},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.6F, .shadow = 0.75F},
    .folds = 14.0F,
    .fullness = 5.0F,
    .irregularity = 0.8F,
    .sway = 0.2F,
    .perspective = 0.4F,
    .leaves = 2U
};

// --- [MATTER]

PRESET shader_shatter_transition shader_shatter_transition_pane = {
    .frame = {.shutter = {.exposure = 0.028F, .interval = 1.4F, .opening = 0.3F, .closing = 0.3F}, .taps = 16U},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.12F, .shadow = 0.6F},
    .edge = {0.72F, 0.86F, 0.82F, 0.5F},
    .back = {0.25F, 0.28F, 0.28F, 1.0F},
    .impact = {0.42F, 0.45F},
    .energy = 1.6F,
    GLASS_PANE,
    .speed = 2.6F,
    .push = 0.55F,
    .steps = 1U,
    .shards = shader_transition_limit_shards
};
PRESET shader_shatter_transition shader_shatter_transition_window = {
    .frame = {.shutter = {.exposure = 0.028F, .interval = 1.4F, .opening = 0.3F, .closing = 0.3F}, .taps = 16U},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.12F, .shadow = 0.6F},
    .edge = {0.72F, 0.86F, 0.82F, 0.5F},
    .back = {0.25F, 0.28F, 0.28F, 1.0F},
    .impact = {0.65F, 0.35F},
    .energy = 1.0F,
    GLASS_PANE,
    .speed = 2.6F,
    .push = 0.55F,
    .clarity = 0.75F,
    .steps = 1U,
    .shards = shader_transition_limit_shards
};
PRESET shader_shatter_transition shader_shatter_transition_blast = {
    .frame = {.shutter = {.exposure = 0.028F, .interval = 1.4F, .opening = 0.3F, .closing = 0.3F}, .taps = 16U},
    .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.12F, .shadow = 0.6F},
    .edge = {0.72F, 0.86F, 0.82F, 0.5F},
    .back = {0.25F, 0.28F, 0.28F, 1.0F},
    .impact = {0.5F, 0.8F},
    .energy = 1.6F,
    GLASS_PANE,
    .speed = 4.0F,
    .push = -0.3F,
    .bounce = 0.4F,
    .steps = 48U,
    .shards = shader_transition_limit_shards
};
PRESET shader_sand_transition shader_sand_transition_sand = {
    .frame = {.shutter = {.interval = 1.2F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 0.4F, .corners = 1.0F, .roughness = 0.35F, .grain = 5.0F},
    .light = {KEY_LIGHT, .ambient = 0.5F, .roughness = 0.8F, .shadow = 0.6F},
    .wind = {1.6F, -0.2F},
    .grain = 2.0F,
    .side = 1.2F,
    .gravity = 9.81F,
    .settling = 3.0F,
    .variety = 0.8F,
    .turbulence = 0.12F,
    .eddy = 0.35F,
    .pour = 0.6F,
    .clearing = 0.12F
};
PRESET shader_sand_transition shader_sand_transition_dust = {
    .frame = {.shutter = {.interval = 1.5F}},
    .order = {.center = {0.5F, 0.5F}, .angle = 3.1415927F, .corners = 1.0F, .roughness = 0.4F, .grain = 4.0F},
    .light = {KEY_LIGHT, .ambient = 0.7F, .roughness = 0.9F, .shadow = 0.2F},
    .wind = {2.2F, -0.9F},
    .grain = 1.5F,
    .side = 1.2F,
    .gravity = 9.81F,
    .settling = 0.25F,
    .variety = 1.0F,
    .turbulence = 0.35F,
    .eddy = 0.3F,
    .pour = 0.62F,
    .clearing = 0.3F
};
PRESET shader_melt_transition shader_melt_transition_paint = {
    .frame = {.shutter = {.interval = 1.6F}}, .light = {KEY_LIGHT, .ambient = 0.4F, .roughness = 0.2F, .shadow = 0.6F}, .runs = 6.0F, .unevenness = 1.4F, .stretch = 0.45F, .thickness = 0.02F
};

#undef KEY_LIGHT
#undef GLASS_PANE
