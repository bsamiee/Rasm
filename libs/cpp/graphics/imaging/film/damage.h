#pragma once

#include "emulsions.h"
#include "frame.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum film_mark_code : uint32_t {
    film_mark_code_stroke MEANING("Scratch, tear, splice or tape"),
    film_mark_code_particle MEANING("Dust, or a chip of the emulsion"),
    film_mark_code_fiber MEANING("Hair or lint"),
    film_mark_code_mold,
    film_mark_code_water MEANING("Rings a drop leaves as it dries"),
    film_mark_code_picture MEANING("Marks a maker photographed or painted"),
    film_mark_code_path MEANING("Scratch a maker drew, as points")
} film_mark_code;

typedef enum film_place_code : uint32_t { film_place_code_strip MEANING("Travels with the film"), film_place_code_gate MEANING("Stays in place as the film passes") } film_place_code;

typedef enum Film_damage_limit : uint32_t {
    film_damage_limit_populations = 64U,
    film_damage_limit_events = 16U,
    film_damage_limit_points MEANING("Points of one path") = 256U,
    film_damage_limit_crowd MEANING("Marks in one cell, whose sides are the least powers of two that hold the longest mark") = 1024U,
    film_damage_limit_listed MEANING("Marks a thread group lists before each pixel searches for itself") = 768U
} Film_damage_limit;

typedef struct Film_marks {
    film_mark_code shape;
    film_place_code place MEANING("Whether the marks travel with the strip or sit in the gate");
    Film_span span MEANING("Frames the marks are there. One set by hand on the strip lies on the first of them");
    float density PARAMETER(parameter_unit_one, 0.0F, 1.0e+4F, "Marks on a square centimeter of film, on average. 0 sets one mark by hand") USUAL(0.0F, 100.0F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the film left clear between bursts of marks, 0 spreads them evenly");
    float burst PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+7F, "Size of a burst");
    float size PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+7F, "Median length or diameter, or the width of a picture. 0 for a stroke that runs through every frame of its span");
    float size_spread PARAMETER(parameter_unit_one, 0.0F, 1.5F, "Deviation of the logarithm of size");
    float width PARAMETER(parameter_unit_micrometer, 0.5F, 5.0e+4F, "Width of a stroke, a fiber, a hypha or the rim of a stain");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a stroke's length over which its ends narrow");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of an outline as a share of its size");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction against the travel of the film");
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
    float interval PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames from one copy of it to the next, 0.25 for one at each of four perforations, 0 for a single mark") USUAL(0.0F, 24.0F);
    uint32_t drawing MEANING("Slice of the drawings that a picture takes, counted from 1");
    uint32_t columns PARAMETER(parameter_unit_one, 0, 64, "Marks side by side in the drawing, of which each mark takes one. 0 for one");
    uint32_t rows PARAMETER(parameter_unit_one, 0, 64, "Rows of them");
    uint32_t first_point MEANING("First of its points among those that follow the marks");
    uint32_t points MEANING("Points of a path");
    uint32_t seed MEANING("Draw of these marks alone, so they can be dealt again while the others stay");
} Film_marks;

typedef struct Film_event {
    Film_span span;
    float lift PARAMETER(parameter_unit_one, -1.0F, 100.0F, "Marks of every population gained over these frames, as a share of the usual number. -1 leaves none") USUAL(0.0F, 10.0F);
} Film_event;

typedef struct Film_point {
    float across MEANING("Place across the film in shares of the size of the path");
    float along MEANING("Place along the film in the same shares");
    float width MEANING("Width against the one the marks state");
    float pressure MEANING("Depth and density against theirs");
} Film_point;

typedef struct Film_marking {
    Film_frame frame;
    float amount PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Scattered marks against the number each population states") USUAL(0.0F, 2.0F);
    packed_float2 lamp MEANING("Travel of a shadow across the picture for each um of height, the slant of the lamp");
    float defocus PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Blur for each um of height, the reciprocal of the f-number of the lens that looks at the film") USUAL(0.1F, 0.5F);
    float wetting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a scratch the liquid of a wet gate fills, which keeps its walls from turning light away");
    uint32_t marks PARAMETER(parameter_unit_one, 0, film_damage_limit_populations, "Records of marks that follow");
    uint32_t events PARAMETER(parameter_unit_one, 0, film_damage_limit_events, "Events that follow the marks. The points of every path follow the events");
} Film_marking;

typedef struct Film_damage {
    Film_marking marking;
    packed_float3 fading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the cyan, magenta and yellow dye lost with age");
    float stain PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Yellow density that age leaves in the gelatin") USUAL(0.0F, 0.3F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Deviation of density over the film from uneven development") USUAL(0.0F, 0.1F);
    float unevenness_size PARAMETER(parameter_unit_micrometer, 100.0F, 1.0e+6F, "Size of the uneven areas");
    film_stock_code stock MEANING("Stock whose layers the marks cut in a finished picture. None for the dyes of a film, whose table is then read");
    uint32_t reserved[3];
} Film_damage;

typedef struct Film_slip {
    int32_t frame MEANING("Frame at which the film slips");
    float distance PARAMETER(parameter_unit_one, -100.0F, 100.0F, "Frames it slips by, 0 for none") USUAL(-1.0F, 1.0F);
    float settling PARAMETER(parameter_unit_one, 0.0F, 1.0e+5F, "Frames over which the picture comes back, 0 where nobody frames it again") USUAL(0.0F, 48.0F);
} Film_slip;

typedef struct Film_gate {
    Film_marking marking;
    float opening PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Size of the opening against the picture. Past 1 the line between frames shows") USUAL(0.9F, 1.1F);
    float corner PARAMETER(parameter_unit_micrometer, 0.0F, 1.0e+4F, "Radius of the corners of the opening");
    float edge PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Blur of the edge of the opening");
    packed_float2 shift PARAMETER(parameter_unit_micrometer, -1.0e+5F, 1.0e+5F, "Place of the picture across and along the film, as it is framed. Film that crept on lies below 0 along it");
    packed_float2 weave PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of that place across and along the film") USUAL(0.0F, 30.0F);
    float pace PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of weave and focus each second") USUAL(0.0F, 24.0F);
    float jump PARAMETER(parameter_unit_micrometer, 0.0F, 5000.0F, "Deviation of the step from frame to frame along the film") USUAL(0.0F, 30.0F);
    Film_slip slip;
    float breathing PARAMETER(parameter_unit_micrometer, 0.0F, 1000.0F, "Deviation of the film out of the plane in focus") USUAL(0.0F, 60.0F);
    float focal_length PARAMETER(parameter_unit_micrometer, 1.0e+3F, 1.0e+6F, "Focal length of the projector or scanner lens");
    float flicker PARAMETER(parameter_unit_stop, 0.0F, 8.0F, "Deviation of the lamp's light from frame to frame") USUAL(0.0F, 0.3F);
    float flutter PARAMETER(parameter_unit_hertz, 0.0F, 1000.0F, "Changes of that light each second") USUAL(0.0F, 24.0F);
    int32_t stood MEANING("Frames the shutter showed while the film stood still, through which the lamp flickers on");
} Film_gate;

