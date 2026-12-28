#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/section.h"
#include "graphics/shading/primitives.h"
#include "heat.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_sides = 12, material_most_bars = 16 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_fasteners {
    material_section head MEANING("Section of the head, its washer and the sheet it dishes from the middle out, over the radius");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Radius of the washer, 0 for a sheet held by hidden clips") USUAL(0.005F, 0.015F);
    float spacing PARAMETER(parameter_unit_meter, 0.01F, 10.0F, "Distance between supports along the ribs") USUAL(0.6F, 1.8F);
    float stride PARAMETER(parameter_unit_one, 1.0F, 64.0F, "Ribs from one fastener to the next");
    float place PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Place of a fastener between the start of a rib and the next");
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a fastener from its line") USUAL(0.001F, 0.008F);
} material_fasteners;

typedef struct ROLE(finish, 1.0F) material_profile {
    material_section section MEANING("Section of one rib in meters");
    material_fasteners fasteners;
    float sheet_length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length a sheet covers along its ribs, 0 for one without end laps") USUAL(1.0F, 12.0F);
    float sheet_width PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width a sheet covers, 0 for no sheet") USUAL(0.3F, 1.2F);
    float end_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the end of a sheet") USUAL(0.0F, 0.3F);
    float side_lap PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Overlap at the side of a sheet, 0 for a side folded into a seam") USUAL(0.0F, 0.1F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one rib to the next, 0 leaving the sheet flat") USUAL(0.02F, 0.6F);
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, the step at a lap") USUAL(0.0004F, 0.0015F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the ribs from upright");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of a side of a sheet from its place") USUAL(0.0F, 0.003F);
    float canning PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Rise of a buckle over the width of the flat it stands in") USUAL(0.0F, 0.01F);
    float buckle PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Length of a buckle over twice that width, 0 for none") USUAL(0.5F, 2.0F);
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the coil sheets are cut from") USUAL(0.0F, 10.0F);
    uint32_t seed MEANING("Draw of the sheets");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_profile;

typedef struct ROLE(finish, 0.2F) material_stamping {
    material_section section MEANING("Section across an outline, outside at its right, over the gauge");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size that section is formed at: height of a lug or thickness of the sheet cut through, 0 for a plain sheet") USUAL(0.0005F, 0.006F);
    packed_float2 pitch PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance between shapes along a row and between rows") USUAL(0.002F, 0.06F);
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of a shape") USUAL(0.001F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of its corners");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width lost toward the ends, 0 keeping the sides straight and 1 drawing both ends to a point");
    float stagger PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Shift of each row over the one before, in shapes");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the rows");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of a shape against its row");
    packed_float2 alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each shape over the one before in its row, and of each row over the one before");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float tolerance PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of a shape from its place") USUAL(0.0F, 0.0002F);
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    float traffic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between a path walked and one left alone, 0 for none") USUAL(0.2F, 2.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of a shape before its corners are rounded, fewer than 3 for a round or a slot");
    uint32_t bars PARAMETER(parameter_unit_one, 0, material_most_bars, "Bars side by side in one group, up to 1 for shapes that stand alone");
    uint32_t seed MEANING("Draw of the shapes");
#ifdef __METAL_VERSION__
    auto shapes() const -> float2;
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_stamping;

typedef struct ROLE(substance, 0.1F) material_mesh {
    material_interlacing strands MEANING("Wires, bars or bonds of the mesh and the order they cross in");
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire strands are cut from, 0 for strands of one sheet") USUAL(0.0F, 10.0F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_mesh;

typedef struct material_spatter {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area under drops beside the bead, 0 for none") USUAL(0.0F, 0.02F);
    float size PARAMETER(parameter_unit_meter, 0.00001F, 0.1F, "Diameter of the largest drop") USUAL(0.0005F, 0.004F);
    float least PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Smallest drop over the largest");
    float height PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Height of a drop over its radius, 1 for half a ball");
    float reach PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which drops thin out by 2.72") USUAL(0.01F, 0.05F);
} material_spatter;

typedef struct ROLE(finish, 0.1F) material_weld {
    material_section crown MEANING("Section across the bead over its width, dipping beside it where the toes are undercut");
    material_section ripple MEANING("Section of one ripple along the bead over the distance between ripples");
    material_heat_tint tint MEANING("Color the arc left beside the bead, its heat starting to fall from the toe");
    material_spatter spatter;
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width of the bead, 0 for no weld") USUAL(0.002F, 0.02F);
    float shield PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width the gas kept bright, 0 for none") USUAL(0.0F, 0.01F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between beads, 0 for one") USUAL(0.0F, 3.0F);
    float origin PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Distance of the first bead from the origin");
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of travel");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean distance between ripples, 0 for a smooth bead") USUAL(0.0005F, 0.005F);
    float hand PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the hand in the spacing and height of ripples, 0 for a machine");
    float bow PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Distance the sides of a ripple trail its middle over half the width") USUAL(0.4F, 1.2F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest the bead strays from its line") USUAL(0.0F, 0.002F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Spread of the logarithm of the width") USUAL(0.0F, 0.4F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which the bead strays and swells, 0 for one that runs true") USUAL(0.02F, 0.3F);
    float stop PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length laid before the arc breaks off and leaves a crater, 0 for a bead without a stop") USUAL(0.05F, 0.4F);
    uint32_t seed MEANING("Draw of the beads");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 1>;
