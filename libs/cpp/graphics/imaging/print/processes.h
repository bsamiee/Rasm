#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "halftones.h"
#include "inks.h"
#include "paper.h"
#include "variation.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/sequences.h"
#include "graphics/shading/textures.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [PRESS]

typedef struct SUBJECT(pattern) imaging_ink_wash {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet one wash of thin ink reaches, 0 for a full film");
    float size PARAMETER(parameter_unit_meter, 1.0e-4F, 1.0F, "Width of a pool");
    uint32_t layers PARAMETER(parameter_unit_one, 1.0F, 6.0F, "Washes laid one over another");
    float pooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of the film inside a pool");
    float tide PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Film pigment leaves where a pool dries, as a share of its thickness");
    float tide_width PARAMETER(parameter_unit_meter, 1.0e-5F, 0.05F, "Width of that line");
    float retreat PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Water level lost per layer, zero for independent washes");
    float settling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Change of film per standard deviation of the tooth below its mean");
    float head PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth of liquid over the mean sheet, 0 for a film that follows the sheet");
    packed_float2 drainage PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of film over the width and height of the image, toward the low edge");
} imaging_ink_wash;

typedef struct SUBJECT(age) imaging_feed_roller {
    float lift PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the wet film of earlier plates the roller lifts at each later pass and lays down one turn on, 0 for none");
    float place PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Middle of its track across the sheet");
    float width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of its track");
    float circumference PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length of sheet one turn covers");
} imaging_feed_roller;

typedef struct SUBJECT(variation) imaging_brush_profile {
    packed_float4 sides PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Paper showing in successive fifths of the half stroke, from the edge inward");
    float middle PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Paper showing in the central fifth of the stroke");
} imaging_brush_profile;

typedef struct SUBJECT(variation) imaging_print_press {
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Thickness of the dry film of a solid, 0 for a die that carries no ink") USUAL(5.0e-7F, 3.0e-5F);
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a tone the depth of the film carries in place of its area, 0 for dots of one film and near 1 for photogravure");
    float land PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of every tone the plate keeps bare, as the resin dust of an aquatint or a photogravure does");
    float roughness PARAMETER(parameter_unit_one, 0.02F, 1.0F, "Roughness of the dry film, low for gloss");
    float absorbed PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of the dry film that soaks into the sheet, where it adds no height and leaves the finish of the sheet. 0 for ink that dries on top");
    float spread PARAMETER(parameter_unit_meter, -0.0002F, 0.001F, "Creep of ink past the plate's edge, the cause of dot gain") USUAL(0.0F, 4.0e-5F);
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Standard deviation of an edge along the fibers it meets");
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Distance inside an edge where squeezed ink gathers");
    float rim_gain PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Film added at that distance, as a share of its thickness");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Distance inside an edge of the pale line a relief plate leaves behind its squeezed rim");
    float gap_loss PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the film missing in that line, 0 for none");
    float rounding PARAMETER(
        parameter_unit_meter, 0.0F, 0.002F, "Distance inside an edge over which the film rises to its full thickness, as resin and toner melt round. 0 for a film that ends square")
        USUAL(0.0F, 2.0e-4F);
    float bite PARAMETER(parameter_unit_meter, -0.0005F, 0.002F, "Depth the plate presses into the sheet, below 0 where paper is drawn up into an engraved line") USUAL(-0.0001F, 0.0002F);
    float starvation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a solid the ink fails to reach in the hollows of the sheet");
    packed_float2 lean PARAMETER(
        parameter_unit_one, -1.0F, 1.0F, "Starvation added at one edge of the print and none at the other, where the press or the hand bears on one side. Above 0 the right and the foot go short")
        LANES("right", "down") USUAL(-0.5F, 0.5F);
    float dryness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet the thin streaks and hollows of a dry brush or roller leave bare");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Width the edges of the plate lose over a thousand sheets of a run, more in some places than in others") USUAL(0.0F, 2.0e-5F);
    float misregistration PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the plate from register");
    float skew PARAMETER(parameter_unit_radian, 0.0F, 0.05F, "Standard deviation of the plate's rotation");
    packed_float2 slur PARAMETER(parameter_unit_meter, -0.01F, 0.01F, "Smear of every mark where sheet and plate slip, across and down") LANES("right", "down") USUAL(-0.0002F, 0.0002F);
    float ghost PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Film a second, faint image leaves, from set-off or a roller's last turn");
    packed_float2 ghost_offset PARAMETER(parameter_unit_meter, -0.5F, 0.5F, "Place of the ghost from the picture") LANES("right", "down") USUAL(-0.02F, 0.02F);
    imaging_feed_roller feed MEANING("Rubber roller that pulls the sheet through and tracks ink that never dried, as on a stencil duplicator");
    imaging_film_variation mottle MEANING("Clouds in a solid");
    imaging_film_variation streaks MEANING("Lines from rollers, squeegees or the grain of a block");
    imaging_film_variation chatter MEANING("Ridges a gouge leaves standing in cleared ground");
    imaging_ink_wash wash MEANING("Pools of thin ink in place of an even film");
    imaging_scattered_marks splatter MEANING("Drops thrown beside the picture");
    float brush PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the stroke across the streaks, 0 for a roller with even ink loss") USUAL(0.0F, 0.03F);
    imaging_brush_profile thinning MEANING("First gaps at the sides as a loaded brush spends its ink");
    imaging_brush_profile depleted MEANING("Gaps across the whole stroke when little ink is left");

