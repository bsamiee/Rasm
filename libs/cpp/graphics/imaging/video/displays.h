#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_aperture_capacity = 16, display_opening_limit = 24 };

// --- [CELLS]

typedef struct Display_aperture {
    packed_float2 center MEANING("Middle of the opening in pitches from a corner of the tile");
    packed_float2 half_extent MEANING("Half its width and height in pitches");
    packed_float3 light MEANING("Share of the red, green and blue drive it passes, 0 for white");
    float corner PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Rounding of its corners in pitches, the smaller half extent making a disc");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Turn of the opening");
} Display_aperture;

typedef struct Display_layout {
    float aspect PARAMETER(parameter_unit_one, 0.01F, 100.0F, "Height of the tile that repeats over its width");
    float slant PARAMETER(parameter_unit_radian, -1.0F, 1.0F, "Lean of the tile, which slants digits");
    packed_float2 triad MEANING("Step in pitches from each red opening to its green one and on to its blue one, 0 for single openings");
    uint32_t staggered MEANING("1 where a second set of the openings sits half a tile across and half a tile down");
    uint32_t indexed MEANING("1 where texels of the picture drive the openings of a tile in order, a row of tiles to a row of texels");
    uint32_t count MEANING("Openings or triads in the tile, 0 for an even surface. With the colors of a triad and a staggered set they come to 24 openings at most");
    Display_aperture apertures[display_aperture_capacity];
} Display_layout;

typedef struct Display_primaries {
    packed_float2 red MEANING("CIE 1931 xy of a full red drive, 0 for a display of one color");
    packed_float2 green MEANING("CIE 1931 xy of a full green drive");
    packed_float2 blue MEANING("CIE 1931 xy of a full blue drive");
    packed_float2 white MEANING("CIE 1931 xy of white, or of the one color");
} Display_primaries;

// --- [HOUSING]

typedef struct Display_glass {
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the faceplate, whose inner reflections make a halo");
    float index PARAMETER(parameter_unit_one, 1.0F, 2.5F, "Refractive index");
    float coating PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Spread an etched or coated face gives reflections");
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Room light the unlit screen returns behind its face, whose own reflection follows from the index");
} Display_glass;

typedef struct Display_face {
    packed_float2 size MEANING("Width and height of the picture in meters");
    packed_float2 curvature MEANING("Inverse radius across and down in 1/m, 0 flat");
    float corner PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of the picture corners");
    float bezel PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the frame, which reflects the picture");
    packed_float3 frame MEANING("Color of the frame, linear Rec.709");
    float gloss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of light the frame reflects");
    Display_glass glass;
} Display_face;

typedef struct Display_screen {
    Display_face face;
    float rate PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Whole pictures shown each second, both fields of an interlaced one among them");
    float leak PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that passes a mask or a dark cell");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the tile of openings");
    float wear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its light a phosphor or a cell has lost where the picture burnt into it is white") USUAL(0.0F, 0.4F);
    Display_layout layout;
} Display_screen;

// --- [VIEWING]

typedef struct Display_view {
    float distance PARAMETER(parameter_unit_meter, 1e-3F, 1e4F, "Distance from the eye to the face");
    float zoom PARAMETER(parameter_unit_one, 1e-3F, 1e4F, "Picture height as a share of the view height");
    packed_float2 center MEANING("Point of the face in the middle of the view, meters from its center");
    packed_float2 tilt MEANING("Turn of the display about its upright and level axes in radians");
    float photosite PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Pixels each sample gathers light over, less than 1 letting fine cells beat and 2 a low-pass filter");
    float ambient PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Light of the room on the face against picture white");
    packed_float3 lamp MEANING("Direction of a lamp from the face, right, up and toward the viewer");
    float lamp_radius PARAMETER(parameter_unit_radian, 0.0F, 1.5707964F, "Radius of the lamp");
    float lamp_light PARAMETER(parameter_unit_one, 0.0F, 1e6F, "Light of the lamp against picture white");
    float exposure PARAMETER(parameter_unit_one, -20.0F, 20.0F, "Stops the view is exposed by, less than 0 for a close view of bright cells");
    float headroom PARAMETER(parameter_unit_one, 1.0F, 100.0F, "Brightest light the output shows against picture white");
    float spill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light above that level spread between cells, 1 keeping brightness and 0 clipping it");
    float opening PARAMETER(parameter_unit_second, -10.0F, 10.0F, "Time the shutter opens after the top line lights");
    float shutter PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Time the shutter stays open, 0 for an eye that sees no flicker");
    float readout PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Delay of a rolling shutter from the top of the view to its bottom");
} Display_view;

