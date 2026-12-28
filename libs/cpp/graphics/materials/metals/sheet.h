#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/interlacing.h"
#include "graphics/materials/structure/section.h"
#include "graphics/shading/primitives.h"
#include "heat.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_sides = 12, material_most_bars = 16, material_most_facets = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_stamping_ground : uint32_t {
    material_stamping_ground_stock MEANING("The stock, as a coil is punched before it is bent"),
    material_stamping_ground_unit MEANING("Each unit of the finished face, set out from its middle, or the whole face where none is laid"),
    material_stamping_ground_wall MEANING("The whole finished face, as screws follow purlins and ribs across sheets laid in line")
} material_stamping_ground;

typedef struct ROLE(finish, 1.0F) SUBJECT(form) material_profile {
    material_section section MEANING("Section of one rib in meters, drawn from one side of a sheet to the other");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from one rib to the next, 0 leaving the sheet flat") USUAL(0.02F, 0.6F);
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the sheet, by which its bends spring back") USUAL(0.0004F, 0.0015F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the ribs from the length of the sheet they are bent in, or from upright where none is laid");
    float strain PARAMETER(parameter_unit_one, 0.0F, 0.02F, "Strain at which the metal yields, by which every bend springs back from the section drawn, 0 for a section measured on the finished sheet")
        USUAL(0.0F, 0.004F);
    float canning PARAMETER(parameter_unit_one, 0.0F, 0.05F, "Rise of a buckle over the width of the flat it stands in, least where a support holds the sheet") USUAL(0.0F, 0.01F);
    float buckle PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Length of a buckle over twice that width, 0 for none") USUAL(0.5F, 2.0F);
    float support PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the supports along the ribs, the first half of it from an end, 0 for none") USUAL(0.4F, 1.8F);
    uint32_t seed SEED("Draw of the buckles");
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
    float spin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a shape is turned beyond that by chance, in full turns, as a driven head stops where it will");
    packed_float2 alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each shape over the one before in its row, and of each row over the one before");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of an edge from its line, as cut yarns end where they please") USUAL(0.0F, 0.0003F);
    float failing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shapes that wore or collapsed");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its height one of those lost at its crown, 0 for none");
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    float traffic PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between a path walked and one left alone, 0 for none") USUAL(0.2F, 2.0F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of a shape before its corners are rounded, fewer than 3 for a round or a slot");
    uint32_t bars PARAMETER(parameter_unit_one, 0, material_most_bars, "Bars side by side in one group, up to 1 for shapes that stand alone");
    uint32_t facets PARAMETER(parameter_unit_one, 0, material_most_facets, "Most flats a collapsed one creases into around a peak that sank to one side, as film does, 0 where each sank whole");
    uint32_t attached PARAMETER(parameter_unit_one, 0, 1, "1 for pieces set on the sheet, as rivets and screws, which hold dirt and rust around them, 0 for shapes of the sheet itself");
    material_stamping_ground ground MEANING("What the rows are laid out on");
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
    material_alloy filler MEANING("Metal of the bead and its drops, as solder or bronze, that of the plate where none is stated");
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

#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROFILES]

inline auto material_profile::spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(float2(0.0F, pitch), angle + M_PI_2_F)}}; }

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

[[gnu::always_inline]] inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
    const auto rolled = [&] {
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const bool laid = present(half_extent);
        const float turn = laid ? angle : angle + M_PI_2_F;
        const Repeating_guide ribs = straight_guide(held.stock, turn, float2(0.0F, pitch), laid ? Pattern_period() : held.period);
        const auto cornered = [&] {
            const metal::float2x2 axes = metal::transpose(rotation(turn));
            const metal::float2x2 reach(metal::abs(axes[0]), metal::abs(axes[1]));
            return axes * (held.stock.point.xy - held.unit.within.point.xy * float2(1.0F, -1.0F)) - reach * half_extent;
        };
        const float2 corner = laid ? cornered() : float2(0.0F);
        const Dual<2> down = ribs.path.along - corner.x;
        const Dual<2> across = (ribs.path.across - corner.y) * (pitch / ribs.step.y);
        const Section_sample formed = rib(across);

        const auto buckled = [&] {
            const float wave = 2.0F * formed.flat * buckle;
            const uint own = pcg(uint3(branch(seed, held.unit.own.element), formed.piece, as_type<uint>(ribs.row(metal::floor(across.value / pitch))))).x;
            const float4 draw = unit_draws(own);
            const Dual<2> share = across.mapped(formed.place, 1.0F / formed.flat);
            const Dual<2> loose = share * (1.0F - share) * 4.0F;
            const Dual<2> turns = down / wave + draw.x + undulating(ribs.path, 4.0F * wave, 1.0F, branch(own, 1U)) * (0.3F * noise_reach);
            const Dual<2> freed = support > 0.0F ? 0.65F + 0.35F * cospi(down * (2.0F / support)) : Dual<2>(1.0F);
            const float seen = frequency_clamp(2.0F * metal::length(turns.slope));
            return cospi(turns * 2.0F) * freed * (loose * loose) * (canning * formed.flat * (0.5F + draw.y) * seen);
        };
        const auto edge = [&](const int side) { return float3(ribs.path.tile[side] * float2(1.0F, formed.whole / ribs.step.y), 0.0F); };
        const Surface_location stock = Surface_location::of(
            Dual_vector<3, 2>{{{ribs.path.along, across.mapped(corner.y + formed.girth, formed.stretch), held.stock.along(float3(0.0F, 0.0F, 1.0F))}}}, held.stock.outward, {{edge(0), edge(1)}});
        const bool lapped = laid && held.gap_depth == 0.0F;
        return held.raised(formed.height + (canning * buckle * formed.flat > 0.0F ? buckled() : Dual<2>()))
            .with<&Surface_state::stock, &Surface_state::period, &Surface_state::contact>(
                stock, Pattern_period(float2(0.0F), held.period.stretch), lapped ? metal::min(held.contact, metal::abs(held.edge.value)) : held.contact);
    };
    return pitch > 0.0F ? rolled() : held;
}