#ifdef __METAL_VERSION__
    auto area(float tone) const -> float;
    auto deepened(float tone) const -> float;
    auto laid(float inside, float texel, float variation) const -> float;
    auto starved(float2 uv) const -> float;
#endif
#if defined(__cplusplus) || defined(__METAL_VERSION__)
    auto reach() const -> float {
        const float ridge = rim_gain != 0.0F ? 5.0F * rim : 0.0F;
        const float pale = gap_loss > 0.0F ? 2.2F * gap : 0.0F;
        const float edge = ridge > pale ? ridge : pale;
        return edge > rounding ? edge : rounding;
    }
#endif
} imaging_print_press;

// --- [PLATES]

typedef enum __attribute__((enum_extensibility(closed))) imaging_plate_source : uint32_t {
    imaging_plate_source_color MEANING("Solved from the colors of the picture"),
    imaging_plate_source_inks MEANING("Wherever a plate solved from color prints, for an underbase or a varnish over the inks"),
    imaging_plate_source_artwork MEANING("Its channel of the artwork, for a spot varnish, a foil or a die"),
    imaging_plate_source_sheet MEANING("The whole sheet, for a flood coat")
} imaging_plate_source;

typedef enum __attribute__((enum_extensibility(closed))) imaging_plate_exposure : uint32_t {
    imaging_plate_exposure_own MEANING("The plate where it landed"),
    imaging_plate_exposure_ghost MEANING("Its ghost"),
    imaging_plate_exposure_track MEANING("What the feed roller carried on by one turn")
} imaging_plate_exposure;

enum { imaging_plate_constant_exposure = 0, imaging_plate_constant_marks = 2 };

typedef struct SUBJECT(tone) imaging_plate_curve {
    float onset PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone the plate begins to print at");
    float full PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Tone it prints solid at, 0 to leave the tones as they are");
    float lift PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Halvings of the exponent between them, above 0 for darker middle tones");
} imaging_plate_curve;

typedef struct SUBJECT(tone) imaging_print_plate {
    imaging_ink ink;
    imaging_print_screen screen;
    imaging_print_press press MEANING("Unit this plate prints on, its film and its faults");
    uint32_t run PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Trip of the sheet through the press in which the plate prints. Inks of one trip meet wet, and dry before the next");
    imaging_plate_source tones MEANING("Where the tones of the plate come from");
    uint32_t channel PARAMETER(parameter_unit_one, 0.0F, 31.0F, "Channel of the artwork the plate prints, four to a plane");
    uint32_t shared PARAMETER(parameter_unit_one, 0.0F, 32.0F, "Plates solved from color that hold one number here print one separation, as a double hit does. 0 for a separation of its own");
    float neutral PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a neutral mixture this plate prints in place of the colors, 0 for a color ink");
    imaging_plate_curve curve;
    packed_float3 tints PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Flat tints the plate is laid in beside bare paper and solid ink, 0 for none. Every tone takes the nearest of them, as a colorist's do on a comic")
        LANES("first", "second", "third");
    float growth PARAMETER(parameter_unit_meter, -0.005F, 0.005F, "Growth of every shape on the plate, below 0 for an underbase held back from the edges of its colors") USUAL(-0.0005F, 0.0003F);
    packed_float2 offset PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Shift of the plate from register") LANES("right", "down") USUAL(-0.001F, 0.001F);
    float turn PARAMETER(parameter_unit_radian, -0.1F, 0.1F, "Rotation of the plate from register");
    float stretch PARAMETER(parameter_unit_one, -0.1F, 0.1F, "Growth of the printed picture as a share of the plate's length");
    uint32_t choice PARAMETER(parameter_unit_one, 0U, imaging_screen_tile_limit - 1U, "Screen by object number, 0 for this plate's own screen, 1 for the first other screen");

#ifdef __METAL_VERSION__
    auto tinted(float tone) const -> float;
#endif
} imaging_print_plate;

// --- [SETTER]

typedef enum __attribute__((flag_enum)) imaging_setter_flags : uint32_t {
    imaging_setter_flags_none = 0U,
    imaging_setter_flags_mirrored MEANING("Wrong reading, for film exposed emulsion down") = 1U << 0U,
    imaging_setter_flags_reversed MEANING("Clear where ink prints, for a negative") = 1U << 1U
} imaging_setter_flags;

typedef struct SUBJECT(age) imaging_plate_marks {
    float distance PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance of the marks from the trimmed edge, which keeps them out of the bleed") USUAL(0.002F, 0.006F);
    float length PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Length of a crop mark, 0 for none") USUAL(0.003F, 0.01F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the line of a mark") USUAL(5.0e-5F, 2.0e-4F);
    float target PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of the register target in the middle of each side, 0 for none") USUAL(0.002F, 0.005F);
    float wedge PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Side of one patch of the tone wedge below the sheet, 0 for none") USUAL(0.004F, 0.008F);
    float label PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Height of the plate's name above the sheet, 0 for none") USUAL(0.003F, 0.008F);
} imaging_plate_marks;