typedef struct imaging_film_gate_motion {
    float across MEANING("Um the picture lies across the film from its place");
    float along MEANING("Um it lies along the film");
    float lifted MEANING("Um the film stands off the plane in focus");
} imaging_film_gate_motion;

static_assert(sizeof(imaging_film_gate_motion) == 12U && alignof(imaging_film_gate_motion) == 4U);
static_assert(sizeof(Film_marks) == 136U && alignof(Film_marks) == 4U);
static_assert(sizeof(Film_event) == 16U && sizeof(Film_point) == 16U && sizeof(Film_marking) == 72U && sizeof(Film_slip) == 12U);
static_assert(sizeof(Film_damage) == 112U && alignof(Film_damage) == 4U && sizeof(Film_gate) == 140U && alignof(Film_gate) == 4U);

// --- [VALUES] --------------------------------------------------------------------------

// --- [SCATTERED]

PRESET Film_marks film_marks_dust = {
    .shape = film_mark_code_particle,
    .density = 15.0F,
    .gathering = 0.3F,
    .burst = 9.0e+3F,
    .size = 14.0F,
    .size_spread = 0.9F,
    .roughness = 0.23F,
    .angle_spread = 3.1415927F,
    .opacity = 1.6F,
    .thinning = 0.4F,
    .height = 14.0F,
    .shadow = 0.25F
};
PRESET Film_marks film_marks_lint = {
    .shape = film_mark_code_fiber,
    .density = 0.35F,
    .gathering = 0.2F,
    .burst = 9.0e+3F,
    .size = 700.0F,
    .size_spread = 0.6F,
    .width = 9.0F,
    .angle_spread = 3.1415927F,
    .curl = 4.5F,
    .opacity = 1.7F,
    .height = 28.0F,
    .shadow = 0.3F,
    .clearness = 0.5F
};
PRESET Film_marks film_marks_scratches = {
    .shape = film_mark_code_stroke,
    .density = 0.09F,
    .gathering = 0.6F,
    .burst = 6.0e+4F,
    .size = 2.6e+4F,
    .size_spread = 0.9F,
    .width = 11.0F,
    .taper = 0.2F,
    .angle_spread = 0.012F,
    .curl = 0.02F,
    .wander = 4.0F,
    .pace = 40.0F,
    .variation = 0.95F,
    .depth = 6.0F,
    .opacity = 0.9F
};
PRESET Film_marks film_marks_abrasion = {
    .shape = film_mark_code_stroke,
    .density = 3.7F,
    .gathering = 0.7F,
    .burst = 5.0e+3F,
    .size = 1500.0F,
    .size_spread = 0.7F,
    .width = 7.0F,
    .taper = 0.2F,
    .angle = 0.25F,
    .angle_spread = 0.35F,
    .curl = 0.25F,
    .wander = 3.0F,
    .pace = 260.0F,
    .variation = 1.0F,
    .depth = 3.0F,
    .opacity = 0.7F
};
PRESET Film_marks film_marks_cinch = {
    .shape = film_mark_code_stroke,
    .density = 6.3F,
    .gathering = 0.88F,
    .burst = 7.0e+3F,
    .size = 2600.0F,
    .size_spread = 0.45F,
    .width = 9.0F,
    .taper = 0.2F,
    .angle = 0.05F,
    .angle_spread = 0.03F,
    .wander = 3.0F,
    .pace = 200.0F,
    .variation = 0.9F,
    .depth = 4.0F,
    .opacity = 0.7F
};
PRESET Film_marks film_marks_chips = {
    .shape = film_mark_code_particle,
    .density = 0.5F,
    .gathering = 0.5F,
    .burst = 1.5e+4F,
    .size = 60.0F,
    .size_spread = 0.8F,
    .roughness = 0.23F,
    .angle_spread = 3.1415927F,
    .variation = 0.6F,
    .depth = 24.0F
};
PRESET Film_marks film_marks_mold = {
    .shape = film_mark_code_mold,
    .density = 0.15F,
    .gathering = 0.5F,
    .burst = 1.2e+4F,
    .size = 4200.0F,
    .size_spread = 0.5F,
    .width = 13.0F,
    .angle_spread = 3.1415927F,
    .variation = 0.7F,
    .depth = 9.0F,
    .opacity = 0.18F
};
PRESET Film_marks film_marks_water = {
    .shape = film_mark_code_water,
    .density = 0.14F,
    .gathering = 0.2F,
    .burst = 2.0e+4F,
    .size = 4200.0F,
    .size_spread = 0.6F,
    .width = 26.0F,
    .roughness = 0.14F,
    .angle_spread = 0.6F,
    .opacity = 0.3F
};

// --- [SET_BY_HAND]

PRESET Film_marks film_marks_gate_hair = {
    .shape = film_mark_code_fiber,
    .place = film_place_code_gate,
    .size = 3200.0F,
    .width = 34.0F,
    .angle = 0.5F,
    .curl = 2.4F,
    .wander = 6.0F,
    .pace = 5.0F,
    .variation = 0.1F,
    .opacity = 2.2F,
    .height = 90.0F,
    .shadow = 0.1F,
    .across = 7600.0F,
    .along = 0.44F
};
PRESET Film_marks film_marks_gate_dust = {
    .shape = film_mark_code_particle,
    .place = film_place_code_gate,
    .density = 3.0F,
    .size = 40.0F,
    .size_spread = 0.8F,
    .roughness = 0.23F,
    .angle_spread = 3.1415927F,
    .opacity = 2.0F,
    .thinning = 0.4F,
    .height = 90.0F
};
PRESET Film_marks film_marks_running_scratch = {
    .shape = film_mark_code_stroke, .span = {.count = 40U}, .width = 14.0F, .taper = 0.05F, .wander = 40.0F, .pace = 3.0F, .variation = 0.5F, .depth = 9.0F, .opacity = 0.9F, .across = 2400.0F
};
PRESET Film_marks film_marks_tear = {
    .shape = film_mark_code_stroke, .size = 1.8e+4F, .width = 420.0F, .taper = 1.0F, .angle = 1.4F, .wander = 600.0F, .pace = 90.0F, .depth = 1.0e+4F, .shadow = 0.5F, .across = 9000.0F
};
PRESET Film_marks film_marks_splice = {.shape = film_mark_code_stroke, .size = 2.0e+5F, .width = 1800.0F, .angle = 1.5707964F, .opacity = 0.25F, .shadow = 0.6F, .along = -0.5F};
PRESET Film_marks film_marks_tape = {.shape = film_mark_code_stroke, .size = 2.0e+5F, .width = 1.9e+4F, .angle = 1.5707964F, .opacity = 0.05F, .shadow = 0.35F, .along = -0.5F};

