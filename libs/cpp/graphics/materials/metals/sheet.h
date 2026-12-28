#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/section.h"
#include "graphics/shading/primitives.h"
#include "heat.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_sides = 12, material_most_bars = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_fasteners {
    material_section head MEANING("Section of the head, its washer and the sheet it dishes from the middle out, over the radius");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the washer, 0 for a sheet held by hidden clips") USUAL(0.005F, 0.015F);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between supports along the ribs") USUAL(0.6F, 1.8F);
    float stride PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Ribs from one fastener to the next");
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of a fastener between the start of a rib and the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a fastener from its line") USUAL(0.001F, 0.008F);
    float grip PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that radius a tool holds the head by, round beyond it") USUAL(0.4F, 1.0F);
    float slot PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width and depth of a slot across that part, each head stopped at an angle of its own, 0 for none") USUAL(0.0F, 0.002F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of that part, fewer than 3 for a round one");
#ifdef __METAL_VERSION__
    auto driven(const Dual<2> down, const Dual<2> across, const float4 draw) const -> Dual<2>;
#endif
} material_fasteners;

typedef struct ROLE(finish, 1.0F) SUBJECT(form) material_profile {
    material_section section MEANING("Section of one rib in meters");
    material_fasteners fasteners;
    float sheet_length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length a sheet covers along its ribs, 0 for one without end laps") USUAL(1.0F, 12.0F);
    float sheet_width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width a sheet covers, 0 for no sheet") USUAL(0.3F, 1.2F);
    float end_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the end of a sheet") USUAL(0.0F, 0.3F);
    float side_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the side of a sheet, 0 for a side folded into a seam") USUAL(0.0F, 0.1F);
    packed_float2 gap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Joint left open to the next sheet at its ends and at its sides, through which what lies behind shows") USUAL(0.0F, 0.02F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one rib to the next, 0 leaving the sheet flat") USUAL(0.02F, 0.6F);
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, the step at a lap") USUAL(0.0004F, 0.0015F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the ribs from upright");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a side of a sheet from its place") USUAL(0.0F, 0.003F);
    float strain PARAMETER(parameter_unit_one, 0.0F, 0.02F, "Strain at which the metal yields, by which every bend springs back from the section drawn, 0 for a section measured on the finished sheet")
        USUAL(0.0F, 0.004F);
    float canning PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Rise of a buckle over the width of the flat it stands in, least where a support holds the sheet") USUAL(0.0F, 0.01F);
    float buckle PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Length of a buckle over twice that width, 0 for none") USUAL(0.5F, 2.0F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the coil sheets are cut from") USUAL(0.0F, 10.0F);
    uint32_t seed SEED("Draw of the sheets");
#ifdef __METAL_VERSION__
    auto rib(const Dual<2> across) const -> struct Section_sample;
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_profile;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_stamping {
    material_section section MEANING("Section across an outline, outside at its right, over the gauge");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size that section is formed at: height of a lug or thickness of the sheet cut through, 0 for a plain sheet") USUAL(0.0005F, 0.006F);
    material_fixings rows MEANING("Where the shapes stand on the sheet");
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a drawn shape, below 0 inside, beside those in rows. None where it follows no field");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of a shape") USUAL(0.001F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of its corners");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width lost toward the ends, 0 keeping the sides straight and 1 drawing both ends to a point");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of a shape against its row");
    packed_float2 alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each shape over the one before in its row, and of each row over the one before");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of an edge from its line, as cut yarns end where they please") USUAL(0.0F, 0.0003F);
    float failing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shapes that wore or collapsed");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its height one of those lost at its crown, 0 for none");
    float crumple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between places of one that gave way more, 0 where each sank whole") USUAL(0.001F, 0.02F);
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    float traffic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between a path walked and one left alone, 0 for none") USUAL(0.2F, 2.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of a shape before its corners are rounded, fewer than 3 for a round or a slot");
    uint32_t bars PARAMETER(parameter_unit_one, 0, material_most_bars, "Bars side by side in one group, up to 1 for shapes that stand alone");
    uint32_t finished PARAMETER(parameter_unit_one, 0, 1, "Laid out at 0 on the stock, as a coil is punched before it is bent, at 1 on the finished face, as cloth and leather are punched last");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_stamping;