typedef struct SUBJECT(tone) imaging_plate_setter {
    float resolution PARAMETER(parameter_unit_one, 1.0F, 25400.0F, "Dots the setter exposes along an inch") USUAL(1200.0F, 4000.0F);
    packed_float2 trim PARAMETER(parameter_unit_meter, 0.0F, 20.0F, "Width and height the sheet is cut to, in the middle of the plate. The plan takes those of the sheet where they are 0")
        LANES("width", "height") USUAL(0.05F, 1.2F);
    float margin PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of plate around the trimmed sheet, which holds the bleed and the marks") USUAL(0.005F, 0.02F);
    uint32_t first_column SUPPLIED("Dot of the whole plate at the left of this image, in eights");
    uint32_t first_row SUPPLIED("Row of dots at its top");
    imaging_setter_flags flags;
    imaging_plate_marks marks;
} imaging_plate_setter;

typedef struct imaging_plate_extent {
    uint32_t columns MEANING("Dots across the plate. An image of it holds eight to a byte, the first in the highest bit");
    uint32_t rows;
} imaging_plate_extent;

// --- [PROCESS]

typedef struct SUBJECT(tone) imaging_print_separation {
    float ink_limit PARAMETER(parameter_unit_one, 0.5F, 32.0F, "Most ink on one spot, in full films. Black takes over from the colors where it binds") USUAL(1.8F, 3.4F);
    float gain_compensation PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of each unit's dot gain the plates allow for. 0 prints dark, as copy shops and fanzines do");
    float absolute PARAMETER(parameter_unit_one, 0.0F, 1.0F, "0 moves white to the paper and black to the darkest ink, 1 matches colors in absolute light");
    float trap PARAMETER(parameter_unit_meter, 0.0F, 0.002F, "Reach of a lighter ink under a darker neighbor");
    float economy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Weight of saving ink against matching color. Higher values print with fewer inks") USUAL(1.0e-5F, 0.01F);
} imaging_print_separation;

typedef struct SUBJECT(tone) imaging_print_process {
    uint32_t count SUPPLIED("Plates in print order, first ink lowest. Their rows follow this record in the same buffer");
    float texel_size SUPPLIED("Meters of sheet one pixel shows");
    packed_float2 center SUPPLIED("Place on the sheet the middle of this image shows, meters right and down, for a print drawn in windows") LANES("right", "down");
    packed_float2 place SUPPLIED("Middle of the picture handed in, meters right and down from the middle of the sheet. It can be one part of the print") LANES("right", "down");
    packed_float2 size SUPPLIED("Width and height that picture covers, meters") LANES("width", "height");
    shading_random_seed paper SUPPLIED(
        "Draw of the sheet, which a plan takes from the record of the sheet. Its numbers add to the seed of the tooth, so a drawing on a tooth with that seed finds the same hollows");
    shading_random_seed registration MEANING("Draw of where every plate lands");
    shading_random_seed screen MEANING("Draw of chance in the screens and of where a plate wears, which stay on it through a run");
    shading_random_seed press MEANING("Draw of clouds, streaks, starvation, washes and drops");
    imaging_print_separation separation;
    imaging_paper_stock stock;
    uint32_t alternatives SUPPLIED("Number of other screens following the last plate");
    float time SUPPLIED("Seconds at which the plate fields are read");
} imaging_print_process;

typedef enum __attribute__((enum_extensibility(closed))) imaging_separation_table {
    imaging_separation_table_coarsest MEANING("Colors along a side of the first table. Each next one doubles its steps and starts from the last") = 3U,
    imaging_separation_table_side = 33U
} imaging_separation_table;

typedef struct SUBJECT(tone) imaging_halftone {
    shading_texture_table films MEANING("Tones of the plates over every color, 33 rows for each four plates, as `imaging_separation_table` solves them");
    shading_texture_table inks MEANING("Solved inks, as `imaging_ink_table` writes them");
    shading_texture_table thresholds MEANING("Screens of all plates one below another, as `imaging_screen_thresholds` writes them");
    packed_float2 corner PARAMETER(parameter_unit_meter, -20.0F, 20.0F, "Place on the sheet of the picture's first corner") LANES("right", "down");
    imaging_print_process process MEANING("The plates follow it");
} imaging_halftone;

static_assert(sizeof(imaging_ink_wash) == 44U && sizeof(imaging_feed_roller) == 16U);
static_assert(sizeof(imaging_brush_profile) == 20U && sizeof(imaging_print_press) == 312U && alignof(imaging_print_press) == 4U && __builtin_offsetof(imaging_print_press, mottle) == 116U
              && __builtin_offsetof(imaging_print_press, wash) == 164U);
static_assert(sizeof(imaging_print_plate) == sizeof(imaging_ink) + sizeof(imaging_print_screen) + sizeof(imaging_print_press) + 68U && alignof(imaging_print_plate) == 4U);
static_assert(sizeof(imaging_plate_curve) == 12U && sizeof(imaging_plate_marks) == 24U && sizeof(imaging_plate_setter) == 52U && __builtin_offsetof(imaging_plate_setter, marks) == 28U);
static_assert(sizeof(imaging_print_separation) == 20U && alignof(imaging_print_separation) == 4U);
static_assert(sizeof(imaging_print_process) % 16U == 0U && sizeof(imaging_print_process) == 60U + 4U * sizeof(shading_random_seed) + sizeof(imaging_paper_stock));
static_assert(
    sizeof(imaging_halftone) == 32U + sizeof(imaging_print_process) && alignof(imaging_halftone) == 8U && sizeof(imaging_halftone) % 16U == 0U && __builtin_offsetof(imaging_halftone, process) == 32U);

