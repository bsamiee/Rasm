#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"

#include "frame.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/cellular.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/bezier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { imaging_film_gate_stream = 0x67617465, imaging_film_gate_lobes = 6 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_mark : uint32_t {
    imaging_film_mark_stroke MEANING("Scratch, tear, splice or tape"),
    imaging_film_mark_particle MEANING("Dust, or a chip of the emulsion"),
    imaging_film_mark_fiber MEANING("Hair or lint"),
    imaging_film_mark_mold,
    imaging_film_mark_water MEANING("Rings a drop leaves as it dries"),
    imaging_film_mark_picture MEANING("Marks a maker photographed or painted"),
    imaging_film_mark_path MEANING("Scratch a maker drew, as points")
} imaging_film_mark;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_place : uint32_t {
    imaging_film_place_strip MEANING("Travels with the film"),
    imaging_film_place_gate MEANING("Stays in place as the film passes")
} imaging_film_place;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_damage_limit : uint32_t {
    imaging_film_damage_limit_populations = 64U,
    imaging_film_damage_limit_events = 16U,
    imaging_film_damage_limit_points MEANING("Points of one path") = 256U,
    imaging_film_damage_limit_crowd MEANING("Marks in one cell, whose sides are the least powers of two that hold the longest mark") = 1024U,
    imaging_film_damage_limit_listed MEANING("Marks a thread group lists before each pixel searches for itself") = 768U
} imaging_film_damage_limit;

typedef struct SUBJECT(age) imaging_film_seepage {
    float reach PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+5F, "Distance from the outline of the mark to which a liquid ran, where it dried to a line. 0 for none") USUAL(0.0F, 3000.0F);
    float lobes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of that distance along the outline, as a share of it");
    float loosened PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way out over which the soft emulsion drew together into islands, farthest apart at the mark");
    float cracked PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way out over which it cracked as it dried");
    float cell PARAMETER(parameter_unit_micrometer, 1.0F, 1.0e+5F, "Size of the islands and of the cells between the cracks") USUAL(50.0F, 1000.0F);
    float crack PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Width of a crack") USUAL(0.0F, 60.0F);
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Depth to which the film lies open between the islands") USUAL(0.0F, 30.0F);
    float rim PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Width of the line where the liquid stopped, on its inner side") USUAL(0.0F, 200.0F);
    packed_float3 deposit PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density that dried in that line and in the cracks, 1 of each for a neutral one") USUAL(0.0F, 1.0F)
        LANES("cyan", "magenta", "yellow");
    packed_float3 bleaching PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each dye the liquid took along") LANES("cyan", "magenta", "yellow");
} imaging_film_seepage;

typedef struct SUBJECT(age) imaging_film_marks {
    imaging_film_mark shape;
    imaging_film_place place MEANING("Whether the marks travel with the strip or sit in the gate");
    imaging_film_span span MEANING("Frames the marks are there. One set by hand on the strip lies on the first of them");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0e+4F, "Marks on a square centimeter of new film, on average. One mark is set by hand where this and what a run adds are 0")
        USUAL(0.0F, 100.0F);
    float gained PARAMETER(parameter_unit_one, 0.0F, 1.0e+4F, "Marks on a square centimeter each run through a projector adds, in place beside those before") USUAL(0.0F, 1.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the film left clear between bursts of marks, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+7F, "Size of a burst");
    float size PARAMETER(
        parameter_unit_micrometer, 0.0F, 1.0e+7F, "Median length or diameter, or the width of a picture. 0 for a stroke that runs through its span, or from copy to copy at an interval");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float width PARAMETER(parameter_unit_micrometer, 0.5F, 5.0e+4F, "Width of a stroke, a fiber, a hypha or the rim of a stain");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stroke's length over which its ends narrow");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline, or of the width of a stroke, as a share of its size");
    float angle PARAMETER(parameter_unit_radian, -INFINITY, INFINITY, "Direction against the travel of the film") USUAL(-3.1415927F, 3.1415927F);
    float angle_spread PARAMETER(parameter_unit_radian, 0.0F, 3.1415927F, "Deviation of the direction");
    float curl PARAMETER(parameter_unit_radian, 0.0F, 12.0F, "Turn from one end to the other");
    float wander PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+5F, "Deviation of the place: along a stroke, from copy to copy, and from frame to frame in the gate") USUAL(0.0F, 100.0F);
    float pace PARAMETER(parameter_unit_hertz, 0.0F, 1.0e+5F, "Changes of place and strength each second as the film runs") USUAL(0.0F, 500.0F);
    float variation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the strength that differs from mark to mark and comes and goes at that pace");
    float depth PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Depth cut from the surface, past the last layer for a hole") USUAL(0.0F, 30.0F);
    float opacity PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the matter of the mark, or of the walls of a scratch where they turn light away");
    float thinning PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Loss of that density as a mark grows. At 1 a speck twice the median size is half as dense");
    float height PARAMETER(parameter_unit_micrometer, 0.0F, 2000.0F, "Mean distance of the mark from the plane in focus") USUAL(0.0F, 200.0F);
    float shadow PARAMETER(parameter_unit_one, 0.0F, 6.0F, "Density of the shadow the mark casts on the film against its own, or of the line along the edges of a stroke") USUAL(0.0F, 1.0F);
    float clearness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its density the middle of a fiber lacks, which leaves its outline dark");
    float across PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Place of a mark set by hand, from the middle of the film");
    float along PARAMETER(parameter_unit_one, -0.5F, 0.5F, "Its place along the film in frames from the middle of the first, -0.5 for the line before it");
    float interval PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames from one copy of it to the next, 0.25 for one at each of four perforations, 0 for a single mark. Copies share one shape")
        USUAL(0.0F, 24.0F);
    uint32_t drawing PARAMETER(parameter_unit_one, 0, 2048, "Slice of the drawings that a picture takes, counted from 1");
    uint32_t columns PARAMETER(parameter_unit_one, 0, 64, "Marks side by side in the drawing, of which each mark takes one. 0 for one");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 64, "Rows of them");
    uint32_t first_point SUPPLIED("First of its points among those that follow the marks");
    uint32_t points SUPPLIED("Points of a path");
    uint32_t seed SEED("Draw of these marks alone, so they can be dealt again while the others stay");
    imaging_film_seepage seepage MEANING("Liquid that ran into the film from the mark, as cement from a splice or water from a drop");
    float misalignment PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Shift across the strip from this joint onward. Each strip mark adds its shift at its first frame and along position")
        USUAL(-1000.0F, 1000.0F);
} imaging_film_marks;

typedef struct SUBJECT(pattern) imaging_film_event {
    imaging_film_span span;
    float lift PARAMETER(parameter_unit_one, -1.0F, 100.0F, "Marks of every population gained over these frames, as a share of the usual number. -1 leaves none") USUAL(0.0F, 10.0F);
} imaging_film_event;

typedef struct MEANING("Point of a scratch drawn by hand, in shares of the size of its marks") SUBJECT(age) imaging_film_point {
    float across PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place across the film in shares of the size of the path");
    float along PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Place along the film in the same shares");
    float width PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Width against the one the marks state");
    float pressure PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Depth and density against theirs");
} imaging_film_point;