typedef struct ROLE(substance, 0.1F) SUBJECT(pattern) material_mesh {
    material_interlacing strands MEANING("Wires, bars or bonds of the mesh and the order they cross in");
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire strands are cut from, 0 for strands of one sheet") USUAL(0.0F, 10.0F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_mesh;

typedef struct ROLE(finish, 0.1F) SUBJECT(joints) material_weld {
    material_section crown MEANING("Section across the bead over its width, dipping beside it where the toes are undercut");
    material_section ripple MEANING("Section of one ripple along the bead over the distance between ripples");
    material_heat_tint tint MEANING("Color the arc left beside the bead, its heat starting to fall from the toe");
    material_marks spatter MEANING("Drops thrown on the plate, their depth below 0, crowded beside the bead");
    float thrown PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which those drops thin out by 2.72") USUAL(0.01F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the bead, 0 for no weld") USUAL(0.002F, 0.02F);
    float shield PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width the gas kept bright, 0 for none") USUAL(0.0F, 0.01F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between beads, 0 for one") USUAL(0.0F, 3.0F);
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the first bead from the origin");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of travel");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean distance between ripples, 0 for a smooth bead") USUAL(0.0005F, 0.005F);
    float hand PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the hand in the spacing and height of ripples, 0 for a machine");
    float bow PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Distance the sides of a ripple trail its middle over half the width") USUAL(0.4F, 1.2F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the bead from its line") USUAL(0.0F, 0.001F);
    float weave PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the torch swings to either side as it travels, 0 for a straight run") USUAL(0.0F, 0.006F);
    float beat PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Travel in one such swing there and back") USUAL(0.003F, 0.02F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the width") USUAL(0.0F, 0.1F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which the bead strays and swells, 0 for one that runs true") USUAL(0.02F, 0.3F);
    float stop PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length laid before the arc breaks off and leaves a crater, 0 for a bead without a stop") USUAL(0.05F, 0.4F);
    uint32_t seed SEED("Draw of the beads");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_weld;

#ifdef __METAL_VERSION__

#include "finishes.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"

enum class Sheet_formation : uint { profile, fastener, weld };

struct Periodic_sheet_coordinates {
    Strand_guide guide;
    Repeating_lattice lattice;
    bool upright;

    auto key(const float2 cell, const Sheet_formation formation, const uint field, const uint stream = 0U) const -> uint4 {
        const int2 closed = upright ? lattice.wrapped(int2(int(cell.y), 0)).yx : lattice.wrapped(int2(cell));
        return pcg(uint4(as_type<uint2>(closed), field, 4U * stream + uint(formation)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PERIODIC_COORDINATES]

static inline auto sheet_steps(const float angle, const float2 cell) -> Pattern_steps {
    const bool upright = cell.x <= 0.0F;
    return {upright ? float2(0.0F, cell.y) : float2(cell.x, 0.0F), upright ? float2(0.0F) : float2(0.0F, cell.y), angle};
}

static inline auto sheet_coordinates(const Surface_location at, const float angle, const float2 module, const Pattern_period period) -> Periodic_sheet_coordinates {
    const Repeating_lattice lattice = repeating(sheet_steps(angle, module), period);
    const metal::float2x2 axes = metal::transpose(lattice.stated);
    return {{plane_axis(at, axes[0]), plane_axis(at, axes[1]), false}, lattice, module.x <= 0.0F};
}

// --- [PROFILES]

inline auto material_profile::spacings() const -> metal::array<Pattern_steps, 1> { return {{sheet_steps(angle + M_PI_2_F, float2(sheet_length, sheet_width))}}; }

inline auto material_profile::rib(const Dual<2> across) const -> Section_sample {
    constexpr float most = 1.0F / 3.0F;
    constexpr float straight = 0x1p-12F;
    const material_corner_rows drawn = section.corners;
    const int count = int(metal::min(drawn.count, uint(field_rows_limit)));
    const auto beside = [&](const int index) -> float2 {
        const float laps = float(index >= count) - float(index < 0);
        const material_corner own = drawn.first[(index + count) % count];
        const auto facing = [&] {
            const float axis = index < 0 ? 0.0F : 0.5F * pitch;
            const int edge = index < 0 ? 0 : count - 1;
            const int inward = metal::clamp(index < 0 ? 1 : count - 2, 0, count - 1);
            const material_corner met = drawn.first[metal::abs(drawn.first[edge].place - axis) > straight * pitch ? edge : inward];
            return float2(2.0F * axis - met.place, met.height);
        };
        return laps != 0.0F && section.mirrored != 0U ? facing() : float2(own.place + laps * pitch, own.height);
    };
    const auto sprung = [&](const uint index) -> material_corner {
        const material_corner own = drawn.first[index];
        const float share = metal::min(safe_div(own.radius * strain, gauge), most);
        const float kept = 1.0F - 3.0F * share + 4.0F * share * share * share;
        const auto opened = [&]() -> material_corner {
            const float2 point(own.place, own.height);
            const float2 before = beside(int(index) - 1);
            const float2 after = beside(int(index) + 1);
            const auto turned = [&](const float2 run) { return bearing(kept * metal::precise::atan2(run.y, run.x)); };
            const float2 arriving = turned(point - before);
            const float2 leaving = turned(after - point);
            const float bend = wedge(arriving, leaving);
            const float2 met = 0.5F * (before + point) + arriving * safe_div(0.5F * wedge(after - before, leaving), bend);
            return metal::abs(bend) > straight ? material_corner{met.x, met.y, own.radius / kept} : own;
        };
        return share > 0.0F ? opened() : own;
    };
    return outlined(section.corners.count, sprung, section.mirrored != 0U, section.closed != 0U, across, 1.0F, pitch);
}

inline auto material_fasteners::driven(const Dual<2> down, const Dual<2> across, const float4 draw) const -> Dual<2> {
    const Dual<2> round = length(down, across);
    const float held = grip * radius;
    const float spin = math_tau * draw.z;
    const auto wrenched = [&] {
        const float sector = math_tau / float(sides);
        const float2 outward = bearing(sector * metal::rint((metal::precise::atan2(across.value, down.value) + spin) / sector) - spin);
        const Dual<2> flat = (down * outward.x + across * outward.y) * (1.0F / metal::cos(0.5F * sector));
        return held < radius ? mix(flat, round, smoothstep(held, 0.5F * (held + radius), round)) : flat;
    };
    const auto slotted = [&] {
        const float2 heading = bearing(spin);
        return outline_coverage(down * heading.x + across * heading.y, slot) * shape_coverage(round - held) * slot;
    };
    return head(sides > 2U && held > 0.0F ? wrenched() : round, radius).height - (slot > 0.0F ? slotted() : Dual<2>());
}

[[gnu::always_inline]] inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
    const auto rolled = [&] {
        const float2 sheet(sheet_length, sheet_width);
        const Periodic_sheet_coordinates run = sheet_coordinates(held.site, angle + M_PI_2_F, sheet, held.period);
        const auto side = [&](const float index) {
            return sheet.y * index + metal::clamp(tolerance * normal_quantile(unit_draws(run.key(float2(0.0F, index), Sheet_formation::profile, seed, 1U))).x, -0.25F * sheet.y, 0.25F * sheet.y);
        };
        const float place = run.guide.across.value;
        const float nearby = metal::floor(place / sheet.y);
        const float lane = nearby + float(place >= side(nearby + 1.0F)) - float(place < side(nearby));
        const float from = side(lane);
        const float course = metal::floor(run.guide.along.value * safe_div(1.0F, sheet.x));
        const Dual<2> across = (run.guide.across - from) * (sheet.y / (side(lane + 1.0F) - from));
        const Dual<2> down = run.guide.along - course * sheet.x;
        const uint4 words = run.key(float2(course, lane), Sheet_formation::profile, seed);
        const Section_sample formed = rib(across);

        const auto border = [](const Dual<2> inside, const float whole, const bool divided) {
            return divided && whole > 0.0F ? inside.value < 0.5F * whole ? inside : inside - whole : Dual<2>(INFINITY);
        };
        const auto lapped = [&](const Dual<2> inside, const float over) {
            return over > 0.0F && metal::isfinite(inside.value) ? shape_coverage(-inside) * shape_coverage(inside - over, over) * gauge : Dual<2>(0.0F);
        };
        const auto standing = [](const Dual<2> inside, const float open) { return open > 0.0F && metal::isfinite(inside.value) ? shape_coverage(0.5F * open - abs(inside)) : Dual<2>(1.0F); };
        const Dual<2> end = border(down, sheet.x, end_lap + gap[0] > 0.0F);
        const Dual<2> edge = border(across, sheet.y, side_lap + gap[1] > 0.0F);
        const Dual<2> present = standing(end, gap[0]) * standing(edge, gap[1]);
        const auto cut_edge = [&](const Dual<2> inside, const float open) { return open > 0.0F ? 0.5F * open - abs(inside) : inside.value > 0.0F ? -inside : Dual<2>(-INFINITY); };
        const auto touching = [&](const Dual<2> inside, const float over) { return over > 0.0F ? metal::abs(inside.value) + (inside.value > 0.0F ? gauge : 0.0F) : INFINITY; };

        const auto buckled = [&] {
            const float wave = 2.0F * formed.flat * buckle;
            const uint own = pcg(uint3(words.x, formed.piece, as_type<uint>(int(metal::floor(across.value / pitch))))).x;
            const float4 draw = unit_draws(own);
            const Dual<2> share = across.mapped(formed.place, 1.0F / formed.flat);
            const Dual<2> loose = share * (1.0F - share) * 4.0F;
            const Dual<2> turns = down / wave + draw.x + undulating(run.guide, 4.0F * wave, 1.0F, branch(own, 1U)) * (0.3F * noise_reach);
            const Dual<2> freed = fasteners.spacing > 0.0F ? 0.65F + 0.35F * cospi(down * (2.0F / fasteners.spacing)) : Dual<2>(1.0F);
            const float seen = frequency_clamp(2.0F * metal::length(turns.slope));
            return cospi(turns * 2.0F) * freed * (loose * loose) * (canning * formed.flat * (0.5F + draw.y) * seen);
        };
        const Dual<2> canned = canning * buckle * formed.flat > 0.0F ? buckled() : Dual<2>(0.0F);

        const float ribs = metal::max(fasteners.stride, 1.0F);
        const float2 fixing(metal::floor(down.value * safe_div(1.0F, fasteners.spacing)), metal::rint((across.value / pitch - fasteners.place) / ribs));
        const uint4 own = pcg(uint4(as_type<uint2>(int2(fixing)), words.x, uint(Sheet_formation::fastener)));
        const float4 stray = unit_draws(own);
        const float2 strayed = float2((fixing.x + 0.5F) * fasteners.spacing, (fixing.y * ribs + fasteners.place) * pitch) + fasteners.wander * normal_quantile(stray).xy;
        const bool fastened = fasteners.radius > 0.0F;
        const Dual<2> radius = fastened ? length(down - strayed.x, across - strayed.y) : Dual<2>(INFINITY);
        const bool fixed = radius.value < fasteners.radius;
        const Dual<2> head = fastened ? fasteners.driven(down - strayed.x, across - strayed.y, stray) : Dual<2>(0.0F);

        const Surface_location stock =
            Surface_location::of(Dual_vector<3, 2>{{{down + coil * unit_draws(words).x, across.mapped(formed.girth, formed.stretch), held.stock.along(float3(0.0F, 0.0F, 1.0F))}}});
        const auto surface = with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * present.value);
        const float2 from_middle = 0.5F * float2(sheet.x, -sheet.y);
        const metal::float2x2 onto = run.lattice.laid;
        const float2 center = onto * run.lattice.homed((float2(course, lane) + 0.5F) * sheet);
        const Surface_unit unit{
            .own = {words.x, words.y},
            .within = Surface_location::of(Dual_vector<3, 2>{{{down - from_middle.x, -across - from_middle.y, held.site.along(float3(0.0F, 0.0F, 1.0F))}}}),
            .half_extent = float3(metal::select(0.5F * (sheet - float2(gap)), float2(INFINITY), sheet <= 0.0F), 0.5F * gauge),
            .center = float3(center.x, -center.y, 0.0F),
            .along = float3(safe_normalize(onto[0] * float2(1.0F, -1.0F)), 0.0F),
            .period = run.lattice.period,
            .address = int3(int(course), int(lane), 0),
            .course = onto[1] * float2(sheet.y, -sheet.y),
            .layers = 1.0F + float(end.value > 0.0F && end.value < end_lap) + float(edge.value > 0.0F && edge.value < side_lap)
        };
        return held.raised(formed.height + head + lapped(end, end_lap) + lapped(edge, side_lap) + canned)
            .with<&Surface_state::surface,
                &Surface_state::stock,
                &Surface_state::period,
                &Surface_state::edge,
                &Surface_state::contact,
                &Surface_state::unit,
                &Surface_state::element,
                &Surface_state::constituent>(surface,
                stock,
                Pattern_period{},
                max(held.edge, max(max(cut_edge(end, gap[0]), cut_edge(edge, gap[1])), -abs(radius - fasteners.radius))),
                metal::min(held.contact, metal::min3(touching(end, end_lap), touching(edge, side_lap), fastened ? metal::abs(radius.value - fasteners.radius) : INFINITY)),
                unit,
                fixed ? own.x : words.x,
                held.constituent + uint(fixed));
    };
    return pitch > 0.0F && sheet_width > 0.0F ? rolled() : held;
}

// --- [STAMPING]

inline auto material_stamping::spacings() const -> metal::array<Pattern_steps, 1> { return {{rows.steps(2.0F)}}; }

[[gnu::always_inline]] inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    struct Stamped {
        Dual<2> outside;
        uint key;
    };

    const bool repeated = metal::min3(extent[1], rows.spacing[0], rows.spacing[1]) > 0.0F;
    const auto stamped = [&] {
        const Surface_location at = finished != 0U ? held.site : held.stock;
        const Fixing_rows laid = rows.on(at, held.period, held.object, 2.0F);
        const float2 step = laid.pitch;
        const float members = float(Steps<material_most_bars>(metal::max(bars, 1U)).count);

        const float half_width = 0.5F * extent[1];
        const float drawn = metal::max(0.5F * extent[0] - half_width, 0.0F);
        const float radius = sides < 3U ? half_width : metal::min(corner, half_width);
        const float core = half_width - radius;
        const float sector = math_tau / float(metal::max(sides, 3U));
        const float half_side = core * metal::tan(0.5F * sector);
        const auto contour = [&](const Dual<2> x, const Dual<2> y) -> Dual<2> {
            const Dual<2> reached = x * (1.0F / (half_width + drawn));
            const Dual<2> along = max(abs(x) - drawn, 0.0F);
            const Dual<2> up = y + reached * reached * metal::copysign(taper * half_width, y.value);
            const float2 normal = bearing(sector * metal::rint(metal::precise::atan2(along.value, -up.value) / sector));
            const Dual<2> beyond = along * normal.y - up * normal.x - core;
            const Dual<2> beside = abs(along * normal.x + up * normal.y) - half_side;
            return (beside.value > 0.0F ? length(beyond, beside) : beyond) - radius;
        };
        const float around = 2.0F * math_tau / sector * half_side;
        const float area = 0.5F * core * around + radius * (around + M_PI_F * radius) + 4.0F * half_width * drawn - 4.0F * taper * half_width * (half_width + drawn) / 3.0F;
        const float2 measure = float2(metal::max(area, 0.0F), around + math_tau * radius + 4.0F * drawn) * safe_div(members, step.x * step.y);

        const Stamped figure = outline.field != 0U ? Stamped{outline(at), branch(rows.seed, 2U)} : Stamped{Dual<2>(INFINITY), 0U};
        const auto lined = [&] {
            return laid.near(figure, [&](const Stamped before, const Fixing shape) {
                const float2 heading = bearing(turn + metal::dot(float2(alternate), shape.number));
                const Dual<2> beside = shape.across * heading.x - shape.along * heading.y;
                const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + 0.5F * (members - 1.0F)), 0.0F, members - 1.0F);
                const Dual<2> outside = contour(shape.along * heading.x + shape.across * heading.y, beside - (bar - 0.5F * (members - 1.0F)) * gap);
                return outside.value < before.outside.value ? Stamped{outside, branch(shape.key.x, uint(bar))} : before;
            });
        };
        const Stamped whole = repeated ? lined() : figure;
        const Dual<2> strayed = raggedness > 0.0F ? rough(at, 2.0F * raggedness, brownian, branch(rows.seed, 3U)) * raggedness : Dual<2>();
        const Stamped nearest{whole.outside + strayed, whole.key};
        const float visible = repeated ? frequency_clamp(2.0F * at.footprint() / metal::min(step.x, step.y)) : 1.0F;
        const Dual<2> formed = section(nearest.outside, gauge).height * visible;
        const float2 draw = unit_draws(nearest.key, 1U).xy;
        const auto sunken = [&] {
            const Dual<2> given = crumple > 0.0F ? shape_coverage(-undulation(at, float3(crumple), nearest.key), farthest_deviation) : Dual<2>(draw.y);
            return formed - formed * abs(formed) * given * (slump / gauge);
        };
        const Dual<2> pressed = slump > 0.0F && draw.x < failing ? sunken() : formed;

        const auto trodden = [&] { return (gauge - saturate(undulating({laid.place[0], laid.place[1], false}, traffic, 1.0F, branch(rows.seed, 1U)) * (0.5F * noise_reach) + 0.5F) * worn) * visible; };
        const Dual<2> crest = worn * traffic > 0.0F ? trodden() : Dual<2>(INFINITY);
        const float rubbed = metal::saturate(safe_div(pressed.value - crest.value, worn));
        const bool inside = nearest.outside.value < 0.0F;
        const float cut = open * metal::mix(metal::min(measure.x, 1.0F), shape_coverage(nearest.outside).value, visible);
        return held.raised(min(pressed, crest) + at.hidden(gauge * section.energy() * measure.y, visible))
            .with<&Surface_state::surface, &Surface_state::recess, &Surface_state::edge, &Surface_state::element, &Surface_state::wear>(
                with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - cut)),
                held.recess - min(pressed, crest),
                open > 0.0F ? max(held.edge, -nearest.outside) : held.edge,
                open < 1.0F && inside ? nearest.key : held.element,
                metal::max(held.wear, rubbed));
    };
    return gauge > 0.0F && (repeated || outline.field != 0U) ? stamped() : held;
}