// --- [STAMPING]

inline auto material_stamping::spacings() const -> metal::array<Pattern_steps, 1> { return {{rows.steps(2.0F)}}; }

[[gnu::always_inline]] inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    struct Stamped {
        Dual<2> outside;
        uint key;
        Dual<2> along MEANING("Meters from its middle along it");
        Dual<2> across MEANING("Meters from its middle across it");
    };

    const bool united = ground == material_stamping_ground_unit && present(float3(held.unit.half_extent).xy);
    const bool repeated = metal::min(extent[1], rows.spacing[0]) > 0.0F && (united || rows.spacing[1] > 0.0F);
    const auto stamped = [&] {
        const bool stocked = ground == material_stamping_ground_stock;
        const Surface_location at = stocked ? held.stock : held.site;
        const Pattern_period tile = stocked ? held.period : Pattern_period(float2(held.unit.period), held.period.stretch);
        const Fixing_rows laid = united ? rows.rows(held) : rows.on(at, tile, held.object, 2.0F);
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
                const float2 heading = bearing(turn + metal::dot(float2(alternate), shape.number) + (spin > 0.0F ? spin * math_tau * unit_draws(shape.key.x, 2U).x : 0.0F));
                const Dual<2> beside = shape.across * heading.x - shape.along * heading.y;
                const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + 0.5F * (members - 1.0F)), 0.0F, members - 1.0F);
                const Stamped own{0.0F, branch(shape.key.x, uint(bar)), shape.along * heading.x + shape.across * heading.y, beside - (bar - 0.5F * (members - 1.0F)) * gap};
                const Dual<2> outside = contour(own.along, own.across);
                return shape.own && outside.value < before.outside.value ? with<&Stamped::outside>(own, outside) : before;
            });
        };
        const Stamped whole = repeated ? lined() : figure;
        const Dual<2> strayed = raggedness > 0.0F ? rough(at, 2.0F * raggedness, brownian, branch(rows.seed, 3U)) * raggedness : Dual<2>();
        const Stamped nearest = with<&Stamped::outside>(whole, whole.outside + strayed);
        const float visible = repeated ? frequency_clamp(2.0F * at.footprint() / metal::min(step.x, step.y)) : 1.0F;
        const Dual<2> formed = section(nearest.outside, gauge).height * visible;
        const float4 draw = unit_draws(nearest.key, 1U);
        const auto creased = [&] {
            const float flats = 3.0F + metal::floor(draw.z * float(metal::max(facets, 3U) - 2U));
            const float2 peak = bearing(math_tau * draw.w) * (0.5F * half_width);
            return fold(Steps<material_most_facets>(flats), formed, [&](const uint index, const Dual<2> below) {
                const float2 way = bearing(math_tau * (float(index) + draw.z) / flats);
                const Dual<2> passed = (nearest.along - peak.x) * way.x + (nearest.across - peak.y) * way.y;
                return min(below, (1.0F - passed / (half_width - metal::dot(peak, way))) * (2.0F * gauge * (1.0F - slump * draw.y) * visible));
            });
        };
        const auto sunken = [&] { return facets > 0U ? creased() : formed - formed * abs(formed) * (draw.y * slump / gauge); };
        const Dual<2> pressed = slump > 0.0F && draw.x < failing ? sunken() : formed;

        const auto trodden = [&] { return (gauge - saturate(undulating({laid.place[0], laid.place[1], false}, traffic, 1.0F, branch(rows.seed, 1U)) * (0.5F * noise_reach) + 0.5F) * worn) * visible; };
        const Dual<2> crest = worn * traffic > 0.0F ? trodden() : Dual<2>(INFINITY);
        const float rubbed = metal::saturate(safe_div(pressed.value - crest.value, worn));
        const bool inside = nearest.outside.value < 0.0F;
        const bool set = attached != 0U;
        const float cut = open * metal::mix(metal::min(measure.x, 1.0F), shape_coverage(nearest.outside).value, visible);
        return held.raised(min(pressed, crest) + at.hidden(gauge * section.energy() * measure.y, visible))
            .with<&Surface_state::surface, &Surface_state::recess, &Surface_state::edge, &Surface_state::contact, &Surface_state::element, &Surface_state::constituent, &Surface_state::wear>(
                with<&metal_surface_properties::opacity>(held.surface, held.surface.opacity * (1.0F - cut)),
                held.recess - min(pressed, crest),
                open > 0.0F || set ? max(held.edge, set ? -abs(nearest.outside) : -nearest.outside) : held.edge,
                set ? metal::min(held.contact, metal::abs(nearest.outside.value)) : held.contact,
                open < 1.0F && inside ? nearest.key : held.element,
                held.constituent + uint(set && inside),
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
        const auto wound = [&] { return Surface_location::of(Dual_vector<3, 2>{{{run.along + cut, run.across, Dual<2>(held.stock.point.z)}}}, held.stock.outward); };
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

inline auto material_weld::spacings() const -> metal::array<Pattern_steps, 1> { return {{grid_steps(float2(0.0F, spacing), angle)}}; }

[[gnu::always_inline]] inline auto material_weld::operator()(const Surface_state held) const -> Surface_state {
    const auto joined = [&] {
        const Repeating_guide run = straight_guide(held.site, angle, float2(0.0F, spacing), held.period);
        const Dual<2> along = run.path.along;
        const Dual<2> place = run.path.across - origin;
        const float line = metal::rint(place.value * safe_div(1.0F, run.step.y));
        const Dual<2> beside = place - line * run.step.y;
        const uint key = hashed(int2(run.row(line), 0), seed).x;
        const auto drift = [&](const uint stream, const float over) {
            return over > 0.0F ? undulating({Dual<2>(0.5F * over), along, false}, over, 1.0F, branch(key, stream)) * noise_reach : Dual<2>(0.0F);
        };
        const Dual<2> swings = along * safe_div(2.0F, beat) + drift(6U, 4.0F * beat) * (0.3F * hand);
        const Dual<2> swung = weave * beat > 0.0F ? cospi(swings) * (weave * frequency_clamp(metal::length(swings.slope))) : Dual<2>(0.0F);
        const Dual<2> swollen = exp(drift(1U, reach) * swelling);
        const Dual<2> across = (beside - drift(2U, reach) * wander - swung) / swollen;
        const Dual<2> toe = abs(across) - 0.5F * width;

        const Dual<2> middle = across * (2.0F / width);
        const Dual<2> since = (along - stop * metal::rint(along.value * safe_div(1.0F, stop))) * (2.0F / width);
        const Dual<2> crater = stop > 0.0F ? min(middle * middle + since * since, 1.0F) : Dual<2>(1.0F);
        const Dual<2> trailing = along + middle * middle * (0.5F * bow * width) + drift(3U, math_tau * pitch) * (0.3F * hand * pitch);
        const float strength = 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value * safe_div(1.0F, pitch))), 0), key)).x;
        const Dual<2> body = crown(across, width).height;
        const float bite = metal::saturate(0.5F * drift(4U, reach).value + 0.5F);
        const Dual<2> poured = (body * (body.value < 0.0F ? bite : 1.0F) + ripple(trailing, pitch, pitch).height * max(1.0F - middle * middle, 0.0F) * strength) * crater;
        const Dual<2> added = poured.value > 0.0F ? max(poured + held.recess, 0.0F) : poured;

        const float2 crosswise = rotation(angle)[1];
        const auto crowded = [&](const Surface_location at) -> Dual<2> {
            const Dual<2> from = abs(plane_axis(at, crosswise) - plane_axis(held.site, crosswise).value + beside.value) - 0.5F * width;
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
        const Dual<2> bead = max(added, 0.0F);
        const bool thrown_clear = drops.rise.value > bead.value;
        const bool dropped = thrown_clear && drops.pressed.value > 0.5F;
        const bool fused = toe.value < 0.0F && added.value > 0.0F;
        const Dual<2> filled = shape_coverage(toe);
        const auto solid = with<&metal_surface_properties::opacity>(held.surface, metal::max(held.surface.opacity, filled.value));
        const Surface_state plate = heated(held.with<&Surface_state::surface>(solid));
        return (metal::any(float3(filler.metal.reflectance) > 0.0F) ? covered(plate, filler(plate), max(filled, drops.pressed)) : plate)
            .raised(thrown_clear ? drops.rise : added)
            .with<&Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(max(held.edge, -abs(toe)),
                dropped ? branch(key, 5U)
                : fused ? key
                        : held.element,
                held.constituent + uint(fused || dropped));
    };
    return width > 0.0F ? joined() : held;
}

#endif