#ifdef __METAL_VERSION__

// --- [LAYERS]

struct Printed_light {
    Band_spectrum passed;
    Band_spectrum front;
    Band_spectrum back;
};

template <typename Value>
struct Wet_share {
    Value share{0.0F};
    Value refused{0.0F};

    auto taken() const -> Value { return 1.0F - share * refused; }

    auto under(const float area, const float refusal, const Value full, const Value thinned) const -> Wet_share {
        const Value first = area * (1.0F - share) * full;
        const Value again = area * share * thinned;
        const Value past = (1.0F - area) * share;
        const Value wet = first + again + past;
        return {safe_div(wet, wet + (1.0F - area) * (1.0F - share)), safe_div(first * refusal + again * metal::max(refused, Value(refusal)) + past * refused, wet)};
    }
};

struct Wet_ink {
    uint run = 0U;
    Wet_share<float> area{};
    Wet_share<float4> shorter{};
    Wet_share<float4> longer{};

    auto beneath(const device imaging_print_plate& plate) const -> Wet_ink { return plate.run == run ? *this : Wet_ink{plate.run}; }
};

struct Laid_ink {
    float share;
    Ink_layer solid;
    Wet_ink wet;

    auto passed() const -> Band_spectrum {
        return solid.passed.mapped([&](const float4 passed) { return metal::mix(float4(1.0F), passed, share); });
    }
};

struct Laid_inks {
    Printed_light light{1.0F, 0.0F, 0.0F};
    Wet_ink near{};
    Wet_ink wide{};
};

struct Plate_films {
    float4 share;
    float4 film;

    auto operator[](const uint plate) const -> float2 { return float2(share[plate], film[plate]); }

    friend auto operator+(const Plate_films a, const Plate_films b) -> Plate_films { return {a.share + b.share, a.film + b.film}; }

    friend auto operator*(const Plate_films films, const float amount) -> Plate_films { return {films.share * amount, films.film * amount}; }
};

struct Print_place {
    Plate_films near;
    Plate_films wide;
};

struct Print_face {
    Laid_inks inks;
    float3 facing;
    float3 edge;
    float mirrored;
    float scatter;
    float roughness;
};

#endif

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline imaging_plate_extent imaging_plate_setter_extent(const imaging_plate_setter setter) {
    const float dots = setter.resolution / 0.0254F;
    const float columns = __builtin_ceilf((setter.trim.x + 2.0F * setter.margin) * dots);
    const float rows = __builtin_ceilf((setter.trim.y + 2.0F * setter.margin) * dots);
    const imaging_plate_extent extent = {.columns = STATIC_CAST(uint32_t, columns), .rows = STATIC_CAST(uint32_t, rows)};
    return extent;
}

#ifdef __METAL_VERSION__

// --- [JOB]

static inline auto print_process(const device uchar* const bytes) -> const device imaging_print_process& { return *reinterpret_cast<const device imaging_print_process*>(bytes); }

static inline auto print_plates(const device imaging_print_process& process) -> const device imaging_print_plate* {
    const device uchar* const bytes = reinterpret_cast<const device uchar*>(&process);
    return reinterpret_cast<const device imaging_print_plate*>(bytes + sizeof(imaging_print_process));
}

static inline auto screen_index(const device imaging_print_process& process, const uint index, const uint choice) -> uint {
    return choice > 0U && choice <= process.alternatives ? process.count + choice - 1U : index;
}

static inline auto screen_at(const device imaging_print_process& process, const uint which) -> const device imaging_print_screen& {
    const device imaging_print_plate* const plates = print_plates(process);
    const device imaging_print_screen* const others = reinterpret_cast<const device imaging_print_screen*>(plates + process.count);
    return which < process.count ? plates[which].screen : others[which - process.count];
}

static inline auto print_groups(const device imaging_print_process& process) -> uint { return (process.count + 3U) / 4U; }

template <typename Value>
[[gnu::always_inline]] static inline auto plate_lanes(const device imaging_print_process& process, const uint group, const float absent, const Value value) -> float4 {
    const auto lane = [&](const uint at) { return 4U * group + at < process.count ? value(4U * group + at, at) : absent; };
    return float4(lane(0U), lane(1U), lane(2U), lane(3U));
}

template <typename State, typename Look, typename Step>
[[gnu::always_inline]] static inline auto fold_plates(const device imaging_print_process& process, const State start, const Look look, const Step step) -> State {
    return fold(Steps<(imaging_plate_limit_count + 3U) / 4U>(print_groups(process)), start, [&](const uint group, const State& held) __attribute__((always_inline)) {
        const auto seen = look(group);
        return fold(
            Steps<4U>(metal::subsat(process.count, 4U * group)), held, [&](const uint lane, const State& under) __attribute__((always_inline)) { return step(4U * group + lane, lane, seen, under); });
    });
}

static inline auto picture_place(const device imaging_print_process& process, const float2 point) -> float2 { return (point - float2(process.place)) / float2(process.size) + 0.5F; }