#endif
    STAGE
} material_weld;

#ifdef __METAL_VERSION__

#include "finishes.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/repeats.h"

enum class Sheet_formation : uint { profile, stamp, fastener, weld };

struct Periodic_sheet_coordinates {
    Strand_guide guide;
    Repeating_lattice lattice;
    float2 multiple;
    bool upright;

    auto key(const float2 cell, const Sheet_formation formation, const uint field, const uint stream = 0U) const -> uint4 {
        const float2 whole = metal::floor(cell / multiple);
        const int2 closed = upright ? lattice.wrapped(int2(int(whole.y), 0)).yx : lattice.wrapped(int2(whole));
        return pcg(uint4(as_type<uint2>(closed * int2(multiple) + int2(cell - whole * multiple)), field, 4U * stream + uint(formation)));
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PERIODIC_COORDINATES]

static inline auto sheet_steps(const float angle, const float2 cell) -> Pattern_steps {
    const bool upright = cell.x <= 0.0F;
    return {upright ? float2(0.0F, cell.y) : float2(cell.x, 0.0F), upright ? float2(0.0F) : float2(0.0F, cell.y), angle};
}

static inline auto sheet_coordinates(const Surface_location at, const float angle, const float2 module, const Pattern_period period, const float2 multiple = float2(1.0F))
    -> Periodic_sheet_coordinates {
    const Repeating_lattice lattice = repeating(sheet_steps(angle, module * multiple), period);
    const metal::float2x2 axes = metal::transpose(lattice.stated);
    return {{plane_axis(at, axes[0]), plane_axis(at, axes[1]), false}, lattice, multiple, module.x <= 0.0F};
}

// --- [PROFILES]

inline auto material_profile::spacings() const -> metal::array<Pattern_steps, 1> { return {{sheet_steps(angle + M_PI_2_F, float2(sheet_length, sheet_width))}}; }

inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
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
        const Section_sample rib = section(across, 1.0F, pitch);

        const auto border = [](const Dual<2> inside, const float whole, const float over) { return over * whole > 0.0F ? inside.value < 0.5F * whole ? inside : inside - whole : Dual<2>(INFINITY); };
        const auto lapped = [&](const Dual<2> inside, const float over) {
            return metal::isfinite(inside.value) ? shape_coverage(-inside) * shape_coverage(inside - over, over) * gauge : Dual<2>(0.0F);
        };
        const Dual<2> end = border(down, sheet.x, end_lap);
        const Dual<2> edge = border(across, sheet.y, side_lap);

        const auto buckled = [&] {
            const Dual<2> share = across.mapped(rib.place, 1.0F / rib.flat);
            const Dual<2> loose = share * (1.0F - share) * 4.0F;
            return undulating(run.guide, 2.0F * rib.flat, buckle, branch(words.x, 1U)) * (loose * loose) * (canning * rib.flat);
        };
        const Dual<2> canned = canning * buckle * rib.flat > 0.0F ? buckled() : Dual<2>(0.0F);

        const float ribs = metal::max(fasteners.stride, 1.0F);
        const float2 fixing(metal::floor(down.value * safe_div(1.0F, fasteners.spacing)), metal::rint((across.value / pitch - fasteners.place) / ribs));
        const uint4 own = pcg(uint4(as_type<uint2>(int2(fixing)), words.x, uint(Sheet_formation::fastener)));
        const float2 strayed = float2((fixing.x + 0.5F) * fasteners.spacing, (fixing.y * ribs + fasteners.place) * pitch) + fasteners.wander * normal_quantile(unit_draws(own)).xy;
        const Dual<2> radius = fasteners.radius > 0.0F ? length(down - strayed.x, across - strayed.y) : Dual<2>(INFINITY);
        const bool fixed = radius.value < fasteners.radius;