// --- [STRIPS]

PRESET Film_damage film_damage_print = {.marking = {.amount = 1.0F, .lamp = {0.6F, 0.4F}, .defocus = 0.3F}, .unevenness_size = 5000.0F, .stock = film_stock_code_vision_2383};
PRESET Film_damage film_damage_aged = {
    .marking = {.amount = 1.0F, .lamp = {0.6F, 0.4F}, .defocus = 0.3F},
    .fading = {0.28F, 0.06F, 0.14F},
    .stain = 0.06F,
    .unevenness = 0.02F,
    .unevenness_size = 9000.0F,
    .stock = film_stock_code_vision_2383
};

// --- [GATES]

PRESET Film_gate film_gate_camera = {.marking = {.amount = 1.0F, .defocus = 0.25F}, .opening = 1.0F, .weave = {2.0F, 2.0F}, .pace = 3.0F, .jump = 1.5F, .focal_length = 3.5e+4F};
PRESET Film_gate film_gate_projector = {
    .marking = {.amount = 1.0F, .lamp = {0.6F, 0.4F}, .defocus = 0.3F},
    .opening = 0.97F,
    .corner = 400.0F,
    .edge = 120.0F,
    .weave = {6.0F, 6.0F},
    .pace = 3.0F,
    .jump = 4.0F,
    .breathing = 20.0F,
    .focal_length = 5.0e+4F
};
PRESET Film_gate film_gate_scanner = {.marking = {.amount = 1.0F, .defocus = 0.12F}, .opening = 1.0F, .weave = {1.5F, 1.5F}, .pace = 3.0F, .jump = 1.0F, .focal_length = 1.0e+5F};

// --- [OPERATIONS] ----------------------------------------------------------------------

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wold-style-cast"

MEANING("Where the gate holds this frame, and how far off the plane in focus") static inline imaging_film_gate_motion imaging_film_gate_moved(const Film_gate gate) {
    const uint32_t stream = 0x67617465U;
    const Film_frame frame = gate.marking.frame;
    const float every_frame = frame.gauge.rate < 0.0F ? -frame.gauge.rate : frame.gauge.rate;
    const float since = (float)(frame.index - gate.slip.frame);
    const float settled = gate.slip.settling > 0.0F ? since < gate.slip.settling ? since / gate.slip.settling : 1.0F : 0.0F;
    const float slipped = since < 0.0F ? 0.0F : 1.0F - settled * settled * (3.0F - 2.0F * settled);
    const imaging_film_gate_motion motion = {
        .across = gate.shift.x + gate.weave.x * imaging_film_drift(frame, stream, gate.pace),
        .along = gate.shift.y + gate.weave.y * imaging_film_drift(frame, stream + 1U, gate.pace) + gate.jump * imaging_film_drift(frame, stream + 3U, every_frame)
                 + gate.slip.distance * slipped * frame.gauge.pitch,
        .lifted = gate.breathing * imaging_film_drift(frame, stream + 2U, gate.pace)
    };
    return motion;
}

MEANING("Radius in um of the blur of film that stands off the plane in focus") static inline float imaging_film_gate_blur(const Film_gate gate, const float lifted) {
    return 0.5F * (lifted < 0.0F ? -lifted : lifted) * gate.marking.defocus;
}

#ifndef __METAL_VERSION__

MEANING("Gate while film stands in it. The film creeps on and the lamp flickers through the frames it would have shown")

static inline Film_gate imaging_film_gate_stopped(const Film_gate gate, const imaging_film_stop stop, const float rate, const double seconds) {
    Film_gate stopped = gate;
    stopped.shift.y -= imaging_film_crawled(stop, seconds);
    stopped.stood += (int32_t)__builtin_lround(imaging_film_stood(stop, seconds) * (double)rate);
    return stopped;
}

MEANING("Um across and down the picture from a place on the screen to the farthest film that lights it, infinite once the frame leaves for the next")

static inline packed_float2 imaging_film_gate_reach(const Film_gate gate) {
    const Film_gauge gauge = gate.marking.frame.gauge;
    const imaging_film_gate_motion motion = imaging_film_gate_moved(gate);
    const float lifted = __builtin_fabsf(motion.lifted);
    const float cosine = __builtin_cosf(gauge.travel);
    const float sine = __builtin_sinf(gauge.travel);
    const float wider = 0.5F * lifted / gate.focal_length;
    const float blur = imaging_film_gate_blur(gate, lifted);
    const float along = __builtin_fabsf(cosine) * gauge.picture.y + __builtin_fabsf(sine) * gauge.picture.x;
    const packed_float2 moved = {
        __builtin_fabsf(cosine * motion.across + sine * motion.along) + wider * gauge.picture.x + blur, __builtin_fabsf(cosine * motion.along - sine * motion.across) + wider * gauge.picture.y + blur
    };
    const packed_float2 whole = {__builtin_inff(), __builtin_inff()};
    return along * (1.0F + 2.0F * wider) + 2.0F * __builtin_fabsf(motion.along) > gauge.pitch ? whole : moved;
}

#endif

#pragma clang diagnostic pop

#ifdef __METAL_VERSION__

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/random/sequences.h"
#include "stocks.h"

// --- [RECORDS]

struct Film_rows {
    const device Film_marks* marks;
    const device Film_event* events;
    const device Film_point* points;

    static auto after(const device void* const first, const Film_marking marking) -> Film_rows {
        const device Film_marks* const marks = static_cast<const device Film_marks*>(first);
        const device Film_event* const events = reinterpret_cast<const device Film_event*>(marks + marking.marks);
        return {marks, events, reinterpret_cast<const device Film_point*>(events + marking.events)};
    }
};

