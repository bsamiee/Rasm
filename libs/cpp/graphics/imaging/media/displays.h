#pragma once

#include "../../shading/parameter.h"
#include "../../shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_aperture_capacity = 16, display_turn_limit = 256 };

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
    uint32_t indexed MEANING("1 where texels of the picture drive the openings of a tile in order, a row of tiles to a row of texels");
    uint32_t count MEANING("Openings or triads in the tile, 0 for an even surface");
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
    float reflectance PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Room light the unlit screen returns");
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
static_assert(sizeof(Display_layout) == 600U && alignof(Display_layout) == 4U);
static_assert(sizeof(Display_primaries) == 32U && alignof(Display_primaries) == 4U);
static_assert(sizeof(Display_glass) == 16U && alignof(Display_glass) == 4U);
static_assert(sizeof(Display_face) == 56U && alignof(Display_face) == 4U);
static_assert(sizeof(Display_screen) == 668U && alignof(Display_screen) == 4U);
static_assert(sizeof(Display_view) == 76U && alignof(Display_view) == 4U);
static_assert(sizeof(Display_response) == 28U && alignof(Display_response) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Display_view display_view_front = {
    .distance = 2.0F, .zoom = 1.0F, .photosite = 1.5F, .lamp = {-0.4F, 0.6F, 0.7F}, .lamp_radius = 0.1F, .headroom = 1.0F, .spill = 1.0F};

PRESET Display_primaries display_primaries_rec709 = {.red = {0.64F, 0.33F}, .green = {0.3F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_primaries display_primaries_p3 = {.red = {0.68F, 0.32F}, .green = {0.265F, 0.69F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

#ifdef __METAL_VERSION__

#include "../../shading/color.h"
#include "../../shading/dual.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace display {

// --- [CELLS]

struct Footprint {
    float2 center;
    float2 extent;
};

static inline auto area(const Display_aperture aperture) -> float {
    const float round = metal::min3(aperture.corner, aperture.half_extent[0], aperture.half_extent[1]);
    return 4.0F * aperture.half_extent[0] * aperture.half_extent[1] - (4.0F - M_PI_F) * round * round;
}

static inline auto opening(const Display_aperture aperture, const float2 offset, const float2 width) -> float {
    const float2 reach = aperture.half_extent;
    const float round = metal::min3(aperture.corner, reach.x, reach.y);
    const auto boxed = [&] {
        const float2 overlap = metal::max(metal::min(offset + 0.5F * width, reach) - metal::max(offset - 0.5F * width, -reach), 0.0F) / width;
        return overlap.x * overlap.y * area(aperture) / (4.0F * reach.x * reach.y);
    };
    const auto edged = [&] {
        const float2 local = metal::abs(offset * rotation(aperture.angle)) - reach + round;
        const float distance = metal::length(metal::max(local, 0.0F)) + metal::min(metal::max(local.x, local.y), 0.0F) - round;
        return metal::saturate(0.5F - distance / metal::max(width.x, width.y));
    };
    const bool shaped = round > 0.0F || aperture.angle != 0.0F;
    const float coarse = shaped ? metal::smoothstep(0.5F, 2.0F, metal::max(width.x, width.y) / metal::min(reach.x, reach.y)) : 1.0F;
    return coarse < 1.0F ? metal::mix(edged(), boxed(), coarse) : boxed();
}

static inline auto passes(const Display_aperture aperture) -> float4 {
    const float3 light = aperture.light;
    return float4(metal::any(light > 0.0F) ? light : float3(1.0F), 1.0F);
}

template <typename Layout>
static inline auto openness(const Layout layout) -> float4 {
    const float lanes = metal::any(float2(layout->triad) != 0.0F) ? 3.0F : 1.0F;
    return fold(Steps<display_aperture_capacity>(layout->count), float4(0.0F), [&](const uint index, const float4 held) {
        const Display_aperture aperture = layout->apertures[index];
        return held + passes(aperture) * float4(float3(1.0F), lanes) * area(aperture) / layout->aspect;
    });
}

template <typename Layout, typename Light>
static inline auto arranged(const Layout layout, const float pitch, const Footprint seen, const Light light) -> float3 {
    const float2 tile(1.0F, layout->aspect);
    const float2 triad = layout->triad;
    const bool split = metal::any(triad != 0.0F);
    const bool indexed = layout->indexed != 0U;
    const float lean = metal::tan(layout->slant);
    const float2 upright = seen.center / pitch;
    const float2 point(metal::fma(lean, upright.y, upright.x), upright.y);
    const float2 width = metal::min(seen.extent / pitch, tile);
    return fold(Steps<display_aperture_capacity>(layout->count), float3(0.0F), [&](const uint order, const float3 openings) {
        const Display_aperture aperture = layout->apertures[order];
        const float2 driven((float(order) + 0.5F) / float(layout->count), 0.5F);
        const float2 reach = indexed ? tile / float2(float(layout->count), 1.0F) : 2.0F * float2(aperture.half_extent);
        return fold(Steps<12U>(split ? 12U : 4U), openings, [&](const uint index, const float3 held) {
            const uint lane = index / 4U;
            const float2 home = float2(aperture.center) + float(lane) * triad;
            const float2 cell = metal::floor((point - home) / tile) + float2(index & 1U, (index >> 1U) & 1U);
            const float2 center = home + cell * tile;
            const float covered = opening(aperture, point - center, width);
            const auto lit = [&] {
                const float2 place = indexed ? (cell + driven) * tile : float2(metal::fma(-lean, center.y, center.x), center.y);
                return covered * light(split ? float4(lane == 0U, lane == 1U, lane == 2U, 1.0F) : passes(aperture), place * pitch, reach * pitch);
            };
            return covered > 0.0F ? held + lit() : held;
        });
    });
}

// --- [COLORS]

static inline auto monochrome(const Display_primaries primaries) -> bool { return primaries.red[1] <= 0.0F; }

static inline auto basis(const Display_primaries primaries) -> metal::float3x3 {
    const auto single = [&] {
        const float3 light = metal::max(srgb_of(primaries.white), 0.0F);
        const float3 color = light / rec709_luma(light);
        return metal::float3x3(color * rec709_luma_weights.r, color * rec709_luma_weights.g, color * rec709_luma_weights.b);
    };
    return monochrome(primaries) ? single() : primaries_to_srgb(primaries.red, primaries.green, primaries.blue, primaries.white);
}

// --- [GEOMETRY]

struct Sight {
    float2 point;
    float2 step;
    float3 toward;
    float3 normal;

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
    const Dual<2> x = eye.x + reach * traced(0);
    const Dual<2> y = eye.y + reach * traced(1);
    const auto unrolled = [](const Dual<2> along, const float curvature) { return along + curvature * curvature / 6.0F * along * along * along; };
    const Dual<2> u = unrolled(x, bend.x);
    const Dual<2> v = unrolled(y, bend.y);
    return {root.value > 0.0F ? float2(u.value, v.value) : float2(INFINITY), float2(metal::length(u.slope), metal::length(v.slope)), -metal::normalize(ray), metal::normalize(float3(bend.x * x.value, bend.y * y.value, 1.0F))};
}

static inline auto beyond(const Display_face face, const float2 point) -> float {
    const float2 local = metal::abs(point) - 0.5F * float2(face.size) + face.corner;
    return metal::length(metal::max(local, 0.0F)) + metal::min(metal::max(local.x, local.y), 0.0F) - face.corner;
}

static inline auto within(const Display_face face, const float2 point) -> bool { return metal::all(metal::abs(point) < 0.5F * float2(face.size)); }

static inline auto halo_radius(const Display_glass glass) -> float { return 2.0F * glass.thickness / metal::sqrt(glass.index * glass.index - 1.0F); }

// --- [EMISSION]

static inline auto brightest(const Display_view view) -> float { return view.headroom * metal::exp2(-view.exposure); }

static inline auto shutter(const Display_view view, const float rate, const float down) -> float2 { return rate * float2(view.opening + view.readout * down, view.shutter); }

static inline auto emitted(const float3 energy, const float3 prior, const float3 decay, const float duty, const float phase, const float2 window, const float peak) -> float3 {
    constexpr float faint = 5.0F;
    const float3 fall = metal::max(decay, FLT_EPSILON);
    const float start = window.x - phase;
    const float last = metal::floor(start + window.y);
    const auto spent = [&](const float3 light, const float time) {
        const float3 held = metal::max(light / peak - fall, duty);
        const float since = metal::max(time, 0.0F);
        return metal::min(light / (duty + fall), peak) * (metal::min(since, held) + fall * (1.0F - metal::exp(-metal::max(since - held, 0.0F) / fall)));
    };
    const float3 lasting = metal::max(energy, prior) / peak + faint * fall + duty + window.y;
    const auto shuttered = [&] {
        return fold(Steps<display_turn_limit>(metal::ceil(metal::max3(lasting.x, lasting.y, lasting.z)) + 1.0F), float3(0.0F), [&](const uint index, const float3 held) {
            const float turn = last - float(index);
            const float3 light = turn < 0.0F ? prior : energy;
            return held + spent(light, start + window.y - turn) - spent(light, start - turn);
        }) / window.y;
    };
    return window.y > 0.0F ? shuttered() : energy;
}

static inline auto kept(const float3 even, const float3 cells, const float3 open, const Display_view view) -> float3 {
    const float spare = brightest(view) / metal::max(metal::max3(even.r, even.g, even.b), FLT_MIN) - 1.0F;
    const float needed = 1.0F / metal::min3(open.r, open.g, open.b) - 1.0F;
    return metal::mix(even, cells, metal::mix(1.0F, metal::saturate(spare / metal::max(needed, FLT_EPSILON)), view.spill));
}

// --- [HOUSING]

static inline auto mirrored(const Display_glass glass, const Display_view view, const Sight sight) -> float {
    const float base = (glass.index - 1.0F) / (glass.index + 1.0F);
    const float share = metal::mix(base * base, 1.0F, metal::powr(1.0F - sight.upright(), 5.0F));
    const float3 lamp = metal::normalize(float3(view.lamp) * float3(1.0F, -1.0F, 1.0F));
    const float away = metal::precise::acos(metal::clamp(metal::dot(metal::reflect(-sight.toward, sight.normal), lamp), -1.0F, 1.0F));
    const float spread = metal::max(glass.coating, FLT_EPSILON);
    const float lamp_area = view.lamp_radius * view.lamp_radius;
    return share * view.lamp_light * lamp_area / (lamp_area + spread * spread) * (1.0F - metal::smoothstep(view.lamp_radius - spread, view.lamp_radius + 2.0F * spread, away));
}

template <typename Halo>
static inline auto housed(const Display_face face, const Display_view view, const Sight sight, const float3 picture, const Halo halo) -> float3 {
    const float outside = beyond(face, sight.point);
    const float edge = metal::max(sight.step.x, sight.step.y);
    const float inside = metal::saturate(0.5F - outside / edge);
    const auto framed = [&] {
        const float2 away = safe_normalize(central_difference([&](const float2 at) { return beyond(face, at); }, sight.point, edge));
        const float3 reflected = metal::exp(-3.0F * outside / face.bezel) * halo(sight.point - 2.0F * outside * away);
        return metal::saturate(0.5F - (outside - face.bezel) / edge) * (float3(face.frame) * view.ambient + (face.gloss + float3(face.frame)) * reflected);
    };
    const float3 lit = picture + view.ambient * face.glass.reflectance + mirrored(face.glass, view, sight);
    return metal::exp2(view.exposure) * metal::mix(inside < 1.0F && face.bezel > 0.0F && metal::isfinite(outside) ? framed() : float3(0.0F), lit, inside);
}

}

#endif