static inline auto sheet_window(const device imaging_print_process& process, const uint2 extent) -> Sheet_window { return {float2(process.center), float2(extent) * process.texel_size}; }

static inline auto printed_place(const device imaging_print_process& process, const metal::texture2d<float, metal::access::read> places, const uint2 position, const uint2 extent) -> float2 {
    const float2 pixel = sheet_window(process, extent).place(position, process.texel_size);
    const auto moved = [&] {
        const float4 place = places.read(position);
        return (pixel + place.xy) * float2(metal::copysign(1.0F, place.w), 1.0F);
    };
    return metal::is_null_texture(places) ? pixel : moved();
}

template <typename Stock>
static inline auto sheet_bands(const Stock& stock) -> Band_spectrum {
    return Band_spectrum::sampled(stock.reflectance) * Band_spectrum::reflecting(metal::exp10(-float3(stock.dye)));
}

static inline auto sheet_tooth(const device imaging_print_process& process, const metal::texture2d<float> heights, const float2 point) -> Paper_relief {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const imaging_paper_stock stock = process.stock;
    const float texel = process.texel_size;
    const auto measured = [&] {
        const auto height = [&](const float2 at) { return heights.sample(smooth, sheet_window(process, texture_extent(heights))(at)).r; };
        const float2 slope = 0.5F / texel * central_difference(height, point, texel);
        const float finer = stock.tooth.height * metal::min(texel / float2(stock.tooth.size).y, 1.0F);
        return Paper_relief{Dual<2>(height(point), slope, metal::float2x2(0.0F), finer * finer), Dual<2>(0.0F, float2(0.0F), metal::float2x2(0.0F), stock.tooth.height * stock.tooth.height)};
    };
    return metal::is_null_texture(heights) || stock.tooth.pictured() ? tooth_of(stock, heights, point, texel, process.paper) : measured();
}

// --- [TONES]

inline auto imaging_print_press::area(const float tone) const -> float {
    const auto shallower = [&] { return tone > 0.0F ? metal::powr(metal::saturate(tone), 1.0F - depth) : 0.0F; };
    return (1.0F - land) * (depth > 0.0F ? shallower() : tone);
}

inline auto imaging_print_press::deepened(const float tone) const -> float { return depth > 0.0F ? metal::powr(metal::saturate(tone), depth) : 1.0F; }

inline auto imaging_print_press::laid(const float inside, const float texel, const float variation) const -> float {
    constexpr float breadth = 1.0F / 3.0F;
    const float inset = safe_div(inside, rim);
    const float squeezed = inset > 0.0F ? rim_gain * inset * metal::exp(1.0F - inset) : 0.0F;
    const auto pale = [&] {
        const float away = inside / gap - 1.0F;
        return gap_loss * gaussian_weight(away * away, breadth);
    };
    const float risen = rounding > 0.0F ? metal::saturate((inside + 0.5F * texel) / rounding) : 1.0F;
    return risen * (2.0F - risen) * metal::max(1.0F + squeezed - (gap > 0.0F && gap_loss > 0.0F ? pale() : 0.0F) + variation, 0.0F);
}

inline auto imaging_print_press::starved(const float2 uv) const -> float {
    const float2 side(lean);
    return starvation + metal::dot(metal::abs(side), metal::select(1.0F - uv, uv, side > 0.0F));
}

inline auto imaging_print_plate::tinted(const float tone) const -> float {
    const float3 flat(tints);
    const auto nearer = [&](const float held, const float tint) { return metal::abs(tint - tone) < metal::abs(held - tone) ? tint : held; };
    return metal::any(flat > 0.0F) ? nearer(nearer(nearer(float(tone > 0.5F), flat.x), flat.y), flat.z) : tone;
}

static inline auto washed(const imaging_ink_wash wash, const float2 point, const float texel, const uint field, const float2 page, const float tooth, const float height) -> float2 {
    constexpr uint most_layers = 6U;
    const auto drying = [&] {
        const float least = normal_quantile(1.0F - wash.share);
        const auto pool = [&](const uint layer) {
            const uint own = branch(field, layer);
            const auto level = fbm(branch(own, 0U), {.detail = 6.0F, .roughness = metal::exp2(-1.6F), .lacunarity = 2.0F})(point / wash.size, texel / wash.size);
            const float pigment = 1.0F + wash.pooling * roughened(point, 2.0F * wash.size, texel, branch(own, 1U));
            return float3((level.value - least) * wash.size, metal::max(metal::length(level.slope), FLT_EPSILON), metal::max(pigment, 0.0F));
        };
        const Dried_rim rim{wash.tide_width, 0.0F};
        const float3 first = pool(0U);
        return fold(Steps<most_layers>(wash.layers), float2(0.0F), [&](const uint layer, const float2 held) {
            const bool fresh = layer > 0U && wash.retreat <= 0.0F;
            const float3 water = fresh ? pool(layer) : first;
            const float inside = (water.x - float(layer) * wash.retreat) / water.y;
            const float reached = shape_coverage(-inside, texel);
            const float deposit = rim.width > 0.0F ? wash.tide * rim(inside, texel) : 0.0F;
            const float covered = metal::select(metal::max(held.x, reached), held.x + (1.0F - held.x) * reached, fresh);
            return float2(covered, held.y + water.z * (reached + deposit));
        });
    };
    const float2 pool = wash.share > 0.0F ? drying() : float2(1.0F);
    const float level = wash.head > 0.0F ? height / wash.head : 0.0F;
    const float film = metal::max(1.0F + metal::dot(page, float2(wash.drainage)) - level - wash.settling * tooth, 0.0F);
    return float2(pool.x, pool.y * film);
}