// --- [MESHES]

inline auto material_mesh::spacings() const -> metal::array<Pattern_steps, 1> { return {{strands.step()}}; }

[[gnu::always_inline]] inline auto material_mesh::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&] {
        const Interlacing_sample seen = strands(held.stock, held.period);
        const float cut = coil * unit_draws(seen.key).x;
        const Strand_guide run = seen.run;
        const bool met = seen.key != 0U;
        const auto wound = [&] { return Surface_location::of(Dual_vector<3, 2>{{{run.along + cut, run.across, Dual<2>(held.stock.point.z)}}}); };
        const auto surface = with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * seen.area.value);
        return held.raised(seen.height)
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock, &Surface_state::element, &Surface_state::part, &Surface_state::contact, &Surface_state::local_visibility>(
                surface,
                max(held.edge, seen.edge),
                met && coil > 0.0F ? wound() : held.stock,
                met ? seen.key : held.element,
                met ? seen.way : held.part,
                metal::min(held.contact, seen.contact),
                held.local_visibility * seen.visibility);
    };
    return strands.ways.count > 0U ? meshed() : held;
}

// --- [WELDS]

inline auto material_weld::spacings() const -> metal::array<Pattern_steps, 1> { return {{sheet_steps(angle, float2(0.0F, spacing))}}; }

