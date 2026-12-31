#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#include "alloys.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/composition.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) SUBJECT(form) material_profile {
    field_section section MEANING("Section of one rib in meters, drawn from one side of a sheet to the other");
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
    auto sprung(const uint index) const -> field_section_corner;
    auto spacings() const -> metal::array<shading_pattern_steps, 1>;
#endif
    STAGE
} material_profile;

typedef struct ROLE(finish, 0.1F) SUBJECT(pattern) material_mesh {
    material_interlacing strands MEANING("Wires, bars or bonds of the mesh and the order they cross in");
    float coil PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of the wire strands are cut from, 0 for strands of one sheet") USUAL(0.0F, 10.0F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1>;
#endif
    STAGE
} material_mesh;

typedef struct ROLE(finish, 0.1F) SUBJECT(joints) material_raised_seam {
    field_section crown MEANING("Section across the bead or the flash of a mold over its width, dipping beside it where the toes are undercut");
    field_section ripple MEANING("Section of one ripple along the bead over the distance between ripples");
    material_alloy filler MEANING("Metal of the bead and its drops, as solder or bronze, that of the plate where none is stated");
    material_tarnish tint MEANING("Color the arc left beside the bead, its heat falling off from the toe");
    material_marks spatter MEANING("Drops thrown on the plate, their depth below 0, crowded beside the bead");
    float thrown PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance from the bead over which those drops thin out by 2.72") USUAL(0.01F, 0.05F);
    float width PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Width at its foot, 0 for no seam") USUAL(0.002F, 0.02F);
    float shield PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Half the width the gas kept bright, 0 for none") USUAL(0.0F, 0.01F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between seams, 0 for one") USUAL(0.0F, 3.0F);
    packed_float2 center PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Middle of the first one, to the right and down");
    float length PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length of one that ends, as around an insert, 0 for seams that run on");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction it runs or was laid in");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Mean distance between ripples, 0 for a smooth bead") USUAL(0.0005F, 0.005F);
    float hand PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Unevenness of the hand in the spacing and height of ripples, 0 for a machine");
    float bow PARAMETER(parameter_unit_one, -2.0F, 2.0F, "Distance the sides of a ripple trail its middle over half the width") USUAL(0.4F, 1.2F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of the bead from its line") USUAL(0.0F, 0.001F);
    float weave PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the torch swings to either side as it travels, 0 for a straight run") USUAL(0.0F, 0.006F);
    float beat PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Travel in one such swing there and back") USUAL(0.003F, 0.02F);
    float swelling PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the width") USUAL(0.0F, 0.1F);
    float torn PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation of the logarithm of the height along it, as a flash broke off, 0 where it was trimmed") USUAL(0.0F, 0.8F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which it strays, swells and tears, 0 for one that runs true") USUAL(0.001F, 0.3F);
    float stop PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length laid before the arc breaks off and leaves a crater, 0 for a bead without a stop") USUAL(0.05F, 0.4F);
    float mismatch PARAMETER(parameter_unit_meter, -0.05F, 0.05F, "Step between the plates or the halves of a mold it joins, down again at the next") USUAL(0.0F, 0.001F);
    uint32_t seed SEED("Draw of the beads");
#ifdef __METAL_VERSION__
    auto turns() const -> float { return mismatch != 0.0F ? 2.0F : 1.0F; }

    auto spacings() const -> metal::array<shading_pattern_steps, 1>;
#endif
    STAGE
} material_raised_seam;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PROFILES]

static inline auto developed_stock(const Surface_location& stock, const Dual<2> along, const Dual<2> across, const metal::float2x2 tile) -> Surface_location {
    return Surface_location::of(Dual_vector<3, 2>{{{along, across, stock.along(float3(0.0F, 0.0F, 1.0F))}}}, stock.outward, {{float3(tile[0], 0.0F), float3(tile[1], 0.0F)}});
}

inline auto material_profile::spacings() const -> metal::array<shading_pattern_steps, 1> { return {{grid_steps(float2(0.0F, pitch), angle + M_PI_2_F)}}; }