struct Film_drawings {
    metal::texture2d_array<float, metal::access::sample> pictures;
    metal::texture2d<float, metal::access::sample> guide;

    auto tall(const thread Film_marks& kind) const -> float {
        const bool drawn = kind.shape == film_mark_code_picture && !metal::is_null_texture(pictures);
        return drawn ? float(pictures.get_height()) * float(metal::max(kind.columns, 1U)) / (float(pictures.get_width()) * float(metal::max(kind.rows, 1U))) : 1.0F;
    }

    auto seen(const uint slice, const float2 place, const float span) const -> float4 {
        constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::mip_filter::linear, metal::address::clamp_to_edge);
        const bool drawn = !metal::is_null_texture(pictures) && slice - 1U < pictures.get_array_size();
        return drawn ? pictures.sample(smooth, place, slice - 1U, metal::level(metal::log2(metal::max(span * float(pictures.get_width()), 1.0F)))) : float4(1.0F, 1.0F, 1.0F, 0.0F);
    }

    auto wanted(const float2 place) const -> float {
        constexpr metal::sampler smooth(metal::coord::normalized, metal::filter::linear, metal::address::clamp_to_edge);
        return metal::is_null_texture(guide) ? 1.0F : metal::saturate(guide.sample(smooth, place, metal::level(0.0F)).r);
    }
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

// --- [LIGHT]

struct Film_layers {
    float3 dyes;
    float3 depths;
    float3 tops;