typedef struct SUBJECT(age) imaging_film_marking {
    imaging_film_frame frame SUPPLIED("Film the marks lie on, and where the frame lies on it");
    float amount PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Scattered marks against the number each population states") USUAL(0.0F, 2.0F);
    uint32_t runs PARAMETER(parameter_unit_one, 0, 1000000, "Times the film has run through a projector, by which each population gains its marks") USUAL(0, 500);
    packed_float2 lamp PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Travel of a shadow across the picture for each um of height, the slant of the lamp") USUAL(-2.0F, 2.0F) LANES("across", "down");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um of height, the reciprocal of the f-number of the lens that looks at the film") USUAL(0.1F, 0.5F);
    float wetting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a scratch the liquid of a wet gate fills, which keeps its walls from turning light away");
    uint32_t marks SUPPLIED("Records of marks that follow");
    uint32_t events SUPPLIED("Events that follow the marks. The points of every path follow the events");
} imaging_film_marking;

typedef struct SUBJECT(age) imaging_film_contact {
    packed_float3 fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each dye lost where the layers of the roll touched, as in film that smells of vinegar. 0 for none")
        LANES("cyan", "magenta", "yellow");
    float roll PARAMETER(parameter_unit_micrometer,
        0.0F,
        1.0e+6F,
        "Radius at which the film lay wound. Under its pull a mark holds the next layer off, and keeps the dye, as far as the root of twice its height times this radius") USUAL(2.0e+4F, 2.0e+5F);
    float softness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that distance over which the loss comes in");
    float edge PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+5F, "Distance from the sides of the picture along the film within which the loss comes in, as the edges of a strip curl apart")
        USUAL(0.0F, 3000.0F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of the loss over the film, as the layers pressed unevenly") USUAL(0.0F, 0.6F);
    float unevenness_size PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+6F, "Size of the areas that pressed alike");
} imaging_film_contact;

typedef struct SUBJECT(age) imaging_film_damage {
    imaging_film_marking marking;
    packed_float3 fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cyan, magenta and yellow dye lost with age") LANES("cyan", "magenta", "yellow");
    float stain PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Yellow density that age leaves in the gelatin") USUAL(0.0F, 0.3F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of density over the film from uneven development") USUAL(0.0F, 0.1F);
    float unevenness_size PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+6F, "Size of the uneven areas");
    imaging_film_contact contact MEANING("Decay of a roll whose layers touched");
    packed_float3 depths SUPPLIED("Depths of the dyes the marks cut through, which imaging_film_dye_depths gives for a stock") LANES("cyan", "magenta", "yellow");
    uint32_t pictured SUPPLIED("1 for a finished picture, whose density is read back to that of its film, 0 for the dyes of a film");
} imaging_film_damage;

typedef struct SUBJECT(motion) imaging_film_slip {
    int32_t frame MEANING("Frame at which the film slips");
    float distance PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Frames it slips by, 0 for none") USUAL(-1.0F, 1.0F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames over which the picture comes back, 0 where nobody frames it again") USUAL(0.0F, 48.0F);
} imaging_film_slip;

typedef enum __attribute__((enum_extensibility(closed))) imaging_film_gate_constant : uint32_t {
    imaging_film_gate_constant_drawn MEANING("1 where the light comes from film whose grain is drawn already, which a move by part of a pixel then keeps"),
    imaging_film_gate_constant_marked MEANING("1 where marks on the gate can cast a shadow")
} imaging_film_gate_constant;

typedef struct SUBJECT(motion) imaging_film_gate {
    imaging_film_marking marking;
    packed_float2 opening PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Aperture relative to the frame. Values above one expose frame lines") LANES("width", "height") USUAL(0.9F, 1.1F);
    packed_float2 center PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Cut offset from frame center") LANES("right", "down");
    float corner PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Corner radius");
    float clearance PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Mask to film distance. Shadow width equals clearance divided by f-number");
    packed_float2 burrs PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Edge roughness fixed to the gate") LANES("height", "spacing");
    float bevel PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Reflecting rim width");
    float reflection PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the lamp reflected by the bevel");
    packed_float2 shift PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Place of the picture across and along the film, as it is framed. Film that crept on lies below 0 along it")
        LANES("across", "along");
    packed_float2 weave PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of that place across and along the film") USUAL(0.0F, 30.0F) LANES("across", "along");
    float pace PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of weave and focus each second") USUAL(0.0F, 24.0F);
    float jump PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Deviation of the step from frame to frame along the film") USUAL(0.0F, 30.0F);
    imaging_film_slip slip;
    float breathing PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the film out of the plane in focus") USUAL(0.0F, 60.0F);
    float focal_length PARAMETER(parameter_unit_micrometer, 1.0e+3F, 1.0e+6F, "Focal length of the projector or scanner lens");
    float flicker PARAMETER(parameter_unit_stop, 0.0F, 8.0F, "Deviation of the lamp's light from frame to frame") USUAL(0.0F, 0.3F);
    float flutter PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of that light each second") USUAL(0.0F, 24.0F);
    int32_t stood SUPPLIED("Frames the shutter showed while the film stood still, through which the lamp flickers on");
} imaging_film_gate;