MEANING("Corner of its section as the bend springs back") inline auto material_profile::sprung(const uint index) const -> field_section_corner {
    constexpr float most = 1.0F / 3.0F;
    constexpr float straight = 0x1p-12F;
    const field_section_corner_rows drawn = section.corners;
    const int count = int(drawn.count);
    const auto beside = [&](const int place) -> float2 {
        const float laps = float(place >= count) - float(place < 0);
        const field_section_corner met = drawn.first[(place + count) % count];
        const auto facing = [&] {
            const bool low = place < 0;
            const float axis = low ? 0.0F : 0.5F * pitch;
            const int edge = low ? 0 : count - 1;
            const int inward = metal::clamp(edge + (low ? 1 : -1), 0, count - 1);
            const field_section_corner across = drawn.first[metal::abs(drawn.first[edge].place - axis) > straight * pitch ? edge : inward];
            return float2(2.0F * axis - across.place, across.height);
        };
        return laps != 0.0F && section.mirrored != 0U ? facing() : float2(met.place + laps * pitch, met.height);
    };
    const field_section_corner own = drawn.first[index];
    const float share = metal::min(safe_div(own.radius * strain, gauge), most);
    const float kept = 1.0F - 3.0F * share + 4.0F * share * share * share;
    const auto opened = [&]() -> field_section_corner {
        const float2 point(own.place, own.height);
        const float2 before = beside(int(index) - 1);
        const float2 after = beside(int(index) + 1);
        const auto turned = [&](const float2 run) { return bearing(kept * metal::precise::atan2(run.y, run.x)); };
        const float2 arriving = turned(point - before);
        const float2 leaving = turned(after - point);
        const float bend = wedge(arriving, leaving);
        const float2 met = 0.5F * (before + point) + arriving * safe_div(0.5F * wedge(after - before, leaving), bend);
        return metal::abs(bend) > straight ? field_section_corner{met.x, met.y, own.radius / kept} : own;
    };
    return share > 0.0F ? opened() : own;
}

[[gnu::always_inline]] inline auto material_profile::operator()(const Surface_state held) const -> Surface_state {
    const auto rolled = [&]() __attribute__((always_inline)) {
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const bool laid = present(half_extent);
        const float turn = laid ? angle : angle + M_PI_2_F;
        const Repeating_guide ribs = straight_guide(held.stock, turn, float2(0.0F, pitch), held.period);
        const auto cornered = [&] {
            const metal::float2x2 axes = metal::transpose(rotation(turn));
            const metal::float2x2 reach(metal::abs(axes[0]), metal::abs(axes[1]));
            return axes * (held.stock.point.xy - held.unit.within.point.xy * float2(1.0F, -1.0F)) - reach * half_extent;
        };
        const float2 corner = laid ? cornered() : float2(0.0F);
        const Dual<2> down = ribs.path.along - corner.x;
        const Dual<2> across = (ribs.path.across - corner.y) * (pitch / ribs.step.y);
        const auto rib = drawn_section(section, [&](const uint index) { return sprung(index); }, pitch);
        const Developed_section formed = rib.developed(across, 1.0F);

        const auto buckled = [&]() __attribute__((always_inline)) {
            const float wave = 2.0F * formed.flat * buckle;
            const uint own = pcg(uint3(branch(seed, held.unit.own.element), formed.piece, as_type<uint>(ribs.row(metal::floor(across.value / pitch))))).x;
            const float4 draw = unit_draws(own);
            const Dual<2> share = across.mapped(formed.place, 1.0F / formed.flat);
            const Dual<2> loose = share * (1.0F - share) * 4.0F;
            const Dual<2> turns = down / wave + draw.x + undulation(ribs.path.location(), float3(4.0F * wave), branch(own, 1U)) * 0.3F;
            const Dual<2> freed = support > 0.0F ? 0.65F + 0.35F * cospi(down * (2.0F / support)) : Dual<2>(1.0F);
            const float seen = frequency_clamp(2.0F * metal::length(turns.slope));
            return cospi(turns * 2.0F) * freed * (loose * loose) * (canning * formed.flat * (0.5F + draw.y) * seen);
        };
        const float2 scale(1.0F, formed.whole / ribs.step.y);
        const Surface_location stock =
            developed_stock(held.stock, ribs.path.along, across.mapped(corner.y + formed.girth, formed.stretch), metal::float2x2(ribs.path.tile[0] * scale, ribs.path.tile[1] * scale));
        const bool lapped = laid && held.gap_depth == 0.0F;
        return held.raised(rib(across, 1.0F) + (canning * buckle * formed.flat > 0.0F ? buckled() : Dual<2>()))
            .with<&Surface_state::stock, &Surface_state::contact>(stock, lapped ? metal::min(held.contact, metal::abs(held.edge.value)) : held.contact);
    };
    return pitch > 0.0F && section.stated() ? rolled() : held;
}