[[gnu::always_inline]] inline auto material_weld::operator()(const Surface_state held) const -> Surface_state {
    const auto joined = [&] {
        const Periodic_sheet_coordinates run = sheet_coordinates(held.site, angle, float2(0.0F, spacing), held.period);
        const Dual<2> place = run.guide.across - origin;
        const float line = metal::rint(place.value * safe_div(1.0F, spacing));
        const uint key = run.key(float2(0.0F, line), Sheet_formation::weld, seed).x;
        const auto drift = [&](const uint stream, const float over) {
            return over > 0.0F ? undulating({Dual<2>(0.5F * over), run.guide.along, false}, over, 1.0F, branch(key, stream)) * noise_reach : Dual<2>(0.0F);
        };
        const Dual<2> swings = run.guide.along * safe_div(2.0F, beat) + drift(6U, 4.0F * beat) * (0.3F * hand);
        const Dual<2> swung = weave * beat > 0.0F ? cospi(swings) * (weave * frequency_clamp(metal::length(swings.slope))) : Dual<2>(0.0F);
        const Dual<2> swollen = exp(drift(1U, reach) * swelling);
        const Dual<2> across = (place - line * spacing - drift(2U, reach) * wander - swung) / swollen;
        const Dual<2> toe = abs(across) - 0.5F * width;

        const Dual<2> middle = across * (2.0F / width);
        const Dual<2> since = (run.guide.along - stop * metal::rint(run.guide.along.value * safe_div(1.0F, stop))) * (2.0F / width);
        const Dual<2> crater = stop > 0.0F ? min(middle * middle + since * since, 1.0F) : Dual<2>(1.0F);
        const Dual<2> trailing = run.guide.along + middle * middle * (0.5F * bow * width) + drift(3U, math_tau * pitch) * (0.3F * hand * pitch);
        const float strength = 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value * safe_div(1.0F, pitch))), 0), key)).x;
        const Dual<2> body = crown(across, width).height;
        const float bite = metal::saturate(0.5F * drift(4U, reach).value + 0.5F);
        const Dual<2> poured = (body * (body.value < 0.0F ? bite : 1.0F) + ripple(trailing, pitch, pitch).height * max(1.0F - middle * middle, 0.0F) * strength) * crater;
        const Dual<2> added = poured.value > 0.0F ? max(poured + held.recess, 0.0F) : poured;

        const float2 crosswise = metal::transpose(run.lattice.stated)[1];
        const auto crowded = [&](const Surface_location at) -> Dual<2> {
            const Dual<2> beside = plane_axis(at, crosswise) - origin;
            const Dual<2> from = abs(beside - spacing * metal::rint(beside.value * safe_div(1.0F, spacing))) - 0.5F * width;
            return exp(max(from, 0.0F) * (-1.0F / thrown));
        };
        const Impression drops = spatter.active() ? spatter.landed(held.site, 0.0F, crowded, 1.0F) : Impression{};
        const float bright = metal::exp(-safe_div(across.value * across.value, shield * shield, INFINITY));
        const float outside = metal::max(toe.value, 0.0F) / swollen.value;
        const auto heated = [&](const Surface_state plain) {
            const material_heat arc = with<&material_heat::origin>(tint.heat, plane_axis(held.site, bearing(tint.heat.direction)).value - outside + tint.heat.origin);
            const material_tarnish film = with<&material_tarnish::thickness>(tint.film, tint.film.thickness * (1.0F - bright));
            return with<&material_heat_tint::heat, &material_heat_tint::film>(tint, arc, film).over(plain, 0.0F);
        };
        const bool dropped = drops.pressed.value > 0.5F && drops.rise.value > metal::max(added.value, 0.0F);
        const bool fused = toe.value < 0.0F && added.value > 0.0F;
        const auto filled = with<&metal_surface_properties::opacity>(held.surface, metal::max(held.surface.opacity, shape_coverage(toe).value));
        return heated(held.with<&Surface_state::surface>(filled))
            .raised(drops.rise.value > metal::max(added.value, 0.0F) ? drops.rise : added)
            .with<&Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(max(held.edge, -abs(toe)),
                dropped ? branch(key, 5U)
                : fused ? key
                        : held.element,
                held.constituent + uint(fused || dropped));
    };
    return width > 0.0F ? joined() : held;
}

#endif