static_assert(sizeof(imaging_film_seepage) == 56U && sizeof(imaging_film_marks) == 200U && alignof(imaging_film_marks) == 4U && sizeof(imaging_film_contact) == 32U);
static_assert(sizeof(imaging_film_event) == 16U && sizeof(imaging_film_point) == 16U && sizeof(imaging_film_marking) == 88U && sizeof(imaging_film_slip) == 12U);
static_assert(sizeof(imaging_film_damage) == 160U && alignof(imaging_film_damage) == 4U && sizeof(imaging_film_gate) == 184U && alignof(imaging_film_gate) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

MEANING("Um the film stands off the plane in focus") [[gnu::always_inline]] static inline float imaging_film_gate_lifted(const imaging_film_gate gate) {
    return gate.breathing != 0.0F ? gate.breathing * imaging_film_drift(gate.marking.frame, imaging_film_gate_stream + 2U, gate.pace) : 0.0F;
}

MEANING("Radius in um of the blur of film that stands off the plane in focus") [[gnu::always_inline]] static inline float imaging_film_gate_blur(const imaging_film_gate gate) {
    const float lifted = imaging_film_gate_lifted(gate);
    return 0.5F * (lifted < 0.0F ? -lifted : lifted) * gate.marking.defocus;
}

MEANING("Where the gate holds the film of this frame") [[gnu::always_inline]] static inline imaging_film_motion imaging_film_gate_moved(const imaging_film_gate gate) {
    const imaging_film_frame frame = gate.marking.frame;
    const float every_frame = frame.gauge.rate < 0.0F ? -frame.gauge.rate : frame.gauge.rate;
    const float since = STATIC_CAST(float, STATIC_CAST(int64_t, frame.index) - gate.slip.frame);
    const float settled = gate.slip.settling > 0.0F ? since < gate.slip.settling ? since / gate.slip.settling : 1.0F : 0.0F;
    const float slipped = since < 0.0F ? 0.0F : 1.0F - settled * settled * (3.0F - 2.0F * settled);
    const float across = gate.shift.x + (gate.weave.x != 0.0F ? gate.weave.x * imaging_film_drift(frame, imaging_film_gate_stream, gate.pace) : 0.0F);
    const float along = gate.shift.y + (gate.weave.y != 0.0F ? gate.weave.y * imaging_film_drift(frame, imaging_film_gate_stream + 1U, gate.pace) : 0.0F)
                        + (gate.jump != 0.0F ? gate.jump * imaging_film_drift(frame, imaging_film_gate_stream + 3U, every_frame) : 0.0F) + gate.slip.distance * slipped * frame.gauge.pitch;
    const float cosine = PRECISE(cos)(frame.gauge.travel);
    const float sine = PRECISE(sin)(frame.gauge.travel);
    const imaging_film_motion motion = {
        .shift = {cosine * across + sine * along, cosine * along - sine * across}, .reduction = gate.focal_length > 0.0F ? imaging_film_gate_lifted(gate) / gate.focal_length : 0.0F
    };
    return motion;
}

MEANING("Pixels across and down the picture by which a joint moves the following strip") MEMBER(imaging_film_frame, spliceShift(self:misalignment:)) static inline packed_float2
imaging_film_splice_shift(const imaging_film_frame frame, const float misalignment) {
    const float pixels = misalignment == 0.0F ? 0.0F : misalignment / (frame.pixel * (1.0F + frame.motion.reduction));
    const packed_float2 shift = {pixels * PRECISE(cos)(frame.gauge.travel), -pixels * PRECISE(sin)(frame.gauge.travel)};
    return shift;
}

#ifndef __METAL_VERSION__

MEANING("Gate while film stands in it. The film creeps on and the lamp flickers through the frames it would have shown") MEMBER(imaging_film_gate,
    stopped(self:by:rate:at:)) static inline imaging_film_gate imaging_film_gate_stopped(const imaging_film_gate gate, const imaging_film_stop stop, const float rate, const double seconds) {
    imaging_film_gate stopped = gate;
    stopped.shift.y -= imaging_film_crawled(stop, seconds);
    const double elapsed = imaging_film_stood(stop, seconds) * STATIC_CAST(double, rate);
    const double nearest = elapsed + (elapsed < 0.0 ? -0.5 : 0.5);
    const double first = STATIC_CAST(double, INT32_MIN) - STATIC_CAST(double, gate.stood);
    const double last = STATIC_CAST(double, INT32_MAX) - STATIC_CAST(double, gate.stood);
    const int64_t frames = STATIC_CAST(int64_t, nearest < first ? first : nearest < last ? nearest : last);
    stopped.stood = STATIC_CAST(int32_t, frames + gate.stood);
    return stopped;
}

MEANING("Um across and down the picture from a place on the screen to the farthest film that lights it, infinite once the frame leaves for the next")
MEMBER(imaging_film_gate, reach(self:)) static inline packed_float2
imaging_film_gate_reach(const imaging_film_gate gate) {
    const imaging_film_gauge gauge = gate.marking.frame.gauge;
    const imaging_film_motion held = gate.marking.frame.motion;
    const imaging_film_motion moved = imaging_film_gate_moved(gate);
    const float across = __builtin_fabsf(held.shift.x) + __builtin_fabsf(moved.shift.x);
    const float down = __builtin_fabsf(held.shift.y) + __builtin_fabsf(moved.shift.y);
    const float wider = 0.5F * (__builtin_fabsf(held.reduction) + __builtin_fabsf(moved.reduction));
    const float blur = imaging_film_gate_blur(gate);
    const float cosine = __builtin_fabsf(__builtin_cosf(gauge.travel));
    const float sine = __builtin_fabsf(__builtin_sinf(gauge.travel));
    const packed_float2 beside = {across + wider * gauge.picture.x + blur, down + wider * gauge.picture.y + blur};
    const packed_float2 whole = {__builtin_inff(), __builtin_inff()};
    return (cosine * gauge.picture.y + sine * gauge.picture.x) * (1.0F + 2.0F * wider) + 2.0F * (cosine * down + sine * across) > gauge.pitch ? whole : beside;
}

#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Film_rows {
    const device imaging_film_marks* marks;
    const device imaging_film_event* events;
    const device imaging_film_point* points;

    static auto after(const device void* const first, const imaging_film_marking marking) -> Film_rows {
        const device imaging_film_marks* const marks = static_cast<const device imaging_film_marks*>(first);
        const device imaging_film_event* const events = reinterpret_cast<const device imaging_film_event*>(marks + marking.marks);
        return {marks, events, reinterpret_cast<const device imaging_film_point*>(events + marking.events)};
    }

    auto shift(const imaging_film_frame frame, const uint count, const float2 place) const -> float2 {
        const float along = (frame.axes() * frame.point(place)).y;
        const float distance = fold(Steps<imaging_film_damage_limit_populations>(count), 0.0F, [&](const uint index, const float held) {
            const device imaging_film_marks& mark = marks[index];
            const float joint = (float(long(mark.span.first) - long(frame.index)) + mark.along) * frame.gauge.pitch;
            return mark.place == imaging_film_place_strip && along >= joint ? held + mark.misalignment : held;
        });
        return float2(imaging_film_splice_shift(frame, distance));
    }
};

struct Film_drawings {
    metal::texture2d_array<float, metal::access::sample> pictures;
    metal::texture2d<float, metal::access::sample> guide;

    auto tall(const device imaging_film_marks& kind) const -> float {
        const bool drawn = kind.shape == imaging_film_mark_picture && !metal::is_null_texture(pictures);
        return drawn ? float(pictures.get_height()) * float(metal::max(kind.columns, 1U)) / (float(pictures.get_width()) * float(metal::max(kind.rows, 1U))) : 1.0F;
    }

    auto seen(const uint slice, const float2 place, const float span) const -> float4 {
        const bool drawn = !metal::is_null_texture(pictures) && slice - 1U < pictures.get_array_size();
        return drawn ? pictures.sample(edge_trilinear, place, slice - 1U, metal::level(metal::log2(metal::max(span * float(pictures.get_width()), 1.0F)))) : float4(1.0F, 1.0F, 1.0F, 0.0F);
    }

    auto wanted(const float2 place) const -> float { return metal::saturate(sampled_or(guide, place, float4(1.0F)).r); }
};

struct Film_found {
    float2 at;
    uint key;
    uint kind;
};

struct Film_candidate {
    Film_found found;
    bool kept;
};

struct Film_layers {
    float3 dyes;
    float3 depths;
    float3 tops;

    static auto of(const float3 dyes, const float3 depths) -> Film_layers {
        const auto above = [&](const float3 other) { return metal::select(float3(0.0F), other, other < depths); };
        return {dyes, depths, metal::max(above(depths.yzx), above(depths.zxy))};
    }

    auto opened(const float depth) const -> float3 { return metal::exp10(dyes * metal::saturate((depth - tops) / metal::max(depths - tops, FLT_MIN))); }
};

struct Film_sight {
    float pixel;
    float focus;
    float matter;
    float cut;
    float2 lamp;
    float wetting;
    float turns;
    float pace;

    auto blur(const float height) const -> float { return metal::length(float2(pixel, height * focus)); }
};

struct Film_trace {
    float share;
    float4 light;
    float rim;

    auto density(const float strength) const -> float4 { return -metal::log10(metal::max(1.0F - strength * share * (1.0F - light), 1.0e-6F)) + float4(0.0F, 0.0F, 0.0F, strength * rim); }
};

struct Film_mark {
    static constexpr constant float longest_rise = 1.75F;

    const device imaging_film_marks* kind;
    float median;
    float size;
    float tall;
    float turn;
    uint key;
    float4 draw;
    metal::float2x2 axes;

    // --- [REACH]

    static auto body(const device imaging_film_marks& kind, const float size, const float tall) -> float2 {
        constexpr float frayed = 2.0F;
        switch (kind.shape) {
        case imaging_film_mark_stroke:
            return float2(0.5F * size, 0.125F * size * kind.curl + 3.0F * (kind.wander + kind.width));
        case imaging_film_mark_particle:
            return float2(0.85F * size * (1.0F + frayed * kind.roughness));
        case imaging_film_mark_fiber:
            return float2(size + 2.0F * kind.width);
        case imaging_film_mark_mold:
            return float2(0.7F * size);
        case imaging_film_mark_water:
            return float2(0.65F * size * (1.0F + frayed * kind.roughness) + 6.0F * kind.width);
        case imaging_film_mark_picture:
            return float2(0.5F * size * metal::length(float2(1.0F, tall)));
        case imaging_film_mark_path:
            return float2(M_SQRT1_2_F * size + 3.0F * (kind.wander + kind.width));
        }
    }