static inline auto curved(const imaging_plate_curve curve, const float tone) -> float {
    return curve.full > curve.onset ? metal::powr(linearstep(curve.onset, curve.full, tone), metal::exp2(-curve.lift)) : tone;
}

[[gnu::always_inline]] static inline auto spread_tone(const imaging_print_screen screen, const float tone, const float spread) -> float {
    return metal::saturate(tone + spread * screen.ruling / meters_per_inch * dot_perimeter(tone));
}

// --- [LAYERS]

[[gnu::always_inline]] static inline auto laid_ink(const device imaging_print_plate& plate, const Ink_layer ink, const Wet_ink before, const float share, const float depth) -> Laid_ink {
    const Wet_ink wet = before.beneath(plate);
    const float refusal = plate.ink.refusal * metal::saturate(depth);
    const auto deep = [&](const float4 passed, const float4 refused) { return metal::powr(metal::max(passed, FLT_MIN), depth * (1.0F - refused)); };
    const auto through = [&](const float4 passed, const Wet_share<float4> met) { return metal::mix(deep(passed, float4(0.0F)), deep(passed, met.refused), met.share); };
    const auto under = [&](const float4 passed, const Wet_share<float4> met) { return met.under(share, refusal, deep(passed, float4(0.0F)), deep(passed, met.refused)); };
    const auto turned = [&](const float4 reflected) { return 1.0F - metal::mix(deep(1.0F - reflected, float4(0.0F)), deep(1.0F - reflected, float4(wet.area.refused)), wet.area.share); };
    return {
        share,
        {{through(ink.passed.shorter, wet.shorter), through(ink.passed.longer, wet.longer)}, ink.reflected.mapped(turned)},
        {plate.run, wet.area.under(share, refusal, 1.0F, 1.0F), under(ink.passed.shorter, wet.shorter), under(ink.passed.longer, wet.longer)}
    };
}

static inline auto ink_over(const Printed_light held, const Laid_ink& near, const Laid_ink& wide, const float contrast) -> Printed_light {
    const float apart = contrast * near.share * (1.0F - near.share);
    const Band_spectrum turned = near.solid.reflected * Band_spectrum(near.share);
    const Band_spectrum returned = near.passed() * wide.passed() + near.solid.passed.mapped([&](const float4 passed) { return apart * (1.0F - passed) * (1.0F - passed); });
    const Band_spectrum bounces = (held.front * turned).mapped([](const float4 reflection) { return 1.0F / metal::max(1.0F - reflection, FLT_EPSILON); });
    const Band_spectrum upper = returned * bounces;
    const Band_spectrum lower = held.passed * bounces;
    return {upper * lower, turned + upper * held.front, held.back + lower * turned};
}

static inline auto printed_reflectance(const Band_spectrum paper, const Printed_light light) -> Band_spectrum {
    const Band_spectrum again = (paper * light.back).mapped([](const float4 returned) { return 1.0F / metal::max(1.0F - returned, FLT_EPSILON); });
    return light.front + paper * again * light.passed;
}

// --- [REGISTER]

static inline auto plate_place(const device imaging_print_process& process, const uint index, const float2 point) -> float2 {
    const device imaging_print_plate& plate = print_plates(process)[index];
    const bool strays = plate.press.misregistration > 0.0F || plate.press.skew > 0.0F;
    const float4 drawn = strays ? normal_draws(int4(0), branch(seeded(process.registration), index)) : float4(0.0F);
    const float2 shift = float2(plate.offset) + plate.press.misregistration * drawn.xy;
    return rotation(-plate.turn - plate.press.skew * drawn.z) * (point - shift) / (1.0F + plate.stretch);
}

// --- [EXPOSURE]

[[gnu::always_inline]] static inline auto screen_bend(const metal::texture2d<float, metal::access::sample> bends, const float2 size, const float2 point) -> Screen_bend {
    constexpr metal::sampler smooth(metal::coord::normalized, metal::address::clamp_to_edge, metal::filter::linear);
    const auto bent = [&]() __attribute__((always_inline)) {
        const float2 step = size / float2(texture_extent(bends));
        const auto shift = [&](const float2 offset) { return bends.sample(smooth, (point + offset) / size + 0.5F).xy; };
        const float2 across = (shift(float2(step.x, 0.0F)) - shift(float2(-step.x, 0.0F))) / (2.0F * step.x);
        const float2 down = (shift(float2(0.0F, step.y)) - shift(float2(0.0F, -step.y))) / (2.0F * step.y);
        return Screen_bend{shift(float2(0.0F)), metal::float2x2(float2(across.x, down.x), float2(across.y, down.y))};
    };
    return metal::is_null_texture(bends) ? Screen_bend{float2(0.0F), metal::float2x2(0.0F)} : bent();
}

