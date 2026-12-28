#pragma once

#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

enum { display_aperture_capacity = 16, display_opening_limit = 6 * display_aperture_capacity, display_constant_halo_axis = 0 };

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
    packed_float2 cells MEANING("Picture cells across and down a tile whose openings come from a picture of it, 0 for one");
    uint32_t staggered MEANING("1 where a second set of the openings sits half a tile across and half a tile down");
    uint32_t indexed MEANING("1 where texels of the picture drive the openings of a tile in order, a row of tiles to a row of texels");
    uint32_t count MEANING("Openings or triads in the tile, 0 for an even surface. A picture bound for the tile takes their place, for a mask of any other shape");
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

typedef struct Display_wall {
    uint32_t columns MEANING("Faces side by side, 0 or 1 for one alone");
    uint32_t rows MEANING("Faces above each other");
    packed_float2 gap MEANING("Room between neighboring pictures in meters, which holds their frames. 0 for the cabinets of a seamless wall");
    float continued PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that room the picture runs on behind");
    float level PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Deviation of brightness between faces in stops") USUAL(0.0F, 0.3F);
    float tint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of each color between faces") USUAL(0.0F, 0.1F);
    uint32_t repeated MEANING("1 where every face shows the whole picture");
    uint32_t seed MEANING("Draw of those differences and of bad cells");
} Display_wall;

typedef struct Display_screen {
    Display_face face;
    Display_wall wall;
    float rate PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Whole pictures shown each second, both fields of an interlaced one among them");
    float leak PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Light that passes a mask or a dark cell");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the tile of openings");
    packed_float3 life MEANING("Years of white light after which each color gives 1/e of what it did, 0 for one that never fades");
    Display_layout layout;
} Display_screen;

// --- [VIEWING]

typedef struct Display_view {
    float distance PARAMETER(parameter_unit_meter, 1e-3F, 1e4F, "Distance from the eye to the face");
    float zoom PARAMETER(parameter_unit_one, 1e-3F, 1e4F, "Picture height as a share of the view height");
    packed_float2 center MEANING("Point of the face in the middle of the view, meters from its center");
    packed_float2 tilt MEANING("Turn of the display about its upright and level axes in radians");
    float photosite PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width in pixels of the window each sample gathers light through, less than 1 letting fine cells beat and 2 a low-pass filter");
    float focus PARAMETER(parameter_unit_meter, 0.0F, 1e4F, "Distance of the plane in focus from the eye, 0 for the middle of the view");
    float aperture PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Diameter of the lens opening, 0 where everything is in focus") USUAL(0.0F, 0.05F);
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
    uint32_t refresh MEANING("Pictures shown since the start, which dither over frames counts");
} Display_view;

typedef struct Display_response {
    packed_float3 rise MEANING("Time in seconds each color takes to brighten by 1 - 1/e");
    packed_float3 fall MEANING("Time in seconds each color takes to darken to 1/e");
    float interval PARAMETER(parameter_unit_second, 0.0F, 10.0F, "Time since the state before");
    float overdrive PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Share of a change a cell is driven past its target by, which leaves a bright or dark edge behind a moving one") USUAL(0.0F, 1.0F);
    float residue PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the last picture that stays however long the new one stands, as in ink") USUAL(0.0F, 0.1F);
} Display_response;

typedef struct Display_wear {
    float interval PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the picture stands on the face") USUAL(0.0F, 5.0F);
} Display_wear;