    static auto reach(const device imaging_film_marks& kind, const Mark_law mark_law, const float tall) -> float2 {
        const float2 half_size = body(kind, mark_law.longest(), tall);
        const float lean = mark_law.leaning(0.5F * kind.curl);
        return kind.shape == imaging_film_mark_stroke ? float2(half_size.x * lean + half_size.y, half_size.x + half_size.y) : half_size;
    }

    MEANING("Um around a ridge as high as the mark at which the next layer of a roll comes to lie on the film again") static auto bridged(const float height, const float roll) -> float {
        return metal::sqrt(2.0F * height * roll);
    }

    static auto softness(const device imaging_film_marks& kind, const imaging_film_marking marking) -> float {
        constexpr float lobed = 2.0F;
        constexpr float dried = 6.0F;
        const float thrown = kind.shadow > 0.0F ? 1.0F + metal::length(float2(marking.lamp)) : marking.defocus;
        const float seeped = kind.seepage.reach > 0.0F ? kind.seepage.reach * (1.0F + lobed * kind.seepage.lobes) + dried * kind.seepage.rim : 0.0F;
        return marking.frame.pixel + longest_rise * kind.height * metal::max(thrown, marking.defocus) + seeped;
    }

    static auto box_distance(const float2 half_extent, const float2 at) -> float { return rounded_box(half_extent, 0.0F)(at.x, at.y).distance; }

    static auto rim_band(const float distance, const float spread, const float band) -> float { return metal::exp(-metal::abs(distance) / metal::max(spread, 0.5F * band)); }

    static auto path_along(const Polyline_nearest touch) -> float2 { return float2(touch.run, touch.side * metal::sqrt(touch.squared)); }

    auto reached(const float2 local, const float beyond) const -> bool { return metal::all(metal::abs(local) < body(*kind, size, tall) + beyond); }

    // --- [VARIATION]

    template <typename Point>
    auto waver(const Point at, const uint stream) const -> float {
        constexpr float finer = 5.5F;
        constexpr float weaker = 0.45F;
        const auto noise = [&](const float rate, const uint octave) { return gradient_noise(at * rate, branch(key, 2U * stream + octave)); };
        return (noise(1.0F, 0U) + weaker * noise(finer, 1U)) * metal::rsqrt(1.0F + weaker * weaker);
    }

    auto pressed(const float turns) const -> float { return metal::saturate(1.0F - kind->variation * (1.4F * draw.x - 0.45F * waver(turns, 0U))); }

    auto passed(const Film_sight sight, const Film_layers layers, const float depth, const float density) const -> float4 {
        return float4(layers.opened(sight.cut * depth), metal::exp10(-sight.matter * density));
    }

    // --- [LINES]

    auto unrolled(const float2 at) const -> float2 {
        const float radius = safe_div(size, turn, INFINITY);
        const float side = metal::sign(radius);
        const float2 out(at.x, radius - at.y);
        return metal::isfinite(radius) ? float2(metal::precise::atan2(out.x * side, out.y * side) * radius, radius - side * metal::length(out)) : at;
    }

    MEANING("Um aside from the middle of a line, which strays as it runs") auto strayed(const float2 along, const Film_sight sight) const -> float {
        return along.y + kind->wander * waver(sight.turns + along.x * sight.pace, 1U);
    }

    auto groove(const float2 along, const float2 drawn, const float2 normal, const Film_sight sight, const Film_layers layers) const -> Film_trace;

    auto stroke(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float2 path = unrolled(local);
        const float tip = metal::saturate(1.0F - 2.0F * metal::abs(path.x) / size);
        const float narrowed = metal::sqrt(metal::saturate(safe_div(tip, kind->taper, float(tip > 0.0F))));
        return groove(path, float2(narrowed, 1.0F), float2(0.0F, 1.0F), sight, layers);
    }

    auto nearest(const float2 local, const Film_rows rows) const -> Polyline_nearest {
        struct Walk {
            Polyline_nearest found;
            float3 last;
        };

        const device imaging_film_point* const points = rows.points + kind->first_point;
        const auto place = [&](const uint index) { return size * float2(points[index].across, points[index].along); };
        const Steps<uint(imaging_film_damage_limit_points) - 1U> segments(metal::subsat(kind->points, 1U));
        return fold(segments, Walk{{}, float3(place(0U), 0.0F)}, [&](const uint index, const Walk held) {
            const float2 next = place(index + 1U);
            const float3 to(next, held.last.z + metal::distance(held.last.xy, next));
            return Walk{held.found.against(local, held.last, to, index), to};
        }).found;
    }

    auto path(const float2 local, const Film_rows rows, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const auto drawn = [&] {
            const Polyline_nearest touch = nearest(local, rows);
            const device imaging_film_point* const pair = rows.points + kind->first_point + touch.segment;
            const float2 pen = metal::mix(float2(pair[0].width, pair[0].pressure), float2(pair[1].width, pair[1].pressure), touch.share);
            return groove(path_along(touch), pen, float2(-touch.heading.y, touch.heading.x), sight, layers);
        };
        return kind->points > 1U ? drawn() : Film_trace{0.0F, float4(1.0F), 0.0F};
    }

    MEANING("Way along a hair and aside from its middle, then the slope of its waves") auto strung(const float2 local) const -> float3 {
        constexpr float waves = 0.7F * math_tau;
        constexpr float hooked = 0.2F;
        const float swing = 0.04F * turn;
        const float along = metal::clamp(local.x / size, -0.5F, 0.5F);
        const float phase = waves * along + math_tau * draw.z;
        const float hook = 1.6F * turn * (2.0F * draw.y - 1.0F);
        const float past = metal::max(along - hooked, 0.0F);
        const float2 bent = unrolled(float2(local.x, local.y - size * (swing * (metal::sin(phase) - metal::sin(math_tau * draw.z)) + hook * past * past)));
        return float3(bent, swing * waves * metal::cos(phase) + 2.0F * hook * past);
    }