// --- [MESHES]

inline auto material_mesh::spacings() const -> metal::array<shading_pattern_steps, 1> { return {{strands.step()}}; }

[[gnu::always_inline]] inline auto material_mesh::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&]() __attribute__((always_inline)) {
        const Interlacing_sample seen = strands(held.stock, held.period);
        const float cut = coil * unit_draws(seen.key).x;
        const Strand_guide run = seen.run;
        const bool met = seen.key != 0U;
        const auto surface = with<&shading_surface_properties::opacity>(held.surface, held.surface.opacity * seen.area.value);
        return held.raised(seen.height)
            .with<&Surface_state::surface, &Surface_state::edge, &Surface_state::stock, &Surface_state::element, &Surface_state::part, &Surface_state::contact, &Surface_state::local_visibility>(
                surface,
                max(held.edge, seen.edge),
                met && coil > 0.0F ? developed_stock(held.stock, run.along + cut, run.across, run.tile) : held.stock,
                met ? seen.key : held.element,
                met ? seen.way : held.part,
                metal::min(held.contact, seen.contact),
                held.local_visibility * seen.visibility);
    };
    return strands.ways.count > 0U ? meshed() : held;
}

// --- [SEAMS]

inline auto material_raised_seam::spacings() const -> metal::array<shading_pattern_steps, 1> { return {{grid_steps(float2(0.0F, turns() * spacing), direction)}}; }