        const auto unrolled = [&](const uint axis, const float depth) { return float3(down.slope[axis], across.slope[axis] * rib.stretch, depth); };
        const Surface_location stock{float3(down.value + coil * unit_draws(words).x, rib.girth, held.stock.point.z), unrolled(0U, held.stock.dx.z), unrolled(1U, held.stock.dy.z)};
        return held.raised(rib.height + fasteners.head(radius, fasteners.radius).height + lapped(end, end_lap) + lapped(edge, side_lap) + canned)
            .with<&Surface_state::stock, &Surface_state::period, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(
                stock, float2(0.0F), max(held.edge, max(max(-abs(end), -abs(edge)), -abs(radius - fasteners.radius))), fixed ? own.x : words.x, held.constituent + uint(fixed));
    };
    return pitch > 0.0F && sheet_width > 0.0F ? rolled() : held;
}

// --- [STAMPING]

inline auto material_stamping::shapes() const -> float2 {
    const float rows = metal::max(metal::rint(safe_div(1.0F, stagger)), 1.0F);
    return float2(2.0F, rows * (1.0F + metal::fmod(rows, 2.0F)));
}

inline auto material_stamping::spacings() const -> metal::array<Pattern_steps, 1> { return {{sheet_steps(angle, float2(pitch) * shapes())}}; }

inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    struct Stamped {
        Dual<2> outside;
        uint key;
    };

    const auto stamped = [&] {
        const float2 step(pitch);
        const Periodic_sheet_coordinates run = sheet_coordinates(held.stock, angle, step, held.period, shapes());
        const float across = metal::floor(run.guide.across.value / step.y);
        const float members = float(Steps<material_most_bars>(metal::max(bars, 1U)).count);

        const float half_width = 0.5F * extent[1];
        const float drawn = metal::max(0.5F * extent[0] - half_width, 0.0F);
        const float radius = sides < 3U ? half_width : metal::min(corner, half_width);
        const float core = half_width - radius;
        const float sector = math_tau / float(metal::max(sides, 3U));
        const float half_side = core * metal::tan(0.5F * sector);
        const auto outline = [&](const Dual<2> x, const Dual<2> y) -> Dual<2> {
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
        const float2 measure = float2(metal::max(area, 0.0F), around + math_tau * radius + 4.0F * drawn) * (members / (step.x * step.y));

        const Stamped nearest = fold(Steps<4>(), Stamped{Dual<2>(INFINITY), 0U}, [&](const uint index, const Stamped before) {
            const float row = across + float(index >> 1U);
            const float shift = metal::fract(stagger * row);
            const float column = metal::floor(run.guide.along.value / step.x - shift) + float(index & 1U);
            const uint4 words = run.key(float2(column, row), Sheet_formation::stamp, seed);
            const float2 strayed = float2(column + shift, row) * step + tolerance * normal_quantile(unit_draws(words)).xy;
            const Dual<2> u = run.guide.along - strayed.x;
            const Dual<2> v = run.guide.across - strayed.y;
            const float2 heading = bearing(turn + metal::dot(float2(alternate), float2(column, row)));
            const Dual<2> beside = v * heading.x - u * heading.y;
            const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + 0.5F * (members - 1.0F)), 0.0F, members - 1.0F);
            const Dual<2> outside = outline(u * heading.x + v * heading.y, beside - (bar - 0.5F * (members - 1.0F)) * gap);
            return outside.value < before.outside.value ? Stamped{outside, branch(words.x, uint(bar))} : before;
        });
        const Section_sample rim = section(nearest.outside, gauge);
        const float visible = frequency_clamp(2.0F * held.stock.footprint() / metal::min(step.x, step.y));
        const Dual<2> pressed = rim.height * visible;

        const auto trodden = [&] { return (gauge - saturate(undulating(run.guide, traffic, 1.0F, branch(seed, 1U)) * (0.5F / noise_deviation) + 0.5F) * worn) * visible; };
        const Dual<2> crest = worn * traffic > 0.0F ? trodden() : Dual<2>(INFINITY);
        const float rubbed = metal::saturate(safe_div(pressed.value - crest.value, worn));
        const bool inside = nearest.outside.value < 0.0F;
        const float cut = open * metal::mix(metal::min(measure.x, 1.0F), shape_coverage(nearest.outside).value, visible);
        return held.raised(min(pressed, crest) + held.stock.hidden(rim.power * measure.y, visible))
            .with<&Surface_state::surface, &Surface_state::recess, &Surface_state::edge, &Surface_state::element, &Surface_state::wear>(
                with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - cut)),
                held.recess - min(pressed, crest),
                open > 0.0F ? max(held.edge, -nearest.outside) : held.edge,
                open < 1.0F && inside ? nearest.key : held.element,
                metal::max(held.wear, rubbed));
    };
    return gauge > 0.0F && metal::min3(extent[1], pitch[0], pitch[1]) > 0.0F ? stamped() : held;
}

// --- [MESHES]