    static auto of(const float3 dyes, const float3 depths) -> Film_layers {
        const auto above = [&](const int layer) {
            const float3 over = metal::select(float3(0.0F), depths, depths < depths[layer]);
            return metal::max3(over.x, over.y, over.z);
        };
        return {dyes, depths, lanes_of<3, float>(above)};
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

template <typename Profile>
[[gnu::always_inline]] static inline auto film_section(const float side, const float width, const float blur, const Profile profile) -> Film_trace {
    constexpr uint taps = 3U;
    const float2 ends = metal::clamp(2.0F * (side + float2(-0.5F, 0.5F) * blur) / metal::max(width, FLT_MIN), -1.0F, 1.0F);
    const float share = metal::saturate(0.5F * width * (ends.y - ends.x) / blur);
    const float4 light =
        fold(Steps<taps>(share > 0.0F ? taps : 0U), float4(0.0F), [&](const uint tap, const float4 held) { return held + profile(metal::mix(ends.x, ends.y, (float(tap) + 0.5F) / float(taps))); });
    return {share, light / float(taps), 0.0F};
}

// --- [MARKS]

struct Film_mark {
    static constexpr constant float widest = 2.5F;
    static constexpr constant float longest_rise = 1.75F;

    Film_marks kind;
    float median;
    float size;
    float tall;
    float turn;
    uint key;
    float4 draw;
    metal::float2x2 axes;

    [[gnu::always_inline]] static auto dealt(const thread Film_marks& kind, const uint key, const float median, const float tall) -> Film_mark {
        const uint4 words = pcg(uint4(key, uint(kind.shape), 0U, 1U));
        const float4 shape = unit_draws(words);
        const float turned = kind.angle_spread > 1.0F ? 2.0F * shape.y - 1.0F : normal_quantile(shape.y);
        const float upright = kind.shape == film_mark_code_picture || kind.shape == film_mark_code_path ? 0.0F : M_PI_2_F;
        return {
            kind,
            median,
            median * metal::exp(kind.size_spread * metal::clamp(normal_quantile(shape.x), -widest, widest)),
            tall,
            kind.curl * (2.0F * shape.z - 1.0F),
            words.w,
            unit_draws(pcg(words)),
            metal::transpose(rotation(upright + kind.angle + kind.angle_spread * turned))
        };
    }

    // --- [REACH]

    static auto body(const thread Film_marks& kind, const float size, const float tall) -> float2 {
        constexpr float frayed = 2.0F;
        switch (kind.shape) {
        case film_mark_code_stroke:
            return float2(0.5F * size, 0.125F * size * kind.curl + 3.0F * (kind.wander + kind.width));
        case film_mark_code_particle:
            return float2(0.85F * size * (1.0F + frayed * kind.roughness));
        case film_mark_code_fiber:
            return float2(size + 2.0F * kind.width);
        case film_mark_code_mold:
            return float2(0.7F * size);
        case film_mark_code_water:
            return float2(0.65F * size * (1.0F + frayed * kind.roughness) + 6.0F * kind.width);
        case film_mark_code_picture:
            return float2(0.5F * size * metal::length(float2(1.0F, tall)));
        case film_mark_code_path:
            return float2(M_SQRT1_2_F * size + 3.0F * (kind.wander + kind.width));
        }
    }

    static auto reach(const thread Film_marks& kind, const float median, const float tall) -> float2 {
        const float2 half_size = body(kind, median * metal::exp(widest * kind.size_spread), tall);
        const float lean = metal::sin(metal::min(metal::abs(kind.angle) + widest * kind.angle_spread + 0.5F * kind.curl, M_PI_2_F));
        return kind.shape == film_mark_code_stroke ? float2(half_size.x * lean + half_size.y, half_size.x + half_size.y) : half_size;
    }

    static auto softness(const thread Film_marks& kind, const Film_marking marking) -> float {
        const float thrown = kind.shadow > 0.0F ? 1.0F + metal::length(float2(marking.lamp)) : marking.defocus;
        return marking.frame.pixel + longest_rise * kind.height * metal::max(thrown, marking.defocus);
    }

    auto reached(const float2 apart, const float beyond) const -> bool { return metal::all(metal::abs(axes * apart) < body(kind, size, tall) + beyond); }

    // --- [VARIATION]

    template <typename Point>
    auto waver(const Point at, const uint stream) const -> float {
        constexpr float finer = 5.5F;
        constexpr float weaker = 0.45F;
        const auto noise = [&](const float rate, const uint octave) { return gradient_noise(at * rate, branch(key, 2U * stream + octave)) / noise_deviation; };
        return (noise(1.0F, 0U) + weaker * noise(finer, 1U)) * metal::rsqrt(1.0F + weaker * weaker);
    }

    auto pressed(const float turns) const -> float { return metal::saturate(1.0F - kind.variation * (1.4F * draw.x - 0.45F * waver(turns, 0U))); }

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

    auto groove(const float side, const float width, const float pressure, const float2 normal, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        constexpr float bending = 0.5F;
        const float acceptance = metal::max(0.5F * sight.focus, 0.05F);
        const float toward = metal::dot(axes * sight.lamp, normal) / acceptance;
        const float steepest = 4.0F * bending * kind.depth * pressure * (1.0F - sight.wetting) / (metal::max(width, FLT_MIN) * acceptance);
        const Film_trace cut = film_section(side, width, sight.pixel, [&](const float place) {
            const float turned = toward + steepest * place;
            const float lost = kind.depth > 0.0F ? 1.0F - metal::min(metal::exp(0.5F * (toward * toward - turned * turned)), 2.0F) : 1.0F;
            return float4(layers.opened(kind.depth * pressure * (1.0F - place * place)), metal::exp10(-kind.opacity * lost));
        });
        const float line = metal::exp(-metal::abs(metal::abs(side) - 0.5F * width) / metal::max(0.05F * width, 0.5F * sight.pixel));
        return {cut.share, cut.light, width > 0.0F ? kind.shadow * line : 0.0F};
    }

    auto stroke(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float2 path = unrolled(local);
        const float tip = metal::saturate(1.0F - 2.0F * metal::abs(path.x) / size);
        const float narrowed = metal::sqrt(metal::saturate(safe_div(tip, kind.taper, float(tip > 0.0F))));
        const float turns = sight.turns + path.x * sight.pace;
        return groove(path.y + kind.wander * waver(turns, 1U), kind.width * narrowed, pressed(turns), float2(0.0F, 1.0F), sight, layers);
    }

    auto path(const float2 local, const Film_rows rows, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        struct Walk {
            float nearest;
            float side;
            float run;
            float travelled;
            float2 drawn;
            float2 normal;
        };

        const auto read = [&](const uint index) {
            const Film_point point = rows.points[kind.first_point + index];
            return float4(size * float2(point.across, point.along), point.width, point.pressure);
        };
        const uint segments = metal::max(metal::min(kind.points, uint(film_damage_limit_points)), 1U) - 1U;
        const Walk found = fold(Steps<uint(film_damage_limit_points) - 1U>(segments), Walk{INFINITY, INFINITY, 0.0F, 0.0F, float2(0.0F), float2(0.0F, 1.0F)}, [&](const uint index, const Walk held) {
            const float4 first = read(index);
            const float4 last = read(index + 1U);
            const float2 edge = last.xy - first.xy;
            const float long_side = metal::length(edge);
            const float2 heading = edge / metal::max(long_side, FLT_MIN);
            const float along = metal::clamp(metal::dot(local - first.xy, heading), 0.0F, long_side);
            const float distance = metal::length(local - first.xy - along * heading);
            const float next = held.travelled + long_side;
            const float side = metal::copysign(distance, wedge(heading, local - first.xy));
            return distance < held.nearest ? Walk{distance, side, held.travelled + along, next, metal::mix(first.zw, last.zw, along / metal::max(long_side, FLT_MIN)), float2(-heading.y, heading.x)}
                                           : Walk{held.nearest, held.side, held.run, next, held.drawn, held.normal};
        });
        const float turns = sight.turns + found.run * sight.pace;
        return segments > 0U ? groove(found.side + kind.wander * waver(turns, 1U), kind.width * found.drawn.x, found.drawn.y * pressed(turns), found.normal, sight, layers)
                             : Film_trace{0.0F, float4(1.0F), 0.0F};
    }

    auto fiber(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        constexpr float waves = 0.7F * math_tau;
        constexpr float hooked = 0.2F;
        const float swing = 0.04F * turn;
        const float along = metal::clamp(local.x / size, -0.5F, 0.5F);
        const float phase = waves * along + math_tau * draw.z;
        const float hook = 1.6F * turn * (2.0F * draw.y - 1.0F);
        const float past = metal::max(along - hooked, 0.0F);
        const float2 bent = unrolled(float2(local.x, local.y - size * (swing * (metal::sin(phase) - metal::sin(math_tau * draw.z)) + hook * past * past)));
        const float slope = swing * waves * metal::cos(phase) + 2.0F * hook * past;
        const float raised = longest_rise * kind.height * metal::saturate(0.57F + 0.35F * waver(2.5F * along, 2U));
        const float blur = sight.blur(raised);
        const float width = kind.width * (0.8F + 0.1F * waver(bent.x / (8.0F * kind.width), 3U));
        const float pressure = pressed(sight.turns);
        const Film_trace body = film_section(bent.y * metal::rsqrt(1.0F + slope * slope), width, blur, [&](const float place) {
            return passed(sight, layers, kind.depth * pressure, kind.opacity * pressure * (1.0F - kind.clearness * (1.0F - place * place)));
        });
        return {body.share * shape_coverage(metal::abs(bent.x) - 0.5F * size, blur), body.light, 0.0F};
    }

    // --- [AREAS]

    auto outline(const float2 at) const -> float {
        const float radius = metal::length(at);
        const float2 heading = safe_div(at, float2(radius), float2(1.0F, 0.0F)) + 31.0F * draw.xy;
        return radius - 0.5F * size * metal::max(1.0F + kind.roughness * waver(heading / 1.1F, 4U), 0.1F);
    }

    auto particle(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float blur = sight.blur(kind.height);
        const float stretch = metal::mix(1.0F, 1.7F, draw.z * draw.z);
        const float edge = outline(local * float2(1.0F / stretch, stretch));
        const float pressure = pressed(sight.turns);
        const float thickness = metal::powr(median / size, kind.thinning) * metal::max(1.0F + 0.2F * waver(local / (0.3F * size), 5U), 0.2F);
        return {shape_coverage(edge, blur) * metal::saturate(size * size / (blur * blur)), passed(sight, layers, kind.depth * pressure, kind.opacity * thickness * pressure), 0.0F};
    }

    auto mold(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        constexpr float spacing = 14.0F;
        constexpr float turning = 1.7F;

        const float radius = metal::length(local);
        const float bend = 0.015F * size * metal::saturate(6.0F * radius / size);
        const float2 grew = local + bend * float2(waver(local / (0.22F * size), 6U), waver(local / (0.22F * size), 7U));
        const float reach = metal::max(metal::length(grew), 0.5F * kind.width);
        const float extent = 0.5F * size * metal::clamp(0.8F + 0.17F * waver(local / (0.6F * metal::max(radius, FLT_MIN)), 8U), 0.4F, 1.3F);
        const float turned = metal::precise::atan2(grew.y, grew.x) / math_tau + 0.5F;
        const float trunks = metal::round(metal::mix(3.0F, 9.0F, draw.z));
        const auto walked = [&](const uint level, const float4 parent) {
            const float arms = trunks * metal::exp2(float(level));
            const uint index = uint(metal::min(turned * arms, arms - 1.0F));
            const float born = parent.y;
            const bool rooted = born < parent.z;
            const auto drawn = [&](const uint at) {
                const float4 own = unit_draws(at, level, key, 3U);
                const float slot = (float(at) + metal::mix(0.3F, 0.7F, own.x)) / arms;
                const float start = level > 0U ? parent.x : slot;
                const float away = slot - start;
                const float dies = rooted ? metal::min(parent.z, extent * metal::mix(0.35F, 1.1F, own.y)) : 0.0F;
                const float forks = 2.0F * arms * spacing * kind.width * metal::mix(0.8F, 1.25F, own.w) / math_tau;
                const auto gone = [&](const float at_radius) { return metal::saturate((at_radius / metal::max(born, FLT_MIN) - 1.0F) / (turning - 1.0F)); };
                const auto eased = [](const float share) { return share * share * (3.0F - 2.0F * share); };
                const float now = gone(reach);
                const float offset = turned - start - eased(now) * away;
                const float lateral = safe_div(math_tau * reach * away * 6.0F * now * (1.0F - now), (turning - 1.0F) * born);
                const float side = math_tau * reach * (offset - metal::rint(offset)) * metal::rsqrt(1.0F + lateral * lateral);
                const float width = kind.width * metal::mix(0.7F, 1.2F, own.z) * metal::mix(1.0F, 0.4F, metal::saturate(reach / extent));
                const float until = metal::min(dies, forks);
                const float alive = metal::saturate((reach - born) / sight.pixel + 1.0F) * metal::saturate((until - reach) / metal::max(2.0F * width, sight.pixel) + 0.5F);
                return float4(start + eased(gone(forks)) * away, forks, dies, rooted ? alive * film_section(side, width, sight.pixel, [](const float) { return float4(1.0F); }).share : 0.0F);
            };
            const float4 mine = drawn(index);
            const float beside = level > 0U ? drawn(index ^ 1U).w : 0.0F;
            return float4(mine.xyz, metal::max3(parent.w, mine.w, beside));
        };
        const float web = fold(Steps<6U>(), float4(0.0F, 0.0F, 1.1F * extent, 0.0F), walked).w;
        const float pressure = pressed(sight.turns);
        const float haze = metal::saturate(1.0F - reach / extent) * metal::saturate(0.4F + 0.4F * waver(local / (0.1F * size), 9U));
        const float etched = metal::saturate(web + 0.12F * haze);
        return {etched, passed(sight, layers, kind.depth * pressure, 0.0F), sight.matter * kind.opacity * (web + haze)};
    }

    auto water(const float2 local, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float edge = outline(local * float2(0.8F, 1.25F)) + 0.0055F * size * waver(local / (0.09F * size), 10U);
        const auto ring = [&](const float inside, const float strength, const uint stream) {
            const float from = edge + inside * size * (1.0F + 0.22F * waver(local / (0.25F * size), stream));
            const float kept = metal::smoothstep(-0.8F, 1.5F, waver(local / (0.18F * size), stream + 1U));
            return strength * kept * metal::exp(-metal::abs(from) / metal::max(kind.width * (from > 0.0F ? 0.2F : 0.6F + 2.0F * draw.w), 0.5F * sight.pixel));
        };
        const float silt = metal::saturate(-edge / (0.35F * size)) * metal::max(0.31F * waver(local / (0.06F * size), 17U), 0.0F);
        const float left = ring(0.0F, 1.0F, 11U) + ring(0.06F * (1.0F + draw.y), 0.35F, 13U) + ring(0.17F * (1.0F + draw.z), 0.2F, 15U) + 0.35F * silt;
        return {1.0F, passed(sight, layers, 0.0F, kind.opacity * pressed(sight.turns) * left), 0.0F};
    }

    auto picture(const float2 local, const Film_drawings drawings, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        const float2 grid = float2(metal::max(uint2(kind.columns, kind.rows), 1U));
        const float blur = sight.blur(kind.height);
        const float2 place = local / (size * float2(1.0F, tall)) + 0.5F;
        const uint specimen = uint(draw.z * grid.x * grid.y);
        const float2 cell(float(specimen % uint(grid.x)), float(specimen / uint(grid.x)));
        const float4 drawn = drawings.seen(kind.drawing, (cell + metal::saturate(place)) / grid, blur / (size * grid.x));
        const float pressure = pressed(sight.turns);
        const float3 light = metal::clamp(drawn.rgb, 1.0e-6F, 1.0F);
        const float3 covered = metal::powr(light, kind.opacity * pressure * sight.matter);
        const float3 cut = layers.opened(sight.cut * kind.depth * pressure * (1.0F - luminance(light)));
        const float inside = shape_coverage(shape_sample(rounded_box(0.5F * size * float2(1.0F, tall), 0.0F), local).distance, blur);
        return {inside * drawn.a, float4(kind.depth > 0.0F ? cut : covered, 1.0F), 0.0F};
    }

    [[gnu::always_inline]] auto traced(const float2 local, const Film_rows rows, const Film_drawings drawings, const Film_sight sight, const Film_layers layers) const -> Film_trace {
        switch (kind.shape) {
        case film_mark_code_stroke:
            return stroke(local, sight, layers);
        case film_mark_code_particle:
            return particle(local, sight, layers);
        case film_mark_code_fiber:
            return fiber(local, sight, layers);
        case film_mark_code_mold:
            return mold(local, sight, layers);
        case film_mark_code_water:
            return water(local, sight, layers);
        case film_mark_code_picture:
            return picture(local, drawings, sight, layers);
        case film_mark_code_path:
            return path(local, rows, sight, layers);
        }
    }
};

// --- [SEARCH]

struct Nearby_marks {
    uint order;
    bool scattered;
    float2 center;
    float2 place;
    float2 margin;
    float2 cell;
    Cell_window<2> window;
    int turn;
    float expected;
    uint slots;
    uint field;
    float step;
    float first_copy;
    uint count;
};

struct Film_marked {
    Film_marking marking;
    film_place_code place;
    Film_rows rows;
    Film_drawings drawings;

    auto axes() const -> metal::float2x2 { return rotation(marking.frame.gauge.travel); }

    auto pitch() const -> float { return marking.frame.gauge.pitch; }

    auto median(const thread Film_marks& kind) const -> float { return kind.size > 0.0F ? kind.size : float(metal::max(kind.span.count, 1U)) * pitch(); }

    auto nearby(const uint order, const float2 point, const float2 half_box) const -> Nearby_marks {
        constexpr float square_centimeter = 1.0e+8F;
        constexpr float narrowest = 16.0F;
        constexpr uint widest = 256U;
        const Film_marks kind = rows.marks[order];
        const Film_frame frame = marking.frame;
        const bool strip = kind.place == film_place_code_strip;
        const bool scattered = kind.density > 0.0F;
        const metal::float2x2 turned = axes();
        const float2 center = turned * point;
        const float2 reach = Film_mark::reach(kind, median(kind), drawings.tall(kind));
        const float2 margin = reach + metal::float2x2(metal::abs(turned[0]), metal::abs(turned[1])) * half_box + Film_mark::softness(kind, marking);
        const float2 cell = metal::exp2(metal::ceil(metal::log2(metal::max(2.0F * reach, narrowest))));
        const float expected = marking.amount * kind.density * cell.x * cell.y / square_centimeter;
        const float lifted = fold(Steps<film_damage_limit_events>(marking.events), 1.0F, [&](const uint event, const float held) { return held + metal::max(rows.events[event].lift, 0.0F); });
        const uint slots = uint(metal::clamp(metal::ceil(expected * lifted * bursting(kind)), 0.0F, float(film_damage_limit_crowd)));
        const Film_place at = strip && scattered ? frame.strip(point, cell.y) : Film_place{strip ? frame.after(kind.span.first, point) : center, 0};
        const float2 place_of = scattered ? at.at : at.at - float2(kind.across, pitch() * (kind.along + (kind.size > 0.0F ? 0.0F : 0.5F * float(metal::max(kind.span.count, 1U) - 1U))));
        const Cell_window<2> window = Cell_window<2>::between(int2(metal::floor((place_of - margin) / cell)), int2(metal::floor((place_of + margin) / cell)), widest);
        const float step = strip ? kind.interval * pitch() : 0.0F;
        const float last = kind.span.count > 0U ? metal::ceil(float(kind.span.count) / metal::max(kind.interval, FLT_MIN)) - 1.0F : INFINITY;
        const float2 copies(metal::max(metal::ceil((place_of.y - margin.y) / step), 0.0F), metal::min(metal::floor((place_of.y + margin.y) / step), last));
        const uint repeated = step > 0.0F ? uint(metal::clamp(copies.y - copies.x + 1.0F, 0.0F, float(film_damage_limit_crowd))) : 1U;
        const bool shown = kind.place == place && (strip || kind.span.level(float(frame.index)) > 0.0F);
        return {
            order,
            scattered,
            center,
            place_of,
            margin,
            cell,
            window,
            at.turn,
            expected,
            slots,
            pcg(uint4(frame.draws(kind.seed), uint(kind.shape), uint(kind.place), 0U)).x,
            step,
            step > 0.0F ? copies.x : 0.0F,
            !shown      ? 0U
            : scattered ? window.count() * slots
                        : repeated
        };
    }

    [[gnu::always_inline]] auto candidate(const thread Nearby_marks& held, const uint step) const -> Film_candidate { return held.scattered ? strewn(held, step) : set(held, step); }

    [[gnu::always_inline]] auto wear(const Film_found found, const float2 point, const Film_layers layers) const -> float4 {
        const Film_marks kind = rows.marks[found.kind];
        const Film_frame frame = marking.frame;
        const bool gate = kind.place == film_place_code_gate;
        const float2 at = axes() * point;
        const Film_mark mark = Film_mark::dealt(kind, found.key, median(kind), drawings.tall(kind));
        const float2 apart = at - found.at;
        const float seconds = kind.pace / metal::max(metal::abs(frame.gauge.rate), 1.0F);
        const Film_sight sight{
            frame.pixel, marking.defocus, 1.0F, 1.0F, axes() * float2(marking.lamp), marking.wetting, gate ? float(frame.index) * metal::min(seconds, 1.0F) : 0.0F, seconds / pitch()
        };
        const float level = gate ? kind.span.level(float(frame.index)) : kind.size > 0.0F ? 1.0F : kind.span.level(float(frame.index) + at.y / pitch());
        const bool lifted = kind.height > 0.0F && kind.shadow > 0.0F && kind.shape != film_mark_code_stroke && kind.shape != film_mark_code_path;
        const auto shaded = [&] {
            const Film_sight cast = with<&Film_sight::focus, &Film_sight::matter, &Film_sight::cut>(sight, 1.0F, kind.shadow, 0.0F);
            return mark.traced(mark.axes * (apart - sight.lamp * kind.height), rows, drawings, cast, layers).density(level);
        };
        const auto seen = [&] { return mark.traced(mark.axes * apart, rows, drawings, sight, layers).density(level) + (lifted ? shaded() : float4(0.0F)); };
        return level > 0.0F && mark.reached(apart, Film_mark::softness(kind, marking)) ? seen() : float4(0.0F);
    }

    auto worn(const float2 point, const Film_layers layers) const -> float4 {
        constexpr uint budget = 0x10000U;
        const auto opened = [&](const uint order) __attribute__((always_inline)) { return nearby(order, point, float2(0.0F)); };
        return fold_groups(Steps<budget>(),
            metal::min(marking.marks, uint(film_damage_limit_populations)),
            float4(0.0F),
            opened,
            [&](const thread Nearby_marks& held, const uint step, const float4 sum) __attribute__((always_inline)) {
                const Film_candidate near = candidate(held, step);
                return near.kept ? sum + wear(near.found, point, layers) : sum;
            });
    }

private:
    static auto bursting(const thread Film_marks& kind) -> float {
        constexpr float ramped = 0.875F;
        return kind.gathering > 0.0F ? 1.0F / (ramped * (1.0F - kind.gathering)) : 1.0F;
    }

    static auto gathered(const thread Film_marks& kind, const float2 at, const uint field) -> float {
        constexpr float ramp = 0.25F;
        const auto level = [&] { return normal_survival(-gradient_noise(at / kind.burst, branch(field, 1U)) / noise_deviation); };
        return kind.gathering > 0.0F ? metal::saturate((level() - kind.gathering) / (ramp * (1.0F - kind.gathering))) * bursting(kind) : 1.0F;
    }

    [[gnu::always_inline]] auto strewn(const thread Nearby_marks& held, const uint step) const -> Film_candidate {
        const Film_marks kind = rows.marks[held.order];
        const Film_frame frame = marking.frame;
        const uint slot = step % held.slots;
        const int2 cell = held.window[step / held.slots];
        const int2 whole = cell + int2(0, held.turn);
        const uint4 words = pcg(uint4(uint2(whole), slot, held.field));
        const float4 where = unit_draws(words);
        const float2 apart = held.place - (float2(cell) + where.xy) * held.cell;
        const float2 at = held.center - apart;
        const auto wanted = [&] {
            const float frames = float(frame.index) + (kind.place == film_place_code_strip ? at.y / pitch() : 0.0F);
            const float events = fold(Steps<film_damage_limit_events>(marking.events), 1.0F, [&](const uint event, const float sum) {
                const Film_event risen = rows.events[event];
                return sum + risen.lift * risen.span.level(frames);
            });
            const float2 picture = (metal::transpose(axes()) * at) / float2(frame.gauge.picture) + 0.5F;
            return held.expected * kind.span.level(frames) * metal::max(events, 0.0F) * gathered(kind, (float2(whole) + where.xy) * held.cell, held.field) * drawings.wanted(picture);
        };
        return {{at, words.w, held.order}, metal::all(metal::abs(apart) < held.margin) && float(slot) + where.z < wanted()};
    }

    [[gnu::always_inline]] auto set(const thread Nearby_marks& held, const uint step) const -> Film_candidate {
        const Film_marks kind = rows.marks[held.order];
        const float copy = held.first_copy + float(step);
        const uint key = pcg(uint3(held.field, uint(copy), 1U)).x;
        const auto strayed = [&] { return normal_quantile(unit_draws(key, 2U)).xy; };
        const auto trembling = [&] { return float2(marking.frame.drift(key, kind.pace), marking.frame.drift(key + 1U, kind.pace)); };
        const float2 moved = kind.place == film_place_code_gate ? trembling() : held.step > 0.0F ? strayed() : float2(0.0F);
        const float2 apart = held.place - float2(0.0F, copy * held.step) - kind.wander * moved;
        return {{held.center - apart, key, held.order}, metal::all(metal::abs(apart) < held.margin + 3.0F * kind.wander)};
    }
};

// --- [STRIP]

template <typename Marks>
[[gnu::always_inline]] static inline auto damaged(const float4 film, const float2 at, const Film_damage damage, const float3 depths, const thread Marks& marks) -> float4 {
    const Film_frame frame = damage.marking.frame;
    const float2 point = frame.gate(at);
    const auto uneven = [&] {
        constexpr float cells = 4096.0F;
        const float2 place = frame.strip(point, cells * damage.unevenness_size).at / damage.unevenness_size;
        return gradient_noise(place, frame.draws(0x756E6576U)) / noise_deviation;
    };
    const float developed = metal::max(damage.unevenness > 0.0F ? 1.0F + damage.unevenness * uneven() : 1.0F, 0.0F);
    const float3 aged = film.rgb * (1.0F - float3(damage.fading)) * developed + float3(0.0F, 0.0F, damage.stain);
    const float4 change = marks(point, Film_layers::of(aged, depths));
    return float4(metal::max(aged + change.rgb, 0.0F), film.a + change.a);
}

template <typename Marks>
[[gnu::always_inline]] static inline auto damaged_picture(const float4 color, const float2 at, const Film_damage damage, const thread Marks& marks) -> float4 {
    const Film_frame frame = damage.marking.frame;
    const float3 held = frame.density(unpremultiply(color).rgb);
    const float3 depths = Film_curve{film_stock(damage.stock, nullptr), {}}.depths();
    const float4 left = damaged(float4(held, 0.0F), at, damage, depths, marks);
    return frame.shown(color, held, left.rgb + left.a);
}

// --- [GATE]

template <typename Picture, typename Marks, typename Strip>
[[gnu::always_inline]] static inline auto projected(const Picture picture, const float2 at, const Film_gate gate, const thread Marks& marks, const float share, const Strip strip) -> float4 {
    constexpr uint most = 64U;
    constexpr uint least = 8U;
    const Film_frame frame = gate.marking.frame;
    const imaging_film_gate_motion motion = imaging_film_gate_moved(gate);
    const float lifted = share * motion.lifted;
    const metal::float2x2 axes = rotation(frame.gauge.travel);
    const float2 point = frame.gate(at);
    const float2 film = axes * (point * (1.0F + lifted / gate.focal_length)) - share * float2(motion.across, motion.along);
    const Film_picture under = frame.picture(film);
    const float blur = imaging_film_gate_blur(gate, lifted);
    const float radius = blur / frame.pixel;
    const uint taps = radius > 0.5F ? metal::clamp(uint(metal::ceil(M_PI_F * radius * radius)), least, most) : 1U;
    const float turn = golden_sequence(uint(frame.index), metal::fract(52.9829189F * metal::fract(metal::dot(metal::floor(at), float2(0.06711056F, 0.00583715F)))));
    const float4 seen = fold(Steps<most>(taps), float4(0.0F), [&](const uint tap, const float4 sum) {
        return sum + picture(under.texel + (taps > 1U ? radius * fibonacci_point(tap, taps, float2(turn, 0.5F)).disc() : float2(0.0F)));
    }) / float(taps);
    const float4 passed = strip(float4(seen.rgb * metal::mix(1.0F, under.share, share), seen.a), frame.texel(metal::transpose(axes) * film), blur);
    const float4 change = share * marks(point, Film_layers::of(float3(0.0F), float3(1.0F)));
    const float2 half_opening = 0.5F * gate.opening * float2(frame.gauge.picture);
    const float opened =
        shape_coverage(shape_sample(rounded_box(half_opening, metal::min(gate.corner, metal::min(half_opening.x, half_opening.y))), point).distance, metal::max(gate.edge, frame.pixel));
    const Film_frame lamp = with<&Film_frame::index>(frame, frame.index + gate.stood);
    const float lit = metal::mix(1.0F, opened * metal::exp2(gate.flicker * lamp.drift(0U, gate.flutter)), share);
    return float4(passed.rgb * metal::exp10(-change.rgb - change.a) * lit, passed.a);
}
#endif