template <typename Fields>
[[gnu::always_inline]] static inline auto followed_bend(const imaging_print_screen screen,
    const Screen_bend bend,
    const Fields stripes,
    const Fields waves,
    const Fields swells,
    const Fields swell_waves,
    const float2 size,
    const float2 point,
    const float2 turn) -> Screen_bend {
    const uint field = metal::min(screen.field, uint(imaging_screen_tile_fields) - 1U);
    const float2 uv = point / size + 0.5F;
    const float2 pixel = 1.0F / size;
    const bool follows = screen.layout == imaging_screen_layout_form && !metal::is_null_texture(stripes[field]);
    const bool swings = follows && screen.wave.amplitude > 0.0F && !metal::is_null_texture(swells[field]);
    const Solved_rows rows = follows ? solved_rows(stripes[field], waves[field], uv, pixel, screen.lattice.stagger) : Solved_rows{};
    const Ruled_place swell = swings ? solved_rows(swells[field], swell_waves[field], uv, pixel, 0.0F).place : Ruled_place{};
    return {bend.shift * screen.bend, bend.rates * screen.bend, rows, {stripes[field], waves[field], rows.place, float2(0.0F), uv, pixel, screen.lattice.stagger}, swell, turn};
}

template <typename Table, typename Tone, typename Shape>
static inline auto exposed_edge(const device imaging_print_plate& plate,
    const thread imaging_print_screen& screen,
    const Table thresholds,
    const metal::texture2d<float, metal::access::read> mark,
    const uint index,
    const Tone tone,
    const float2 point,
    const float texel,
    const uint field,
    const Screen_bend& bend,
    const float compensation,
    const bool varied,
    const Shape& shape) -> float {
    const auto cut = [&](const float2 at) {
        const imaging_screen_mesh mesh = screen.mesh;
        const auto stepped = [&] {
            const float2 direction = bearing(mesh.angle);
            const float along = metal::dot(at, direction) / mesh.pitch;
            const float2 beside = 0.5F * mesh.pitch * bearing(mesh.facing);
            const float own = tone(at);
            const bool facing = tone(at + beside) < tone(at - beside);
            return metal::mix(own, tone(at + (metal::floor(along) + 0.5F - along) * mesh.pitch * direction), facing ? 1.0F : mesh.both);
        };
        return mesh.pitch > 0.0F ? stepped() : tone(at);
    };
    const auto laid = [&](const float2 at) { return plate.press.area(cut(at)); };
    const auto rounded = [&](const float radius) {
        constexpr uint taps = 32U;
        const float4 sums = fold(Steps<taps>(), float4(0.0F), [&](const uint tap, const float4 held) {
            const float2 step = fibonacci_point(tap, taps).disc();
            const float weight = 1.0F - metal::length_squared(step);
            const float level = laid(point + step * radius);
            return held + float4(level, level * step, 1.0F) * weight;
        });
        return Plate_tone{sums.x / sums.w, sums.yz / sums.w * 6.0F / radius};
    };
    const Plate_tone held = screen.tool > 0.5F * texel ? rounded(screen.tool) : Plate_tone{laid(point), float2(0.0F)};
    const bool uneven = screen.uneven() || (screen.grain.dot == 0.0F && !metal::is_null_texture(mark));
    const auto order = [&](const Screen_place place, const Screen_names& names) {
        const auto chosen = [&](const float2 middle) { return varied ? shape(names, middle, held) : screen.mark; };
        return (varied && !(screen.grain.dot > 0.0F)) || (uneven && names.followed() && names.parted()) ? named_order(thresholds, index, screen, mark, names, chosen)
                                                                                                        : tile_order(thresholds, index, screen, place);
    };
    const auto screened = [&] { return screened_edge(screen, order, point, held, texel, field, bend, compensation * plate.press.spread); };
    const auto spattered = [&] {
        constexpr float solid = 0.995F;
        const imaging_screen_drops drops = screen.drops;
        const float resolved = screen_resolved(screen.ruling / meters_per_inch * texel);
        const auto nearest = [&] {
            const uint own = branch(field, drops.seed);
            const metal::float2x2 frame = rotation(screen.angle);
            const float2 local = (point - float2(screen.center)) * frame;
            const auto at_drop = [&](const float2 at) { return laid(float2(screen.center) + frame * at); };
            return held.level < solid ? thrown({drops.size, drops.size_spread}, {drops.clear, drops.burst}, drops.roughness, local, texel, own, at_drop) / texel : -depth_of_solid;
        };
        const float mean = 0.5F - held.level;
        return resolved > 0.0F ? metal::mix(mean, nearest(), resolved) : mean;
    };
    const float reach = plate.press.reach();
    const auto deeper = [&] {
        const float level = rounded(reach).level;
        const float share = level > 0.999F ? depth_of_solid : 1.0F - metal::sqrt(metal::saturate(2.0F - 2.0F * level));
        return -metal::max(share * reach / texel, metal::max(screen.tool / texel, 0.5F));
    };
    return screen.ruling == 0.0F && held.level > 0.999F && reach > metal::max(screen.tool, 0.5F * texel) ? deeper() : screen.drops.size > 0.0F ? spattered() : screened();
}

// --- [HALFTONE]