[[gnu::always_inline]] inline auto material_raised_seam::operator()(const Surface_state held) const -> Surface_state {
    const auto joined = [&]() __attribute__((always_inline)) {
        const auto offset = in_plane(held.site) - float2(center);
        const float2 from = (length > 0.0F ? from_nearest(offset, held.period.on(held.site).length) : offset).value();
        const Surface_location at = with<&Surface_location::point>(held.site, float3(from, held.site.point.z));
        const float repeat = turns();
        const Repeating_guide run = straight_guide(at, direction, float2(0.0F, repeat * spacing), held.period);
        const float apart = run.step.y / repeat;
        const float line = metal::rint(run.path.across.value * safe_div(1.0F, apart));
        const float pair = metal::floor(line / repeat);
        const float odd = line - pair * repeat;
        const Dual<2> along = run.path.along;
        const Dual<2> beside = run.path.across - line * apart;
        const uint key = hashed(int2(run.row(pair), int(odd)), seed).x;
        const auto drift = [&](const uint stream, const float over, const float scale = 1.0F) {
            return over > 0.0F && scale != 0.0F ? undulation(Strand_guide{Dual<2>(0.5F * over), along, false}.location(), float3(over), branch(key, stream)) * scale : Dual<2>();
        };
        const auto swung = [&] {
            const Dual<2> swings = along * (2.0F / beat) + drift(6U, 4.0F * beat, 0.3F * hand);
            return cospi(swings) * (weave * frequency_clamp(metal::length(swings.slope)));
        };
        const Dual<2> swollen = exp(drift(1U, reach, swelling));
        const Dual<2> across = (beside - drift(2U, reach, wander) - (weave * beat > 0.0F ? swung() : Dual<2>())) / swollen;
        const Dual<2> beyond = length > 0.0F ? abs(along) - 0.5F * length : Dual<2>(-INFINITY);
        const Dual<2> toe = max(abs(across) - 0.5F * width, beyond);
        const Dual<2> whole = length > 0.0F ? shape_coverage(beyond, width) : Dual<2>(1.0F);
        const Dual<2> tall = torn > 0.0F ? uneven(drift(7U, reach), torn) : Dual<2>(1.0F);

        const Dual<2> centered = squared(across * (2.0F / width));
        const Dual<2> crater = stop > 0.0F ? min(centered + squared((along - stop * metal::rint(along.value * safe_div(1.0F, stop))) * (2.0F / width)), 1.0F) : Dual<2>(1.0F);
        const auto rippled = [&] {
            const Dual<2> trailing = along + centered * (0.5F * bow * width) + drift(3U, math_tau * pitch, 0.3F * hand * pitch);
            const float strength = hand > 0.0F ? 1.0F - hand * unit_draws(hashed(int2(int(metal::floor(trailing.value * safe_div(1.0F, pitch))), 0), key)).x : 1.0F;
            return ripple(trailing, pitch, pitch) * max(1.0F - centered, 0.0F) * strength;
        };
        const Dual<2> body = crown(across, width) * tall;
        const float bite = body.value < 0.0F ? metal::saturate(0.5F * drift(4U, reach).value + 0.5F) : 1.0F;
        const Dual<2> poured = (body * bite + (pitch > 0.0F && ripple.stated() ? rippled() : Dual<2>())) * crater * whole;
        const Dual<2> added = poured.value > 0.0F ? max(poured + held.recess, 0.0F) : poured;

        const float2 crosswise = rotation(direction)[1];
        const float origin_across = metal::dot(held.site.point.xy, crosswise) - beside.value;
        const auto crowded = [&](const Surface_location drop) -> Dual<2> { return exp(max(abs(plane_axis(drop, crosswise) - origin_across) - 0.5F * width, 0.0F) * (-1.0F / thrown)); };
        const Impression drops = spatter.active() ? spatter.landed(held.site, 0.0F, crowded, 1.0F) : Impression{};
        const Dual<2> bead = max(added, 0.0F);
        const bool thrown_clear = drops.rise.value > bead.value;
        const bool dropped = thrown_clear && drops.pressed.value > 0.5F;
        const bool fused = toe.value < 0.0F && added.value > 0.0F;
        const Dual<2> filled = shape_coverage(toe);
        const Dual<2> rise = thrown_clear ? drops.rise : added;
        const Dual<2> step = mismatch != 0.0F ? (shape_coverage(-across, width) * (1.0F - 2.0F * odd) + odd) * whole * mismatch : Dual<2>();
        const auto solid = with<&shading_surface_properties::opacity>(held.surface, metal::max(held.surface.opacity, filled.value));
        const float outside = metal::max(toe.value, 0.0F) / swollen.value;
        const auto arc = with<&material_film_growth::heat>(tint.growth, with<&material_heat::beyond>(tint.growth.heat, outside));
        const float kept = -expm1(-safe_div(across.value * across.value, shield * shield, INFINITY));
        const Surface_state plate = with<&material_tarnish::thickness, &material_tarnish::growth>(tint, tint.thickness * kept, arc).over(held.with<&Surface_state::surface>(solid), 0.0F);
        return (metal::any(float3(filler.metal.reflectance) > 0.0F) ? covered(plate, filler(plate), max(filled, drops.pressed)) : plate)
            .raised(rise + step)
            .with<&Surface_state::recess, &Surface_state::edge, &Surface_state::element, &Surface_state::constituent>(held.recess - rise,
                max(held.edge, -abs(toe)),
                dropped ? branch(key, 5U)
                : fused ? key
                        : held.element,
                held.constituent + uint(fused || dropped));
    };
    return width > 0.0F ? joined() : held;
}

#endif