    auto fiber(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace;

    // --- [AREAS]

    MEANING("Scale along and across under which a speck or a drop is round") auto stretched() const -> float2 {
        const float longer = kind->shape == imaging_film_mark_water ? 1.25F : metal::mix(1.0F, 1.7F, draw.z * draw.z);
        return float2(1.0F / longer, longer);
    }

    auto outline(const float2 at) const -> float {
        const float radius = metal::length(at);
        const float2 heading = safe_div(at, float2(radius), float2(1.0F, 0.0F)) + 31.0F * draw.xy;
        return radius - 0.5F * size * metal::max(1.0F + kind->roughness * waver(heading / 1.1F, 4U), 0.1F);
    }

    auto particle(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float blur = sight.blur(kind->height);
        const float edge = outline(local * stretched());
        const float pressure = pressed(sight.turns);
        const float thickness = metal::powr(median / size, kind->thinning) * metal::max(1.0F + 0.2F * waver(local / (0.3F * size), 5U), 0.2F);
        return {shape_coverage(edge, blur) * metal::saturate(size * size / (blur * blur)), passed(sight, layers, kind->depth * pressure, kind->opacity * thickness * pressure), 0.0F};
    }

    auto mold(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace;

    auto water(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float edge = outline(local * stretched()) + 0.0055F * size * waver(local / (0.09F * size), 10U);
        const auto ring = [&](const float inside, const float strength, const uint stream) __attribute__((always_inline)) {
            const float from = edge + inside * size * (1.0F + 0.22F * waver(local / (0.25F * size), stream));
            const float kept = metal::smoothstep(-0.8F, 1.5F, waver(local / (0.18F * size), stream + 1U));
            return strength * kept * rim_band(from, kind->width * (from > 0.0F ? 0.2F : 0.6F + 2.0F * draw.w), sight.pixel);
        };
        const float silt = metal::saturate(-edge / (0.35F * size)) * metal::max(0.31F * waver(local / (0.06F * size), 17U), 0.0F);
        const float left = ring(0.0F, 1.0F, 11U) + ring(0.06F * (1.0F + draw.y), 0.35F, 13U) + ring(0.17F * (1.0F + draw.z), 0.2F, 15U) + 0.35F * silt;
        return {1.0F, passed(sight, layers, 0.0F, kind->opacity * pressed(sight.turns) * left), 0.0F};
    }

    auto picture(const float2 local, const Film_drawings drawings, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float2 grid = float2(metal::max(uint2(kind->columns, kind->rows), 1U));
        const float blur = sight.blur(kind->height);
        const float2 extent = size * float2(1.0F, tall);
        const float2 place = local / extent + 0.5F;
        const uint specimen = uint(draw.z * grid.x * grid.y);
        const float2 cell(float(specimen % uint(grid.x)), float(specimen / uint(grid.x)));
        const float4 drawn = drawings.seen(kind->drawing, (cell + metal::saturate(place)) / grid, blur / (size * grid.x));
        const float pressure = pressed(sight.turns);
        const float3 light = metal::clamp(drawn.rgb, 1.0e-6F, 1.0F);
        const float3 covered = metal::powr(light, kind->opacity * pressure * sight.matter);
        const float3 cut = layers.opened(sight.cut * kind->depth * pressure * (1.0F - luminance(light)));
        const float inside = shape_coverage(box_distance(0.5F * extent, local), blur);
        return {inside * drawn.a, float4(kind->depth > 0.0F ? cut : covered, 1.0F), 0.0F};
    }

    // --- [SURROUNDINGS]

    MEANING("Um from the outline of the mark, below 0 on it") auto beside(const float2 local, const Film_rows rows, const Film_sight sight) const -> float {
        const float2 strip_half = 0.5F * float2(size, kind->width);
        const auto blotted = [&] {
            const float2 even = local * stretched();
            return outline(even) * safe_div(metal::length(local), metal::length(even), 1.0F);
        };
        const auto drawn = [&] { return metal::abs(strayed(path_along(nearest(local, rows)), sight)) - 0.5F * kind->width; };
        switch (kind->shape) {
        case imaging_film_mark_stroke: {
            const float2 along = unrolled(local);
            return box_distance(strip_half, float2(along.x, strayed(along, sight)));
        }
        case imaging_film_mark_fiber:
            return box_distance(strip_half, strung(local).xy);
        case imaging_film_mark_particle:
        case imaging_film_mark_water:
            return blotted();
        case imaging_film_mark_mold:
            return metal::length(local) - 0.5F * size;
        case imaging_film_mark_picture:
            return box_distance(0.5F * size * float2(1.0F, tall), local);
        case imaging_film_mark_path:
            return kind->points > 1U ? drawn() : INFINITY;
        }
    }

    MEANING("Share of the pull of a roll the mark takes off the film there") auto sheltered(const float2 local, const Film_rows rows, const imaging_film_contact contact, const Film_sight sight) const
        -> float {
        const float ridge = bridged(kind->height, contact.roll);
        const float rounding = 2.0F * metal::log(metal::max(2.0F * ridge / size, 1.0F)) - 1.0F;
        const float far = kind->shape == imaging_film_mark_particle ? ridge * metal::rsqrt(metal::max(0.5F * rounding, 1.0F)) : ridge;
        const float band = metal::max(contact.softness * far, sight.pixel);
        return 1.0F - metal::smoothstep(far - 0.5F * band, far + 0.5F * band, beside(local, rows, sight));
    }

    MEANING("What a liquid left that ran out from the mark: islands beside it, then cracks, then the line where it dried") auto seeped(
        const float2 local, const Film_rows rows, const Film_sight sight, const Film_layers layers) const -> float4 {
        constexpr float widest = 1.5F;
        const imaging_film_seepage wet = kind->seepage;
        const float away = beside(local, rows, sight);
        const float reach = wet.reach * metal::max(1.0F + wet.lobes * waver(local / (widest * wet.reach), 18U), 0.1F);
        const float inside = away - reach;
        const float wetted = shape_coverage(inside, sight.pixel) * metal::saturate(0.5F + away / sight.pixel);
        const float share = metal::saturate(away / reach);
        const float pulled = metal::saturate(1.0F - safe_div(share, wet.loosened, INFINITY));
        const auto opened = [&] {
            const float across = metal::max(wet.cell, sight.pixel);
            const auto cells = Cells<Euclidean_norm, 1U>{{}, 1.0F, 0.0F}(placed(local / across, sight.pixel / across).branched(branch(key, 40U)));
            const float gap = metal::max(share < wet.cracked ? wet.crack : 0.0F, 0.6F * across * pulled);
            return shape_coverage(cells.border().value * across - 0.5F * metal::max(gap, sight.pixel), sight.pixel) * metal::saturate(gap / sight.pixel);
        };
        const float between = wetted > 0.0F && (pulled > 0.0F || share < wet.cracked) ? opened() : 0.0F;
        const float line = wet.rim > 0.0F && away > 0.0F ? rim_band(inside, inside > 0.0F ? 0.2F * wet.rim : wet.rim, sight.pixel) : 0.0F;
        const float3 kept = 1.0F - wetted * float3(wet.bleaching);
        const float3 bared = metal::mix(float3(1.0F), layers.opened(wet.depth * metal::saturate(2.0F * pulled)), wetted * between);
        const float dried = metal::max(line, wetted * between * (1.0F - pulled));
        return float4(layers.dyes * (kept - 1.0F) - metal::log10(bared) * kept + dried * float3(wet.deposit), 0.0F);
    }

    // --- [CHOICE]

    auto traced(const float2 local, const Film_rows rows, const Film_drawings drawings, const Film_sight sight, const Film_layers& layers) const -> Film_trace {
        switch (kind->shape) {
        case imaging_film_mark_stroke:
            return stroke(local, sight, layers);
        case imaging_film_mark_particle:
            return particle(local, sight, layers);
        case imaging_film_mark_fiber:
            return fiber(local, sight, layers);
        case imaging_film_mark_mold:
            return mold(local, sight, layers);
        case imaging_film_mark_water:
            return water(local, sight, layers);
        case imaging_film_mark_picture:
            return picture(local, drawings, sight, layers);
        case imaging_film_mark_path:
            return path(local, rows, sight, layers);
        }
    }
};

struct Nearby_marks {
    Poisson_points<2> points;
    float2 place;
    uint order;
    bool scattered;
    float2 center;
    float step;
    float first_copy;
    uint count;
};

struct Film_marked {
    imaging_film_marking marking;
    imaging_film_place place;
    Film_rows rows;
    Film_drawings drawings;
    float roll MEANING("Radius of the roll whose layers touched, 0 where nothing asks for it") = 0.0F;

    auto running(const device imaging_film_marks& kind) const -> float2 {
        constexpr float endless = 0x1p18F;
        const float frames = place == imaging_film_place_gate ? 0.0F : kind.interval > 0.0F ? kind.interval : float(kind.span.count);
        return kind.size > 0.0F ? float2(0.0F) : frames > 0.0F ? float2(frames, 0.5F * (frames - 1.0F)) : float2(endless, 0.0F);
    }

    auto law(const device imaging_film_marks& kind) const -> Mark_law {
        const float median = kind.size > 0.0F ? kind.size : running(kind).x * marking.frame.gauge.pitch;
        return {median, kind.size_spread, kind.angle, kind.angle_spread};
    }

    auto density(const device imaging_film_marks& kind) const -> float {
        constexpr float square_centimeter = 1.0e+8F;
        return marking.amount * (kind.density + float(marking.runs) * kind.gained) / square_centimeter;
    }

    [[gnu::always_inline]] auto dealt(const device imaging_film_marks& kind, const uint key) const -> Film_mark {
        const uint4 words = pcg(uint4(key, uint(kind.shape), 0U, 1U));
        const float4 shape = unit_draws(words);
        const float upright = kind.shape == imaging_film_mark_picture || kind.shape == imaging_film_mark_path ? 0.0F : M_PI_2_F;
        const Mark_law mark_law = law(kind);
        return {
            &kind,
            mark_law.size,
            mark_law.sized(shape.x),
            drawings.tall(kind),
            kind.curl * (2.0F * shape.z - 1.0F),
            words.w,
            unit_draws(pcg(words)),
            metal::transpose(rotation(upright + mark_law.turned(shape.y)))
        };
    }

    [[gnu::always_inline]] auto nearby(const uint order, const float2 point, const float2 half_box) const -> Nearby_marks {
        const device imaging_film_marks& kind = rows.marks[order];
        const imaging_film_frame frame = marking.frame;
        const bool strip = place == imaging_film_place_strip;
        const auto population = [&]() __attribute__((always_inline)) {
            const metal::float2x2 turned = frame.axes();
            const float2 center = turned * point;
            const float2 reach = Film_mark::reach(kind, law(kind), drawings.tall(kind));
            const float2 margin = reach + imaging_film_frame::rotated_extent(turned, half_box) + Film_mark::softness(kind, marking) + 1.5F * Film_mark::bridged(kind.height, roll);
            const uint field = pcg(uint4(frame.draws(kind.seed), uint(kind.shape), uint(place), 0U)).x;
            const auto dispersed = [&]() __attribute__((always_inline)) {
                constexpr float narrowest = 16.0F;
                const float2 cell = Poisson_points<2>::cell_of(reach, narrowest);
                const Film_place at = strip ? frame.strip(point, cell.y) : Film_place{center, 0};
                const Lattice<2> lattice = lattice_at(at.at / cell);
                const float lifted =
                    fold(Steps<imaging_film_damage_limit_events>(marking.events), 1.0F, [&](const uint event, const float held) { return held + metal::max(rows.events[event].lift, 0.0F); });
                const auto points = Poisson_points<2>::around(with<&Lattice<2>::cell>(lattice, lattice.neighbor(int2(0, at.turn))),
                    cell,
                    margin,
                    lifted * density(kind) * bursts(kind).strongest() * cell.x * cell.y,
                    imaging_film_damage_limit_crowd,
                    field);
                return Nearby_marks{points, at.at, order, true, center, 0.0F, 0.0F, points.count()};
            };
            const auto placed = [&]() __attribute__((always_inline)) {
                const float2 at = (strip ? frame.after(kind.span.first, point) : center) - float2(kind.across, frame.gauge.pitch * (kind.along + running(kind).y));
                const float step = strip ? kind.interval * frame.gauge.pitch : 0.0F;
                const float last = kind.span.count > 0U ? metal::ceil(float(kind.span.count) / metal::max(kind.interval, FLT_MIN)) - 1.0F : INFINITY;
                const float first = step > 0.0F ? metal::max(metal::ceil((at.y - margin.y) / step), 0.0F) : 0.0F;
                const float end = step > 0.0F ? metal::min(metal::floor((at.y + margin.y) / step), last) : 0.0F;
                const uint count = uint(metal::clamp(end - first + 1.0F, 0.0F, float(imaging_film_damage_limit_crowd)));
                return Nearby_marks{Poisson_points<2>{.margin = margin, .field = field}, at, order, false, center, step, first, count};
            };
            return kind.density > 0.0F || kind.gained > 0.0F ? dispersed() : placed();
        };
        return kind.place == place && (strip || kind.span.level(float(frame.index)) > 0.0F) ? population() : Nearby_marks{};
    }

    auto candidate(const thread Nearby_marks& held, const uint step) const -> Film_candidate { return held.scattered ? scattered(held, step) : set(held, step); }

    auto sight_of(const device imaging_film_marks& kind) const -> Film_sight {
        const imaging_film_frame frame = marking.frame;
        const float seconds = kind.pace / metal::max(metal::abs(frame.gauge.rate), 1.0F);
        const float turns = place == imaging_film_place_gate ? float(frame.index) * metal::min(seconds, 1.0F) : 0.0F;
        return {frame.pixel, marking.defocus, 1.0F, 1.0F, frame.axes() * float2(marking.lamp), marking.wetting, turns, seconds / frame.gauge.pitch};
    }

    auto wear(const Film_found found, const float2 point, const Film_layers layers) const -> float4 {
        const device imaging_film_marks& kind = rows.marks[found.kind];
        const imaging_film_frame frame = marking.frame;
        const float2 at = frame.axes() * point;
        const float level = place == imaging_film_place_gate ? kind.span.level(float(frame.index)) : kind.size > 0.0F ? 1.0F : kind.span.level(float(frame.index) + at.y / frame.gauge.pitch);
        const auto applied = [&] {
            const Film_mark mark = dealt(kind, found.key);
            const float2 local = mark.axes * (at - found.at);
            const auto seen = [&] {
                const Film_sight sight = sight_of(kind);
                const bool lifted = kind.height > 0.0F && kind.shadow > 0.0F && kind.shape != imaging_film_mark_stroke && kind.shape != imaging_film_mark_path;
                const auto shaded = [&] {
                    const Film_sight cast = with<&Film_sight::focus, &Film_sight::matter, &Film_sight::cut>(sight, 1.0F, kind.shadow, 0.0F);
                    return mark.traced(mark.axes * (at - found.at - sight.lamp * kind.height), rows, drawings, cast, layers).density(level);
                };
                const float4 wet = kind.seepage.reach > 0.0F ? level * mark.seeped(local, rows, sight, layers) : float4(0.0F);
                return mark.traced(local, rows, drawings, sight, layers).density(level) + (lifted ? shaded() : float4(0.0F)) + wet;
            };
            return mark.reached(local, Film_mark::softness(kind, marking)) ? seen() : float4(0.0F);
        };
        return level > 0.0F ? applied() : float4(0.0F);
    }

    auto wear(const Film_found found, const float2 point, const imaging_film_contact contact) const -> float4 {
        const device imaging_film_marks& kind = rows.marks[found.kind];
        const auto raised = [&] {
            const Film_mark mark = dealt(kind, found.key);
            return mark.sheltered(mark.axes * (marking.frame.axes() * point - found.at), rows, contact, sight_of(kind));
        };
        return float4(kind.height > 0.0F ? raised() : 0.0F);
    }

    MEANING("What all marks near a place do to it, their density for the layers of the film, the share of touching they prevent for a contact") template <typename Asked>
    auto worn(const float2 point, const Asked asked) const -> float4 {
        constexpr uint budget = 0x10000U;
        const auto opened = [&](const uint order) __attribute__((always_inline)) { return nearby(order, point, float2(0.0F)); };
        return fold_groups(
            Steps<budget>(), metal::min(marking.marks, uint(imaging_film_damage_limit_populations)), float4(0.0F), opened, [&](const thread Nearby_marks& held, const uint step, const float4 sum) {
                const Film_candidate near = candidate(held, step);
                return near.kept ? sum + wear(near.found, point, asked) : sum;
            });
    }

private:
    static auto bursts(const device imaging_film_marks& kind) -> Mark_bursts { return {kind.gathering, kind.burst}; }

    auto scattered(const thread Nearby_marks& held, const uint step) const -> Film_candidate {
        const device imaging_film_marks& kind = rows.marks[held.order];
        const imaging_film_frame frame = marking.frame;
        const Poisson_point<2> mark = held.points(step);
        const float2 at = held.center - mark.apart;
        const auto wanted = [&] {
            const float frames = float(frame.index) + (place == imaging_film_place_strip ? at.y / frame.gauge.pitch : 0.0F);
            const float events = fold(Steps<imaging_film_damage_limit_events>(marking.events), 1.0F, [&](const uint event, const float sum) {
                const imaging_film_event risen = rows.events[event];
                return sum + risen.lift * risen.span.level(frames);
            });
            const float2 picture = (metal::transpose(frame.axes()) * at) / float2(frame.gauge.picture) + 0.5F;
            return held.points.wanted(
                density(kind) * kind.span.level(frames) * metal::max(events, 0.0F) * bursts(kind)(held.points.site(mark), branch(held.points.field, 1U)) * drawings.wanted(picture));
        };
        return {{at, mark.words.w, held.order}, held.points.near(mark) && mark.rank() < wanted()};
    }

    auto set(const thread Nearby_marks& held, const uint step) const -> Film_candidate {
        const device imaging_film_marks& kind = rows.marks[held.order];
        const float copy = held.first_copy + float(step);
        const uint key = pcg(uint3(held.points.field, 0U, 1U)).x;
        const auto strayed = [&] { return normal_quantile(unit_draws(key, uint(copy))).xy; };
        const auto trembling = [&] { return float2(marking.frame.drift(key, kind.pace), marking.frame.drift(key + 1U, kind.pace)); };
        const float2 moved = place == imaging_film_place_gate ? trembling() : held.step > 0.0F && kind.size > 0.0F ? strayed() : float2(0.0F);
        const float2 apart = held.place - float2(0.0F, copy * held.step) - kind.wander * moved;
        return {{held.center - apart, key, held.order}, metal::all(metal::abs(apart) < held.points.margin + 3.0F * kind.wander)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto film_section_span(const float side, const float width, const float blur) -> float3 {
    const float2 ends = metal::clamp(2.0F * (side + float2(-0.5F, 0.5F) * blur) / metal::max(width, FLT_MIN), -1.0F, 1.0F);
    return float3(ends, metal::saturate(0.5F * width * (ends.y - ends.x) / blur));
}

template <typename Profile>
[[gnu::always_inline]] static inline auto film_section(const float side, const float width, const float blur, const Profile profile) -> Film_trace {
    constexpr uint taps = 3U;
    const float3 span = film_section_span(side, width, blur);
    const float4 light =
        fold(Steps<taps>(span.z > 0.0F ? taps : 0U), float4(0.0F), [&](const uint tap, const float4 held) { return held + profile(metal::mix(span.x, span.y, (float(tap) + 0.5F) / float(taps))); });
    return {span.z, light / float(taps), 0.0F};
}

MEANING("Radius of a roll whose layers touched, 0 where they did no harm") static inline auto wound(const imaging_film_contact contact) -> float {
    return metal::any(float3(contact.fading) > 0.0F) ? contact.roll : 0.0F;
}

inline auto Film_mark::groove(const float2 along, const float2 drawn, const float2 normal, const Film_sight sight, const Film_layers layers) const -> Film_trace {
    constexpr float bending = 0.5F;
    const float turns = sight.turns + along.x * sight.pace;
    const float side = strayed(along, sight);
    const float ragged = kind->roughness > 0.0F ? metal::max(1.0F + kind->roughness * waver(along.x / (3.0F * kind->width), 2U), 0.0F) : 1.0F;
    const float width = kind->width * drawn.x * ragged;
    const float pressure = pressed(turns) * drawn.y;
    const float acceptance = metal::max(0.5F * sight.focus, 0.05F);
    const float toward = metal::dot(axes * sight.lamp, normal) / acceptance;
    const float steepest = 8.0F * bending * kind->depth * pressure * (1.0F - sight.wetting) / (metal::max(width, FLT_MIN) * acceptance);
    const float blur = sight.blur(kind->height);
    const Film_trace cut = film_section(side, width, blur, [&](const float place) {
        const float risen = place * place * place;
        const float turned = toward + steepest * risen;
        const float lost = kind->depth > 0.0F ? 1.0F - metal::min(metal::exp(0.5F * (toward * toward - turned * turned)), 2.0F) : pressure;
        return passed(sight, layers, kind->depth * pressure * (1.0F - risen * place), kind->opacity * lost);
    });
    return {cut.share, cut.light, width > 0.0F ? kind->shadow * rim_band(metal::abs(side) - 0.5F * width, 0.05F * width, blur) : 0.0F};
}

inline auto Film_mark::fiber(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
    const float3 bent = strung(local);
    const float raised = longest_rise * kind->height * metal::saturate(0.57F + 0.35F * waver(2.5F * metal::clamp(local.x / size, -0.5F, 0.5F), 2U));
    const float blur = sight.blur(raised);
    const float width = kind->width * (0.8F + 0.1F * waver(bent.x / (8.0F * kind->width), 3U));
    const float pressure = pressed(sight.turns);
    const Film_trace body = film_section(bent.y * metal::rsqrt(1.0F + bent.z * bent.z), width, blur, [&](const float place) {
        return passed(sight, layers, kind->depth * pressure, kind->opacity * pressure * (1.0F - kind->clearness * (1.0F - place * place)));
    });
    return {body.share * shape_coverage(metal::abs(bent.x) - 0.5F * size, blur), body.light, 0.0F};
}

inline auto Film_mark::mold(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
    constexpr float spacing = 14.0F;
    constexpr float turning = 1.7F;

    const float radius = metal::length(local);
    const float bend = 0.015F * size * metal::saturate(6.0F * radius / size);
    const float2 warped = local / (0.22F * size);
    const float2 grew = local + bend * float2(waver(warped, 6U), waver(warped, 7U));
    const float reach = metal::max(metal::length(grew), 0.5F * kind->width);
    const float extent = 0.5F * size * metal::clamp(0.8F + 0.17F * waver(local / (0.6F * metal::max(radius, FLT_MIN)), 8U), 0.4F, 1.3F);
    const float turned = metal::precise::atan2(grew.y, grew.x) / math_tau + 0.5F;
    const float trunks = metal::round(metal::mix(3.0F, 9.0F, draw.z));
    const auto walked = [&](const uint level, const float4 parent) {
        const float arms = trunks * metal::exp2(float(level));
        const uint index = uint(metal::min(turned * arms, arms - 1.0F));
        const float born = parent.y;
        const auto drawn = [&](const uint at) {
            const float4 own = unit_draws(at, level, key, 3U);
            const float slot = (float(at) + metal::mix(0.3F, 0.7F, own.x)) / arms;
            const float start = level > 0U ? parent.x : slot;
            const float away = slot - start;
            const float dies = metal::min(parent.z, extent * metal::mix(0.35F, 1.1F, own.y));
            const float forks = 2.0F * arms * spacing * kind->width * metal::mix(0.8F, 1.25F, own.w) / math_tau;
            const auto gone = [&](const float at_radius) { return metal::saturate((at_radius / metal::max(born, FLT_MIN) - 1.0F) / (turning - 1.0F)); };
            const float now = gone(reach);
            const float offset = turned - start - metal::smoothstep(0.0F, 1.0F, now) * away;
            const float lateral = safe_div(math_tau * reach * away * 6.0F * now * (1.0F - now), (turning - 1.0F) * born);
            const float side = math_tau * reach * (offset - metal::rint(offset)) * metal::rsqrt(1.0F + lateral * lateral);
            const float width = kind->width * metal::mix(0.7F, 1.2F, own.z) * metal::mix(1.0F, 0.4F, metal::saturate(reach / extent));
            const float until = metal::min(dies, forks);
            const float alive = metal::saturate((reach - born) / sight.pixel + 1.0F) * metal::saturate((until - reach) / metal::max(2.0F * width, sight.pixel) + 0.5F);
            return float4(start + metal::smoothstep(0.0F, 1.0F, gone(forks)) * away, forks, dies, alive * film_section_span(side, width, sight.pixel).z);
        };
        const float4 mine = drawn(index);
        const float beside = level > 0U ? drawn(index ^ 1U).w : 0.0F;
        return float4(mine.xyz, metal::max3(parent.w, mine.w, beside));
    };
    const float web = fold(Steps<6U>(), float4(0.0F, 0.0F, 1.1F * extent, 0.0F), walked, [](const float4 parent) { return parent.y < parent.z; }).w;
    const float pressure = pressed(sight.turns);
    const float haze = metal::saturate(1.0F - reach / extent) * metal::saturate(0.4F + 0.4F * waver(local / (0.1F * size), 9U));
    const float etched = metal::saturate(web + 0.12F * haze);
    return {etched, passed(sight, layers, kind->depth * pressure, 0.0F), sight.matter * kind->opacity * (web + haze)};
}

// --- [STRIP]

template <typename Marks>
static inline auto damaged(const float4 film, const float2 at, const imaging_film_damage& damage, const thread Marks& marks) -> float4 {
    const imaging_film_frame frame = damage.marking.frame;
    const float2 point = frame.point(at);
    const auto uneven = [&](const float deviation, const float size, const uint stream) {
        constexpr float cells = 4096.0F;
        const auto drawn = [&] { return metal::max(1.0F + deviation * gradient_noise(frame.strip(point, cells * size).at / size, frame.draws(stream)), 0.0F); };
        return deviation > 0.0F ? drawn() : 1.0F;
    };
    const imaging_film_contact contact = damage.contact;
    const auto touched = [&] {
        const metal::float2x2 axes = frame.axes();
        const float half_wide = 0.5F * imaging_film_frame::rotated_extent(axes, float2(frame.gauge.picture)).x;
        const float curled = contact.edge > 0.0F ? metal::smoothstep(0.0F, contact.edge, half_wide - metal::abs((axes * point).x)) : 1.0F;
        return curled * uneven(contact.unevenness, contact.unevenness_size, 0x746F7563U) * metal::saturate(1.0F - marks(point, contact).x);
    };
    const float3 left = metal::any(float3(contact.fading) > 0.0F) ? metal::saturate(1.0F - float3(contact.fading) * touched()) : float3(1.0F);
    const float developed = uneven(damage.unevenness, damage.unevenness_size, 0x756E6576U);
    const float3 aged = film.rgb * (1.0F - float3(damage.fading)) * left * developed + float3(0.0F, 0.0F, damage.stain);
    const float4 change = marks(point, Film_layers::of(aged, float3(damage.depths)));
    return float4(metal::max(aged + change.rgb, 0.0F), film.a + change.a);
}

template <typename Marks>
static inline auto damaged_picture(const float4 color, const float2 at, const imaging_film_damage& damage, const thread Marks& marks) -> float4 {
    const imaging_film_frame frame = damage.marking.frame;
    const float3 held = frame.density(unpremultiply(color).rgb);
    const float4 left = damaged(float4(held, 0.0F), at, damage, marks);
    return frame.shown(color, held, left.rgb + left.a);
}

// --- [GATE]

struct Film_aperture {
    Film_picture under;
    float2 place;
    float blur;
    float opened;
    float reflected;
    float flicker;
    float3 transmission;

    template <typename Picture>
    auto sampled(const Picture picture, const float2 source, const float2 at, const imaging_film_frame frame) const -> float4 {
        constexpr uint most = 64U;
        constexpr uint least = 8U;
        const float radius = blur / frame.pixel;
        const uint taps = radius > 0.5F ? metal::clamp(uint(metal::ceil(M_PI_F * radius * radius)), least, most) : 1U;
        const float turn = golden_sequence(uint(frame.index), metal::fract(52.9829189F * metal::fract(metal::dot(metal::floor(at), float2(0.06711056F, 0.00583715F)))));
        return fold(Steps<most>(taps), float4(0.0F), [&](const uint tap, const float4 sum) {
            const float2 shift = taps > 1U ? radius * fibonacci_point(tap, taps, float2(turn, 0.5F)).disc() : float2(0.0F);
            return sum + picture(source + shift, taps > 1U);
        }) / float(taps);
    }
};

template <typename Marks>
static inline auto aperture_at(const float2 at, const thread imaging_film_gate& gate, const thread Marks& marks, const float share) -> Film_aperture {
    const imaging_film_frame frame = gate.marking.frame;
    const imaging_film_frame straight = frame.straight();
    const imaging_film_motion motion = imaging_film_gate_moved(gate);
    const float2 point = frame.passing(at);
    const float2 film = point * (1.0F + share * motion.reduction) - share * float2(motion.shift);
    const Film_picture under = straight.picture(frame.axes() * film);
    const float blur = share * imaging_film_gate_blur(gate);
    const float4 change = share * marks(point, Film_layers::of(float3(0.0F), float3(1.0F)));
    const float2 half_opening = 0.5F * float2(gate.opening) * float2(frame.gauge.picture);
    const float2 local = point - float2(gate.center);
    const float corner = metal::min(gate.corner, metal::min(half_opening.x, half_opening.y));
    const auto burr = [&] { return gate.burrs.x * gradient_noise(frame.draws(imaging_film_gate_stream))(local / gate.burrs.y, frame.pixel / gate.burrs.y).value; };
    const float cut = metal::all(float2(gate.burrs) > 0.0F) ? burr() : 0.0F;
    const auto edge = Shape_contour::of(rounded_box(half_opening, corner), local).grown(-cut);
    const float2 pixel(metal::length(float2(gate.clearance * gate.marking.defocus, frame.pixel)));
    const float opened = edge.area(pixel);
    const float polished = gate.bevel > 0.0F && gate.reflection > 0.0F ? edge.grown(gate.bevel).area(pixel) - opened : 0.0F;
    const float flicker = gate.flicker != 0.0F ? metal::exp2(gate.flicker * with<&imaging_film_frame::index>(frame, metal::addsat(frame.index, gate.stood)).drift(0U, gate.flutter)) : 1.0F;
    return {under, straight.texel(film), blur, opened, polished * gate.reflection, flicker, metal::exp10(-change.rgb - change.a)};
}

template <typename Picture, typename Marks, typename Strip>
[[gnu::always_inline]] static inline auto projected(const Picture picture, const float2 at, const thread imaging_film_gate& gate, const thread Marks& marks, const float share, const Strip strip)
    -> float4 {
    const Film_aperture aperture = aperture_at(at, gate, marks, share);
    const auto light = [&](const float2 shift) {
        const float4 seen = aperture.sampled(picture, aperture.under.texel - shift, at, gate.marking.frame);
        return float4(seen.rgb * metal::mix(1.0F, aperture.under.share, share), seen.a);
    };
    const float4 passed = strip(light, aperture.place, aperture.blur);
    const float3 lighted = passed.rgb * aperture.opened + passed.a * aperture.reflected;
    return float4(metal::mix(passed.rgb, lighted * aperture.flicker, share) * aperture.transmission, passed.a);
}

#endif