template <typename Table>
static inline auto separated(const float3 color, const Table films, const uint side, const uint group) -> float4 {
    const float3 at = metal::sqrt(metal::saturate(color)) * float(side - 1U);
    const uint3 low = uint3(metal::min(metal::floor(at), float(side - 2U)));
    return tetrahedral(at - float3(low), [&](const uint3 step) { return films.read(uint2(low.x + step.x + side * (low.y + step.y), side * group + low.z + step.z)); });
}

static inline auto halftone_applied(const float4 color, const float2 point, const device imaging_halftone& halftone) -> float4 {
    const device imaging_print_process& process = halftone.process;
    const device imaging_print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float2 place = point * texel + float2(halftone.corner);
    const uint chance = seeded(process.screen);
    const auto struck = [&](const uint index, const uint lane, const float4 tones, const Laid_inks& held) __attribute__((always_inline)) {
        const device imaging_print_plate& plate = plates[index];
        const float tone = plate.tinted(tones[lane]);
        const uint which = screen_index(process, index, plate.choice);
        const imaging_print_screen screen = screen_at(process, which);
        const float spread = plate.press.spread;
        const float2 at = plate_place(process, index, place);
        const float edge = exposed_edge(
            plate,
            screen,
            halftone.thresholds,
            metal::texture2d<float, metal::access::read>{},
            which,
            [&](const float2) { return tone; },
            at,
            texel,
            branch(chance, index),
            Screen_bend{float2(0.0F), metal::float2x2(0.0F)},
            process.separation.gain_compensation,
            false,
            [&](const Screen_names&, const float2, const Plate_tone) { return screen.mark; });
        const float share = screened_coverage(screen, edge, edge * texel - spread, spread, texel, texel);
        const float around = metal::mix(spread_tone(screen, plate.press.area(tone), spread), share, screen.contrast(process.stock.spread));
        const auto over = [&]() __attribute__((always_inline)) {
            const Ink_layer ink = solved_ink(halftone.inks, index);
            const float film = plate.press.deepened(tone);
            const Laid_ink near = laid_ink(plate, ink, held.near, share, film);
            const Laid_ink wide = laid_ink(plate, ink, held.wide, around, film);
            return Laid_inks{ink_over(held.light, near, wide, screen.unresolved_contrast(process.stock.spread, texel)), near.wet, wide.wet};
        };
        return share > 0.0F || around > 0.0F ? over() : held;
    };
    const auto toned = [&](const uint group) { return separated(color.rgb, halftone.films, imaging_separation_table_side, group); };
    const Printed_light light = fold_plates(process, Laid_inks{}, toned, struck).light;
    return float4(printed_reflectance(sheet_bands(process.stock), light).color(), color.a);
}

// --- [FACES]

static inline auto plate_films(const metal::texture2d_array<float, metal::access::sample> impressions, const metal::sampler filter, const float2 uv, const uint group, const uint groups)
    -> Plate_films {
    return {impressions.sample(filter, uv, group), impressions.sample(filter, uv, group + groups)};
}

static inline auto plate_films(const metal::texture2d_array<float, metal::access::read> impressions, const uint2 position, const uint group, const uint groups) -> Plate_films {
    return {impressions.read(position, group), impressions.read(position, group + groups)};
}

template <typename Table, typename Look, typename Choice>
[[gnu::always_inline]] static inline auto print_face(const device imaging_print_process& process, const Table inks, const Look look, const Choice choice) -> Print_face {
    const device imaging_print_plate* const plates = print_plates(process);
    const float texel = process.texel_size;
    const float spread = process.stock.spread;
    const auto inked = [&](const uint index, const uint, const Print_place place, const Print_face& held) __attribute__((always_inline)) {
        const device imaging_print_plate& plate = plates[index];
        const float2 near = place.near[index % 4U];
        const float2 wide = place.wide[index % 4U];
        const auto covered = [&]() __attribute__((always_inline)) {
            const Ink_layer ink = solved_ink(inks, index);
            const imaging_print_screen screen = screen_at(process, choice(index));
            const float contrast = screen.unresolved_contrast(spread, texel);
            const float own = near.x * plate.ink.metal.cover;
            const float4 facing = inks.read(uint2(imaging_ink_table_facing, index));
            const float4 edge = inks.read(uint2(imaging_ink_table_edge, index));
            const auto laid = [&](const float2 film, const Wet_ink before)
                                  __attribute__((always_inline)) { return laid_ink(plate, ink, before, metal::saturate(film.x), safe_div(film.y, film.x * before.beneath(plate).area.taken())); };
            const Laid_ink here = laid(near, held.inks.near);
            const Laid_ink around = laid(wide, held.inks.wide);
            const float3 tint = (here.passed() * here.passed()).color();
            const float beneath = held.mirrored * (1.0F - own);
            return Print_face{
                Laid_inks{ink_over(held.inks.light, here, around, contrast), here.wet, around.wet},
                held.facing * tint + facing.rgb * own,
                held.edge * tint + edge.rgb * own,
                beneath + own,
                safe_div(held.scatter * beneath + edge.w * own, beneath + own),
                metal::mix(held.roughness, metal::saturate(plate.press.roughness), near.x * (1.0F - plate.press.absorbed))
            };
        };
        return near.x > 0.0F || wide.x > 0.0F ? covered() : held;
    };
    return fold_plates(process, Print_face{Laid_inks{}, float3(0.0F), float3(0.0F), 0.0F, 0.0F, process.stock.roughness}, look, inked);
}

#endif