typedef struct Display_response {
    packed_float3 rise MEANING("Time in seconds each color takes to brighten by 1 - 1/e");
    packed_float3 fall MEANING("Time in seconds each color takes to darken to 1/e");
    float interval PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time since the state before");
} Display_response;

static_assert(sizeof(Display_aperture) == 36U && alignof(Display_aperture) == 4U);
static_assert(sizeof(Display_layout) == 604U && alignof(Display_layout) == 4U);
static_assert(sizeof(Display_primaries) == 32U && alignof(Display_primaries) == 4U);
static_assert(sizeof(Display_glass) == 16U && alignof(Display_glass) == 4U);
static_assert(sizeof(Display_face) == 56U && alignof(Display_face) == 4U);
static_assert(sizeof(Display_screen) == 676U && alignof(Display_screen) == 4U);
static_assert(sizeof(Display_view) == 76U && alignof(Display_view) == 4U);
static_assert(sizeof(Display_response) == 28U && alignof(Display_response) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Display_view display_view_front = {.distance = 2.0F, .zoom = 1.0F, .photosite = 1.5F, .lamp = {-0.4F, 0.6F, 0.7F}, .lamp_radius = 0.1F, .headroom = 1.0F, .spill = 1.0F};

PRESET Display_primaries display_primaries_rec709 = {.red = {0.64F, 0.33F}, .green = {0.3F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_primaries display_primaries_p3 = {.red = {0.68F, 0.32F}, .green = {0.265F, 0.69F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace display {

// --- [CELLS]

struct Footprint {
    float2 center;
    float2 extent;
};

struct Opening {
    Display_aperture aperture;
    uint order;
    float2 home;
    float4 passed;

    auto rounding() const -> float { return metal::min3(aperture.corner, aperture.half_extent[0], aperture.half_extent[1]); }

    auto area() const -> float { return 4.0F * aperture.half_extent[0] * aperture.half_extent[1] - (4.0F - M_PI_F) * rounding() * rounding(); }

    auto covered(const float2 offset, const float2 width) const -> float {
        const float2 reach = aperture.half_extent;
        const auto boxed = [&] {
            const float2 overlap = metal::max(metal::min(offset + 0.5F * width, reach) - metal::max(offset - 0.5F * width, -reach), 0.0F) / width;
            return overlap.x * overlap.y * area() / (4.0F * reach.x * reach.y);
        };
        const auto edged = [&] {
            const float2 local = offset * rotation(aperture.angle);
            return metal::saturate(0.5F - rounded_box(reach, rounding())(local.x, local.y).distance / metal::max(width.x, width.y));
        };
        const bool shaped = rounding() > 0.0F || aperture.angle != 0.0F;
        const float coarse = shaped ? metal::smoothstep(0.5F, 2.0F, metal::max(width.x, width.y) / metal::min(reach.x, reach.y)) : 1.0F;
        return coarse < 1.0F ? metal::mix(edged(), boxed(), coarse) : boxed();
    }
};

template <typename Layout, typename State, typename Step>
static inline auto fold_openings(const Layout layout, const State start, const Step step) -> State {
    const float2 triad = layout->triad;
    const bool split = metal::any(triad != 0.0F);
    const uint3 counts(split ? 3U : 1U, layout->staggered != 0U ? 2U : 1U, Steps<display_aperture_capacity>(layout->count).count);
    return fold(Steps<display_opening_limit>(counts.x * counts.y * counts.z), start, [&](const uint index, const State held) {
        const uint lane = index % counts.x;
        const uint row = index / counts.x % counts.y;
        const uint order = index / (counts.x * counts.y);
        const Display_aperture aperture = layout->apertures[order];
        const float3 light = aperture.light;
        const float3 passed = split ? float3(lane == 0U, lane == 1U, lane == 2U) : metal::any(light > 0.0F) ? light : float3(1.0F);
        const float2 home = float2(aperture.center) + float(lane) * triad + 0.5F * float(row) * float2(1.0F, layout->aspect);
        return step(held, Opening{aperture, order, home, float4(passed, 1.0F)});
    });
}

template <typename Layout>
static inline auto openness(const Layout layout) -> float4 {
    const auto opened = [&](const float4 held, const Opening opening) { return held + opening.passed * (opening.area() / layout->aspect); };
    return layout->count > 0U ? fold_openings(layout, float4(0.0F), opened) : float4(1.0F);
}

template <typename Screen, typename Light>
static inline auto arranged(const Screen screen, const Footprint seen, const float2 core, const Light light) -> float3 {
    const auto layout = &screen->layout;
    const float pitch = screen->pitch;
    const float2 tile(1.0F, layout->aspect);
    const float2 texel = tile / float2(float(layout->count), 1.0F);
    const float2 width = metal::min(seen.extent / pitch, tile);
    const float lean = metal::tan(layout->slant);
    const float2 point = float2(seen.center.x + lean * seen.center.y, seen.center.y) / pitch;
    const auto opened = [&](const float3 openings, const Opening opening) {
        const float2 first = metal::floor((point - opening.home) / tile);
        return fold(Steps<4U>(), openings, [&](const uint corner, const float3 held) {
            const float2 cell = first + float2(corner & 1U, corner >> 1U);
            const float2 center = opening.home + cell * tile;
            const float covered = opening.covered(point - center, width);
            const auto lit = [&] {
                const Footprint driven = layout->indexed != 0U
                                             ? Footprint{(cell * tile + float2(float(opening.order) + 0.5F, 0.5F) * texel) * pitch, texel * pitch}
                                             : Footprint{float2(center.x - lean * center.y, center.y) * pitch, metal::max(2.0F * pitch * float2(opening.aperture.half_extent), seen.extent)};
                const auto middle = [&] { return opening.covered((point - center) / core.y, width / core.y) / (core.y * core.y); };
                return (core.x > 0.0F ? metal::mix(covered, middle(), core.x) : covered) * light(opening.passed, driven);
            };
            return covered > 0.0F ? held + lit() : held;
        });
    };
    const bool even = layout->count == 0U || metal::all(seen.extent >= tile * pitch);
    return even ? light(openness(layout), Footprint{seen.center, metal::max(seen.extent, tile * pitch)}) : fold_openings(layout, float3(0.0F), opened);
}

// --- [COLORS]

static inline auto monochrome(const Display_primaries primaries) -> bool { return primaries.red[1] <= 0.0F; }

static inline auto colored(const Display_primaries primaries, const float3 drive) -> float3 {
    const auto mixed = [&] { return primary_basis(primaries.red, primaries.green, primaries.blue, primaries.white) * drive; };
    const float3 light = monochrome(primaries) ? tristimulus(primaries.white) * rec709_luma(drive) : mixed();
    const float3 shown = metal::max(xyz_to_srgb(light), 0.0F);
    return shown * safe_div(light.y, rec709_luma(shown));
}

// --- [GEOMETRY]

struct Sight {
    float2 point;
    float2 step;
    float3 toward;
    float3 normal;
    float down;

    auto footprint(const Display_face face, const Display_view view) const -> Footprint { return {point + 0.5F * float2(face.size), step * view.photosite}; }

    auto upright() const -> float { return metal::saturate(metal::dot(toward, normal)); }
};

static inline auto sighted(const Display_face face, const Display_view view, const float2 pixel, const float2 output) -> Sight {
    const float2 turn = bearing(view.tilt[0]);
    const float2 nod = bearing(view.tilt[1]);
    const float3 forward(nod.x * turn.y, -nod.y, nod.x * turn.x);
    const float3 right(turn.x, 0.0F, -turn.y);
    const float3 below = metal::cross(forward, right);
    const float scale = face.size[1] / (view.zoom * output.y * view.distance);
    const float2 image = (pixel - 0.5F * output) * scale;
    const float3 eye = forward * view.distance + float3(float2(view.center), 0.0F);
    const float3 ray = right * image.x + below * image.y - forward;
    const auto traced = [&](const int axis) { return Dual<2>(ray[axis], scale * float2(right[axis], below[axis])); };
    const float2 bend = face.curvature;
    const Dual<2> a = 0.5F * bend.x * traced(0) * traced(0) + 0.5F * bend.y * traced(1) * traced(1);
    const Dual<2> b = traced(2) + eye.x * bend.x * traced(0) + eye.y * bend.y * traced(1);
    const float c = eye.z + 0.5F * metal::dot(eye.xy * eye.xy, bend);
    const Dual<2> root = b * b - 4.0F * c * a;
    const Dual<2> reach = 2.0F * c / (sqrt(max(root, 0.0F)) - b);
    const auto met = [&](const int axis) { return eye[axis] + reach * traced(axis); };
    const auto unrolled = [](const Dual<2> along, const float curvature) { return along + curvature * curvature / 6.0F * along * along * along; };
    const Dual<2> across = unrolled(met(0), bend.x);
    const Dual<2> down = unrolled(met(1), bend.y);
    const float3 normal = metal::normalize(float3(bend.x * met(0).value, bend.y * met(1).value, 1.0F));
    const float2 point = root.value > 0.0F ? float2(across.value, down.value) : float2(INFINITY);
    return {point, float2(metal::length(across.slope), metal::length(down.slope)), -metal::normalize(ray), normal, pixel.y / output.y};
}

static inline auto halo_radius(const Display_glass glass) -> float { return 2.0F * glass.thickness / metal::sqrt(glass.index * glass.index - 1.0F); }

// --- [EMISSION]

static inline auto brightest(const Display_view view) -> float { return view.headroom * metal::exp2(-view.exposure); }

static inline auto shutter(const Display_view view, const float rate, const float down) -> float2 { return rate * float2(view.opening + view.readout * down, view.shutter); }

static inline auto emitted(const float3 energy, const float3 prior, const float3 decay, const float duty, const float phase, const float2 window, const float peak) -> float3 {
    const float3 fall = metal::max(decay, FLT_EPSILON);
    const auto given = [&](const float3 light, const float time, const bool begun) {
        const float3 held = metal::clamp(light / peak - fall, duty, 1.0F);
        const float3 since = time - held;
        const float3 ended = metal::floor(since) + 1.0F;
        const float3 started = begun ? -expm1(-ended / fall) : float3(1.0F);
        const float3 stored = metal::exp(-metal::fract(since) / fall) * started / -expm1(-1.0F / fall);
        return light / (held + fall) * (held * metal::floor(time) + metal::min(float3(metal::fract(time)), held) + fall * (ended - stored));
    };
    const auto until = [&](const float time) {
        const float begun = metal::max(time, 0.0F);
        return given(prior, time, false) - given(prior, begun, true) + given(energy, begun, true);
    };
    const float start = window.x - phase;
    return window.y > 0.0F ? (until(start + window.y) - until(start)) / window.y : energy;
}

static inline auto kept(const float3 even, const float3 cells, const float3 open, const Display_view view) -> float3 {
    const float spare = brightest(view) / metal::max(metal::max3(even.r, even.g, even.b), FLT_MIN) - 1.0F;
    const float needed = 1.0F / metal::min3(open.r, open.g, open.b) - 1.0F;
    return metal::mix(even, cells, metal::mix(1.0F, metal::saturate(spare / metal::max(needed, FLT_EPSILON)), view.spill));
}

// --- [HOUSING]

static inline auto lamp(const Display_view view) -> float3 { return metal::normalize(float3(view.lamp) * float3(1.0F, -1.0F, 1.0F)); }

static inline auto mirrored(const Display_glass glass, const Display_view view, const Sight sight) -> float {
    const float away = metal::precise::acos(metal::clamp(metal::dot(metal::reflect(-sight.toward, sight.normal), lamp(view)), -1.0F, 1.0F));
    const float spread = metal::max(glass.coating, FLT_EPSILON);
    const float past = metal::max(away - view.lamp_radius, 0.0F) / spread;
    const float lamp_area = view.lamp_radius * view.lamp_radius;
    const float shining = view.lamp_light * metal::exp(-past * past) * lamp_area / (lamp_area + spread * spread);
    return dielectric_fresnel(sight.upright(), glass.index) * (view.ambient + shining);
}

template <typename Light, typename Halo>
static inline auto viewed(const Display_face face, const Display_view view, const float2 pixel, const float2 output, const Light light, const Halo halo) -> float4 {
    const Sight sight = sighted(face, view, pixel, output);
    const Dual<2> outside = rounded_box(0.5F * float2(face.size), face.corner)(Dual<2>::variable(sight.point.x, 0), Dual<2>::variable(sight.point.y, 1)).distance;
    const float edge = metal::max(sight.step.x, sight.step.y);
    const bool met = metal::all(metal::isfinite(sight.point));
    const float inside = met ? metal::saturate(0.5F - outside.value / edge) : 0.0F;
    const auto framed = [&] {
        const float fading = metal::saturate(1.0F - outside.value / face.bezel);
        const float3 reflected = fading * fading * halo(sight.point - 2.0F * outside.value * outside.slope);
        return metal::saturate(0.5F - (outside.value - face.bezel) / edge) * float4(float3(face.frame) * view.ambient + (face.gloss + float3(face.frame)) * reflected, 1.0F);
    };
    const auto lit = [&] { return light(sight) + float4(float3(view.ambient * face.glass.reflectance + mirrored(face.glass, view, sight)), 0.0F); };
    const float4 shown = metal::mix(met && inside < 1.0F && face.bezel > 0.0F ? framed() : float4(0.0F), inside > 0.0F ? lit() : float4(0.0F), inside);
    return float4(metal::exp2(view.exposure) * shown.rgb, shown.a);
}

}

#endif