inline auto material_mesh::spacings() const -> metal::array<Pattern_steps, 1> { return {{strands.step()}}; }

inline auto material_mesh::operator()(const Surface_state held) const -> Surface_state {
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

inline auto material_weld::operator()(const Surface_state held) const -> Surface_state {
    struct Drop {
        Dual<2> rise;
        uint key;
    };

    const auto joined = [&] {
        const Periodic_sheet_coordinates run = sheet_coordinates(held.site, angle, float2(0.0F, spacing), held.period);
        const Dual<2> place = run.guide.across - origin;
        const float line = metal::rint(place.value * safe_div(1.0F, spacing));
        const uint key = run.key(float2(0.0F, line), Sheet_formation::weld, seed).x;
        const auto drift = [&](const uint stream, const float over) {
            return over > 0.0F ? undulating({Dual<2>(0.5F * over), run.guide.along, false}, over, 1.0F, branch(key, stream)) : Dual<2>(0.0F);
        };
        const Dual<2> swollen = exp(drift(1U, reach) * swelling);
        const Dual<2> across = (place - line * spacing - drift(2U, reach) * wander) / swollen;
        const Dual<2> toe = abs(across) - 0.5F * width;

        const Dual<2> middle = across * (2.0F / width);
        const Dual<2> since = (run.guide.along - stop * metal::rint(run.guide.along.value * safe_div(1.0F, stop))) * (2.0F / width);
        const Dual<2> crater = stop > 0.0F ? min(middle * middle + since * since, 1.0F) : Dual<2>(1.0F);
        const Dual<2> trailing = run.guide.along + middle * middle * (0.5F * bow * width) + drift(3U, math_tau * pitch) * (hand * pitch);
        const float strength = 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value * safe_div(1.0F, pitch))), 0), key)).x;
        const Dual<2> body = crown(across, width).height;
        const float bite = metal::saturate(drift(4U, reach).value * (0.5F / noise_deviation) + 0.5F);
        const Dual<2> poured = (body * (body.value < 0.0F ? bite : 1.0F) + ripple(trailing, pitch, pitch).height * max(1.0F - middle * middle, 0.0F) * strength) * crater;
        const Dual<2> added = poured.value > 0.0F ? max(poured + held.recess, 0.0F) : poured;

        const float2 heading = bearing(angle);
        const Drop drops = boolean_fold<2>(
            Boolean_model{.share = spatter.share, .size = spatter.size, .least = spatter.least},
            held.site,
            branch(key, 5U),
            Drop{Dual<2>(0.0F), key},
            [&](const Drop before, const Boolean_element<2> drop) {
                const float beside = metal::max(metal::abs(across.value - wedge(heading, drop.local.value()) * drop.radius) - 0.5F * width, 0.0F);
                const float ball = 0.5F * safe_div(1.0F + spatter.height * spatter.height, spatter.height);
                const auto beaded = [&] { return (sqrt(max(ball * ball - dot(drop.local, drop.local), 0.0F)) - (ball - spatter.height)) * drop.radius; };
                const Dual<2> rise = drop.draw.z < metal::exp(-safe_div(beside, spatter.reach, INFINITY)) ? beaded() : Dual<2>(0.0F);
                return rise.value > before.rise.value ? Drop{rise, drop.words.x} : before;
            },
            [](const Drop before, const Drop drawn, const Boolean_level sieve) { return drawn.rise.value * sieve.seen > before.rise.value ? Drop{drawn.rise * sieve.seen, drawn.key} : before; });

        const float bright = metal::exp(-safe_div(across.value * across.value, shield * shield, INFINITY));
        const float outside = metal::max(toe.value, 0.0F) / swollen.value;
        const auto heated = [&](const Surface_state plain) {
            const material_heat arc = with<&material_heat::origin>(tint.heat, plane_axis(held.site, bearing(tint.heat.direction)).value - outside + tint.heat.origin);
            const material_tarnish film = with<&material_tarnish::thickness>(tint.film, tint.film.thickness * (1.0F - bright));
            return with<&material_heat_tint::heat, &material_heat_tint::film>(tint, arc, film).over(plain, 0.0F);
        };
        const bool dropped = drops.rise.value > metal::max(added.value, 0.0F);
        const bool fused = toe.value < 0.0F && added.value > 0.0F;
        const auto filled = with<&metal_surface_properties::opacity>(held.surface, metal::max(held.surface.opacity, shape_coverage(toe).value));
        return heated(held.with<&Surface_state::surface>(filled))
            .raised(dropped ? drops.rise : added)
            .with<&Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(max(held.edge, -abs(toe)),
                dropped ? drops.key
                : fused ? key
                        : held.element,
                held.constituent + uint(fused || dropped));
    };
    return width > 0.0F ? joined() : held;
}

#endif