static_assert(sizeof(Display_aperture) == 36U && alignof(Display_aperture) == 4U);
static_assert(sizeof(Display_layout) == 612U && alignof(Display_layout) == 4U);
static_assert(sizeof(Display_primaries) == 32U && alignof(Display_primaries) == 4U);
static_assert(sizeof(Display_glass) == 16U && alignof(Display_glass) == 4U);
static_assert(sizeof(Display_face) == 56U && alignof(Display_face) == 4U);
static_assert(sizeof(Display_wall) == 36U && alignof(Display_wall) == 4U);
static_assert(sizeof(Display_screen) == 728U && alignof(Display_screen) == 4U);
static_assert(sizeof(Display_view) == 88U && alignof(Display_view) == 4U);
static_assert(sizeof(Display_response) == 36U && alignof(Display_response) == 4U);
static_assert(sizeof(Display_wear) == 4U && alignof(Display_wear) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET Display_view display_view_front = {.distance = 2.0F, .zoom = 1.0F, .photosite = 1.5F, .lamp = {-0.4F, 0.6F, 0.7F}, .lamp_radius = 0.1F, .headroom = 1.0F, .spill = 1.0F};

PRESET Display_primaries display_primaries_rec709 = {.red = {0.64F, 0.33F}, .green = {0.3F, 0.6F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

PRESET Display_primaries display_primaries_p3 = {.red = {0.68F, 0.32F}, .green = {0.265F, 0.69F}, .blue = {0.15F, 0.06F}, .white = {0.3127F, 0.329F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

static inline Display_view display_view_shown(Display_view view, const float rate, const double seconds) {
    const double pictures = (seconds + (double)view.opening) * (double)rate;
    const uint32_t whole = pictures < 1.0 ? 0U : pictures < 4294967295.0 ? (uint32_t)pictures : 0xFFFFFFFFU;
    view.opening = rate > 0.0F ? (float)((pictures - (double)whole) / (double)rate) : view.opening;
    view.refresh += whole;
    return view;
}

#pragma clang diagnostic pop

#else

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"

namespace display {

// --- [WINDOWS]

struct Footprint {
    float2 center;
    float2 extent;
};

template <typename T>
static inline auto risen(const T at) -> T {
    const T held = metal::clamp(at, -1.0F, 1.0F);
    return held * (1.0F + held * held * (0.5F * metal::abs(held) - 1.0F));
}

template <typename T>
static inline auto crossed(const T offset, const T reach, const T width) -> T {
    return risen((offset + reach) / width) - risen((offset - reach) / width);
}

// --- [CELLS]

struct Opening {
    Display_aperture aperture;
    uint order;
    float2 home;
    float4 passed;

    auto rounding() const -> float { return metal::min3(aperture.corner, aperture.half_extent[0], aperture.half_extent[1]); }

    auto area() const -> float { return 4.0F * aperture.half_extent[0] * aperture.half_extent[1] - (4.0F - M_PI_F) * rounding() * rounding(); }

    auto reach() const -> float2 { return aperture.angle != 0.0F ? float2(metal::length(float2(aperture.half_extent))) : float2(aperture.half_extent); }

    auto covered(const float2 offset, const float2 width) const -> float {
        const float2 half_extent = aperture.half_extent;
        const auto boxed = [&] {
            const float2 share = crossed(offset, half_extent, width);
            return share.x * share.y * area() / (4.0F * half_extent.x * half_extent.y);
        };
        const auto edged = [&] {
            const float2 local = offset * rotation(aperture.angle);
            return 0.5F - risen(rounded_box(half_extent, rounding())(local.x, local.y).distance / metal::max(width.x, width.y));
        };
        const bool shaped = rounding() > 0.0F || aperture.angle != 0.0F;
        const float coarse = shaped ? metal::smoothstep(0.5F, 2.0F, metal::max(width.x, width.y) / metal::min(half_extent.x, half_extent.y)) : 1.0F;
        return coarse < 1.0F ? metal::mix(edged(), boxed(), coarse) : boxed();
    }
};

struct No_tile {
    auto bound() const -> bool { return false; }

    auto operator()(const float2, const float2) const -> float4 { return float4(1.0F); }
};

struct Pictured_tile {
    metal::texture2d<float> picture;

    auto bound() const -> bool { return !metal::is_null_texture(picture); }

    auto operator()(const float2 place, const float2 extent) const -> float4 {
        constexpr metal::sampler repeating(metal::coord::normalized, metal::address::repeat, metal::filter::linear, metal::mip_filter::linear, metal::max_anisotropy(8));
        const float3 passed = picture.sample(repeating, place, metal::gradient2d(float2(extent.x, 0.0F), float2(0.0F, extent.y))).rgb;
        return float4(passed, metal::max3(passed.r, passed.g, passed.b));
    }
};

template <typename Screen, typename Tile>
struct Mask {
    Screen screen;
    Tile tile;

    auto extent() const -> float2 { return float2(1.0F, screen->layout.aspect); }

    template <typename State, typename Step>
    auto fold_openings(const State start, const Step step) const -> State {
        const auto layout = &screen->layout;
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
            const float2 home = float2(aperture.center) + float(lane) * triad + 0.5F * float(row) * extent();
            return step(held, Opening{aperture, order, home, float4(passed, 1.0F)});
        });
    }

    auto open() const -> float4 {
        const auto opened = [&](const float4 held, const Opening opening) { return held + opening.passed * (opening.area() / extent().y); };
        return tile.bound() ? tile(float2(0.5F), float2(1.0F)) : screen->layout.count > 0U ? fold_openings(float4(0.0F), opened) : float4(1.0F);
    }

    template <typename Light>
    [[gnu::always_inline]] auto operator()(const Footprint seen, const float2 core, const Light light) const -> float3 {
        const auto layout = &screen->layout;
        const float pitch = screen->pitch;
        const float2 size = extent();
        const auto pictured = [&] {
            const float2 cell = size * pitch / metal::max(float2(layout->cells), 1.0F);
            return light(tile(seen.center / (size * pitch), seen.extent / (size * pitch)), Footprint{(metal::floor(seen.center / cell) + 0.5F) * cell, metal::max(cell, seen.extent)});
        };
        const float2 texel = size / float2(float(layout->count), 1.0F);
        const float2 width = metal::min(seen.extent / pitch, size);
        const float lean = metal::tan(layout->slant);
        const float2 point = float2(seen.center.x + lean * seen.center.y, seen.center.y) / pitch;
        const auto opened = [&](const float3 openings, const Opening opening) {
            const float2 reach = opening.reach() + width;
            const float2 first = metal::ceil((point - opening.home - reach) / size);
            const uint2 counts = uint2(metal::clamp(metal::floor((point - opening.home + reach) / size) - first + 1.0F, 0.0F, 3.0F));
            return fold(Steps<9U>(counts.x * counts.y), openings, [&](const uint corner, const float3 held) {
                const float2 cell = first + float2(uint2(corner % counts.x, corner / counts.x));
                const float2 center = opening.home + cell * size;
                const float covered = opening.covered(point - center, width);
                const auto lit = [&] {
                    const Footprint driven = layout->indexed != 0U
                                                 ? Footprint{(cell * size + float2(float(opening.order) + 0.5F, 0.5F) * texel) * pitch, texel * pitch}
                                                 : Footprint{float2(center.x - lean * center.y, center.y) * pitch, metal::max(2.0F * pitch * float2(opening.aperture.half_extent), seen.extent)};
                    const auto middle = [&] { return opening.covered((point - center) / core.y, width / core.y) / (core.y * core.y); };
                    return (core.x > 0.0F ? metal::mix(covered, middle(), core.x) : covered) * light(opening.passed, driven);
                };
                return covered > 0.0F ? held + lit() : held;
            });
        };
        const bool even = (layout->count == 0U && !tile.bound()) || metal::all(seen.extent >= size * pitch);
        return even ? light(open(), Footprint{seen.center, metal::max(seen.extent, size * pitch)}) : tile.bound() ? pictured() : fold_openings(float3(0.0F), opened);
    }
};

template <typename Screen, typename Tile>
Mask(Screen, Tile) -> Mask<Screen, Tile>;

// --- [COLORS]

static inline auto monochrome(const Display_primaries primaries) -> bool { return primaries.red[1] <= 0.0F; }

static inline auto colored(const Display_primaries primaries, const float3 drive) -> float3 {
    const auto mixed = [&] { return primary_matrix(primaries.red, primaries.green, primaries.blue, primaries.white) * drive; };
    const float3 light = monochrome(primaries) ? tristimulus(primaries.white) * luminance(drive) : mixed();
    const float3 shown = metal::max(transform(rec709_gamut.from_xyz) * light, 0.0F);
    return shown * safe_div(light.y, luminance(shown));
}

static inline auto unworn(const packed_float3 life, const float3 dose) -> float3 {
    const float3 years = life;
    return metal::select(float3(1.0F), metal::exp(-dose / metal::max(years, FLT_MIN)), years > 0.0F);
}

// --- [GEOMETRY]

struct Sight {
    float2 point;
    float2 step;
    float3 toward;
    float3 normal;
    float down;
    float blur;

    auto footprint(const Display_face face, const Display_view view) const -> Footprint {
        const float2 sharp = step * view.photosite;
        return {point + 0.5F * float2(face.size), metal::sqrt(sharp * sharp + blur * blur)};
    }

    auto upright() const -> float { return metal::saturate(metal::dot(toward, normal)); }
};

struct Wall_face {
    float2 first;
    float2 span;
    float2 center;
    float3 light;
    uint2 index;

    auto place(const float2 point) const -> float2 { return (first + point) / span; }
};

[[gnu::always_inline]] static inline auto sighted(const Display_face face, const float tall, const Display_view view, const float2 center, const float2 pixel, const float2 output) -> Sight {
    const float2 turn = bearing(view.tilt[0]);
    const float2 nod = bearing(view.tilt[1]);
    const float3 forward(nod.x * turn.y, -nod.y, nod.x * turn.x);
    const float3 right(turn.x, 0.0F, -turn.y);
    const float3 below = metal::cross(forward, right);
    const float scale = tall / (view.zoom * output.y * view.distance);
    const float2 image = (pixel - 0.5F * output) * scale;
    const float3 eye = forward * view.distance + float3(center, 0.0F);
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
    const float blur = view.aperture * metal::abs(reach.value / (view.focus > 0.0F ? view.focus : view.distance) - 1.0F);
    return {point, float2(metal::length(across.slope), metal::length(down.slope)), -metal::normalize(ray), normal, pixel.y / output.y, blur};
}

static inline auto halo_radius(const Display_glass glass) -> float { return 2.0F * glass.thickness / metal::sqrt(glass.index * glass.index - 1.0F); }

// --- [WALLS]

static inline auto faces(const Display_wall wall) -> uint2 { return metal::max(uint2(wall.columns, wall.rows), 1U); }

static inline auto pictures(const Display_wall wall) -> uint2 { return wall.repeated != 0U ? uint2(1U) : faces(wall); }

static inline auto wall_index(const Display_face face, const Display_wall wall, const float2 point) -> uint2 {
    const float2 count = float2(faces(wall));
    return uint2(metal::clamp(metal::floor(point / (float2(face.size) + float2(wall.gap)) + 0.5F * count), 0.0F, count - 1.0F));
}

static inline auto wall_face(const Display_face face, const Display_wall wall, const uint2 at) -> Wall_face {
    const float2 count = float2(faces(wall));
    const float2 size = face.size;
    const float2 pitch = size + float2(wall.gap);
    const float2 index = float2(at);
    const float2 behind = wall.continued * float2(wall.gap);
    const float4 draws = normal_draws(int2(at), branch(wall.seed, 0U));
    const float3 light = metal::exp2(wall.level * draws.x) * metal::max(1.0F + wall.tint * draws.yzw, 0.0F);
    const bool whole = wall.repeated != 0U;
    return {whole ? float2(0.0F) : index * (size + behind), whole ? size : count * (size + behind) - behind, (index + 0.5F - 0.5F * count) * pitch, light, at};
}

// --- [EMISSION]

static inline auto brightest(const Display_view view) -> float { return view.headroom * metal::exp2(-view.exposure); }

static inline auto shutter(const Display_view view, const float rate, const float down) -> float2 { return rate * float2(view.opening + view.readout * down, view.shutter); }

static inline auto emitted(const float3 energy, const float3 prior, const float3 decay, const float duty, const float3 phase, const float2 window, const float peak) -> float3 {
    const float3 fall = metal::max(decay, FLT_EPSILON);
    const auto given = [&](const float3 light, const float3 time, const bool begun) {
        const float3 held = metal::clamp(light / peak - fall, duty, 1.0F);
        const float3 since = time - held;
        const float3 ended = metal::floor(since) + 1.0F;
        const float3 started = begun ? -expm1(-ended / fall) : float3(1.0F);
        const float3 stored = metal::exp(-metal::fract(since) / fall) * started / -expm1(-1.0F / fall);
        return light / (held + fall) * (held * metal::floor(time) + metal::min(metal::fract(time), held) + fall * (ended - stored));
    };
    const auto until = [&](const float3 time) {
        const float3 begun = metal::max(time, 0.0F);
        return given(prior, time, false) - given(prior, begun, true) + given(energy, begun, true);
    };
    const float3 start = window.x - phase;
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
[[gnu::always_inline]] static inline auto viewed(const Display_face face, const Display_wall wall, const Display_view view, const float2 pixel, const float2 output, const Light light, const Halo halo)
    -> float4 {
    const float2 count = float2(faces(wall));
    const float2 center = view.center;
    const float tall = count.y * (face.size[1] + wall.gap[1]) - wall.gap[1];
    const auto flat = [&] { return sighted(with<&Display_face::curvature>(face, packed_float2(0.0F)), tall, view, center, pixel, output).point; };
    const Wall_face shown = wall_face(face, wall, metal::any(count > 1.0F) ? wall_index(face, wall, flat()) : uint2(0U));
    const Sight sight = sighted(face, tall, view, center - shown.center, pixel, output);
    const Dual<2> outside = rounded_box(0.5F * float2(face.size), face.corner)(Dual<2>::variable(sight.point.x, 0), Dual<2>::variable(sight.point.y, 1)).distance;
    const float edge = metal::max(sight.step.x, sight.step.y) + sight.blur;
    const bool met = metal::all(metal::isfinite(sight.point));
    const float inside = met ? metal::saturate(0.5F - outside.value / edge) : 0.0F;
    const auto framed = [&] {
        const float fading = metal::saturate(1.0F - outside.value / face.bezel);
        const float3 reflected = fading * fading * halo(sight.point - 2.0F * outside.value * outside.slope, shown);
        return metal::saturate(0.5F - (outside.value - face.bezel) / edge) * float4(float3(face.frame) * view.ambient + (face.gloss + float3(face.frame)) * reflected, 1.0F);
    };
    const auto lit = [&] { return float4(shown.light, 1.0F) * light(sight, shown) + float4(float3(view.ambient * face.glass.reflectance + mirrored(face.glass, view, sight)), 0.0F); };
    const float4 seen = metal::mix(met && inside < 1.0F && face.bezel > 0.0F ? framed() : float4(0.0F), inside > 0.0F ? lit() : float4(0.0F), inside);
    return float4(metal::exp2(view.exposure) * seen.rgb, seen.a);
}

}

#endif
