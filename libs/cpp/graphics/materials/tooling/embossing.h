#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#include "graphics/shading/surfaces/sheets.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_most_sides = 12, material_most_bars = 16, material_most_facets = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_shape_ground : uint32_t {
    material_shape_ground_stock MEANING("The stock, as a coil is punched before it is bent"),
    material_shape_ground_unit MEANING("Each unit of the finished face, set out from its middle, or the whole face where none is laid"),
    material_shape_ground_wall MEANING("The whole finished face, as screws follow purlins and ribs across sheets laid in line"),
    material_shape_ground_corner MEANING("Each unit of the finished face, counted from its upper left corner, as a screen is printed on a pane")
} material_shape_ground;

typedef struct SUBJECT(pattern) material_shapes {
    material_guide outline PARAMETER(parameter_unit_meter, -1.0F, 1.0F, "Distance from the edge of a drawn shape, below 0 inside, beside those in rows. None where it follows no field");
    material_fixings rows MEANING("Where the shapes stand");
    packed_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length and width of a shape, a width of 0 for none in rows") USUAL(0.001F, 0.05F);
    float corner PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Radius of its corners");
    float taper PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of its width lost toward the ends, 0 keeping the sides straight and 1 drawing both ends to a point");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of a shape against its row");
    float spin PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Farthest a shape is turned beyond that by chance, in full turns, as a driven head stops where it will");
    packed_float2 alternate PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Further turn of each shape over the one before in its row, and of each row over the one before");
    float gap PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between bars of one group");
    float raggedness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of an edge from its line, as cut yarns end where they please") USUAL(0.0F, 0.0003F);
    uint32_t sides PARAMETER(parameter_unit_one, 0, material_most_sides, "Sides of a shape before its corners are rounded, fewer than 3 for a round or a slot");
    uint32_t bars PARAMETER(parameter_unit_one, 0, material_most_bars, "Bars side by side in one group, up to 1 for shapes that stand alone");
    material_shape_ground ground MEANING("What the rows are laid out on");
#ifdef __METAL_VERSION__
    auto alternated() const -> float2 { return 1.0F + float2(float2(alternate) != 0.0F); }

    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{rows.steps(alternated())}}; }

    auto united(const Surface_state& held) const -> bool { return ground == material_shape_ground_unit && present(float3(held.unit.half_extent).xy); }

    auto repeated(const Surface_state& held) const -> bool { return metal::min(extent[1], rows.spacing[0]) > 0.0F && (united(held) || rows.spacing[1] > 0.0F); }

    auto stated(const Surface_state& held) const -> bool { return outline.field != 0U || repeated(held); }

    auto located(const Surface_state& held) const -> Surface_location;

    auto nearest(const Surface_state& held) const -> struct Nearest_shape;

    auto operator()(const Surface_state& held) const -> Dual<2>;
#endif
} material_shapes;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_stamping {
    material_shapes shapes MEANING("What is stamped, punched, cast on or set, and where");
    field_section section MEANING("Section across an outline, outside at its right, over the gauge");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Size that section is formed at: height of a lug or thickness of the sheet cut through, 0 for a plain sheet") USUAL(0.0005F, 0.006F);
    float open PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the sheet removed inside a shape, 0 raising it and 1 cutting it through");
    float failing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shapes that wore or collapsed");
    float slump PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Most of its height one of those lost at its crown, 0 for none");
    float worn PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Most that traffic took off the crests") USUAL(0.0F, 0.0005F);
    material_loss_sizes traffic MEANING("Widths of worn paths and their concentration on the face");
    uint32_t facets PARAMETER(parameter_unit_one, 0, material_most_facets, "Most flats a collapsed one creases into around a peak that sank to one side, as film does, 0 where each sank whole");
    uint32_t attached PARAMETER(parameter_unit_one, 0, 1, "1 for pieces set on the sheet, as rivets, screws and nails, which hold dirt and rust around them, 0 for shapes of the sheet itself");
    material_constituent piece MEANING("Matter of those pieces, as brass nails in leather, that of the sheet where none is stated");
    STAGE
} material_stamping;

typedef struct ROLE(finish, 0.2F) SUBJECT(relief) material_etching {
    material_shapes stencil MEANING("Openings the face is cut through, none for a whole face");
    material_face face MEANING("Pits the acid or the grit leaves. At a roughness of 0 the body keeps its own");
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the open stencil that is cut, 0 for a face left alone");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance between islands of a spattered resist, 0 without one") USUAL(0.0002F, 0.003F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of the outline of an island, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.4F, 1.0F);
    float depth PARAMETER(parameter_unit_meter,
        -0.002F,
        0.02F,
        "Matter taken off where it is cut, through a flash of color or a coat to what lies behind it. Below 0 the mold was cut, and its bite stands up on the part") USUAL(-0.0002F, 0.002F);
    float undercut PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Width of the wall around an island over that depth");
    uint32_t seed SEED("Draw of the resist");
#ifdef __METAL_VERSION__
    auto bitten(const Surface_state& held) const -> Dual<2>;
#endif
    MARKS
} material_etching;

typedef struct ROLE(join, 0.1F) SUBJECT(relief) material_pressing {
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Area the plate, the roll or the tool pressed. The second surface is its face, as it stands on what it leaves, level where none is stated");
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Relief of that face over the one stated") USUAL(0.0F, 2.0F);
    float plane PARAMETER(parameter_unit_meter,
        -0.01F,
        0.01F,
        "Height over the middle of the surface it comes down to, below every hollow for one pressed all over, above 0 where a counter die drives the surface up. A picture can set it")
        USUAL(-0.0008F, 0.0005F);
    float give PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Height over which the surface yields before it lies against the plate, 0 where heat, water or a counter die lays all of it there")
        USUAL(0.0F, 0.00005F);
    float pressure PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the way to the plate that stays, the rest springing back");
    float glazing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness a hot plate or a roll turning faster than the sheet takes where it touches") USUAL(0.0F, 0.7F);
    float closing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the pores pressed shut there, which thins and clears a sheet") USUAL(0.0F, 0.9F);
    float darkening PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Doublings of the depth of color where a hot plate bears") USUAL(0.0F, 1.0F);
    float rib PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Distance between the ribs of a sheet pressed face to face with a second one, 0 for a sheet pressed alone") USUAL(0.0002F, 0.002F);
    float across PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction across those ribs");
    float skew PARAMETER(parameter_unit_radian, -0.5F, 0.5F, "Turn of the second sheet from the first") USUAL(0.005F, 0.06F);
    float stretch PARAMETER(parameter_unit_one, -0.2F, 0.2F, "Further distance between the ribs of the second sheet over that of the first") USUAL(-0.03F, 0.03F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the second sheet shifts from place to place, which waters the cloth") USUAL(0.0002F, 0.004F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Distance over which it shifts") USUAL(0.02F, 0.2F);
    uint32_t seed SEED("Draw of that shift");
    JOIN
} material_pressing;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Nearest_shape {
    Dual<2> outside MEANING("Meters to its edge, below 0 inside it") = INFINITY;
    uint key = 0U;
    Dual<2> along MEANING("Meters from its middle along it") = 0.0F;
    Dual<2> across MEANING("Meters from its middle across it") = 0.0F;
    float visible MEANING("How far it can be told from its neighbors") = 1.0F;
    Dual_vector<2, 2> place MEANING("Where the texel lies along the rows and across them"){};
    float2 measure MEANING("Share of the face inside shapes, and meters of outline on a square meter") = 0.0F;

    auto covered() const -> Dual<2> { return shape_coverage(outside) * visible + metal::min(measure.x, 1.0F) * (1.0F - visible); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SHAPES]

inline auto material_shapes::located(const Surface_state& held) const -> Surface_location {
    switch (ground) {
    case material_shape_ground_stock:
        return held.stock;
    case material_shape_ground_unit:
    case material_shape_ground_wall:
        return held.site;
    case material_shape_ground_corner:
        return from_corner(held);
    }
}

[[gnu::always_inline]] inline auto material_shapes::nearest(const Surface_state& held) const -> Nearest_shape {
    return by_reference([&]() __attribute__((always_inline)) -> Nearest_shape {
        const Surface_location at = located(held);
        const Fixing_rows laid = united(held) ? rows.rows(held) : rows.on(at, held.period, held.object, alternated());
        const Nearest_shape figure = outline.field != 0U ? Nearest_shape{.outside = outline.edge(at), .key = branch(rows.seed, 2U)} : Nearest_shape{};
        const auto lined = [&]() __attribute__((always_inline)) {
            const float2 step = laid.pitch;
            const float members = float(Steps<material_most_bars>(metal::max(bars, 1U)).count);
            const float half_bars = 0.5F * (members - 1.0F);
            const float half_width = 0.5F * extent[1];
            const float drawn = metal::max(0.5F * extent[0] - half_width, 0.0F);
            const float radius = sides < 3U ? half_width : metal::min(corner, half_width);
            const float core = half_width - radius;
            const float sector = math_tau / float(metal::max(sides, 3U));
            const float half_side = core * metal::tan(0.5F * sector);
            const auto contour = [&](const Dual<2> x, const Dual<2> y) -> Dual<2> {
                const Dual<2> along = max(abs(x) - drawn, 0.0F);
                const Dual<2> up = taper > 0.0F ? y + squared(x * (1.0F / (half_width + drawn))) * metal::copysign(taper * half_width, y.value) : y;
                const float2 normal = bearing(sector * metal::rint(metal::precise::atan2(along.value, -up.value) / sector));
                const Dual<2> beyond = along * normal.y - up * normal.x - core;
                const Dual<2> beside = abs(along * normal.x + up * normal.y) - half_side;
                return (beside.value > 0.0F ? length(beyond, beside) : beyond) - radius;
            };
            const float around = 2.0F * math_tau / sector * half_side;
            const float area = 0.5F * core * around + radius * (around + M_PI_F * radius) + 4.0F * half_width * drawn - 4.0F * taper * half_width * (half_width + drawn) / 3.0F;
            const float visible = frequency_clamp(2.0F * at.footprint() / metal::min(step.x, step.y));
            const float2 measure = float2(metal::max(area, 0.0F), around + math_tau * radius + 4.0F * drawn) * safe_div(members, step.x * step.y);
            const Nearest_shape clear = with<&Nearest_shape::visible, &Nearest_shape::measure>(figure, outline.field != 0U ? 1.0F : visible, measure);
            return laid.near(clear, [&](const Nearest_shape before, const Fixing shape) __attribute__((always_inline)) {
                const float2 heading = bearing(turn + metal::dot(float2(alternate), shape.number) + (spin > 0.0F ? spin * math_tau * unit_draws(shape.key.x, 2U).x : 0.0F));
                const Dual<2> beside = shape.across * heading.x - shape.along * heading.y;
                const float bar = metal::clamp(metal::rint(safe_div(beside.value, gap) + half_bars), 0.0F, members - 1.0F);
                const Dual<2> along = shape.along * heading.x + shape.across * heading.y;
                const Dual<2> across = beside - (bar - half_bars) * gap;
                const Dual<2> outside = contour(along, across);
                return shape.own && outside.value < before.outside.value
                           ? Nearest_shape{.outside = outside, .key = branch(shape.key.x, uint(bar)), .along = along, .across = across, .visible = visible, .measure = measure}
                           : before;
            });
        };
        const Nearest_shape whole = repeated(held) ? lined() : figure;
        return with<&Nearest_shape::outside, &Nearest_shape::place>(whole, whole.outside + ragged_edge(at, raggedness, branch(rows.seed, 3U)), laid.place);
    });
}

inline auto material_shapes::operator()(const Surface_state& held) const -> Dual<2> { return stated(held) ? nearest(held).covered() : Dual<2>(1.0F); }

// --- [STAMPING]

[[gnu::always_inline]] inline auto material_stamping::operator()(const Surface_state held) const -> Surface_state {
    const auto stamped = [&]() __attribute__((always_inline)) {
        const Nearest_shape shape = shapes.nearest(held);
        const float visible = shape.visible;
        const Dual<2> formed = section(shape.outside, gauge) * visible;
        const float4 draw = unit_draws(shape.key, 1U);
        const auto creased = [&] {
            const float half_width = 0.5F * shapes.extent[1];
            const float flats = 3.0F + metal::floor(draw.z * float(metal::max(facets, 3U) - 2U));
            const float2 peak = bearing(math_tau * draw.w) * (0.5F * half_width);
            return fold(Steps<material_most_facets>(flats), formed, [&](const uint index, const Dual<2> below) __attribute__((always_inline)) {
                const float2 way = bearing(math_tau * (float(index) + draw.z) / flats);
                const Dual<2> passed = (shape.along - peak.x) * way.x + (shape.across - peak.y) * way.y;
                return min(below, (1.0F - passed / (half_width - metal::dot(peak, way))) * (2.0F * gauge * (1.0F - slump * draw.y) * visible));
            });
        };
        const auto sunken = [&]() __attribute__((always_inline)) { return facets > 0U && shapes.repeated(held) ? creased() : formed - formed * abs(formed) * (draw.y * slump / gauge); };
        const Dual<2> pressed = slump > 0.0F && draw.x < failing ? sunken() : formed;

        const auto trodden = [&]() __attribute__((always_inline)) {
            return (gauge - saturate(traffic.rate(held) * (traffic.field(Strand_guide{shape.place[0], shape.place[1], false}.location(), branch(shapes.rows.seed, 1U)) * 0.5F + 0.5F)) * worn)
                   * visible;
        };
        const Dual<2> crest = worn * traffic.most > 0.0F ? trodden() : Dual<2>(INFINITY);
        const Dual<2> risen = min(pressed, crest);
        const float rubbed = metal::saturate(safe_div(pressed.value - crest.value, worn));
        const bool inside = shape.outside.value < 0.0F;
        const bool set = attached != 0U;
        const Dual<2> cover = shape.covered();
        const Surface_state laid = set && piece.stated() ? held.replaced(piece.surface(), cover, held.constituent)
                                                               .with<&Surface_state::conductor, &Surface_state::hardness>(
                                                                   inside ? Band_spectrum{} : held.conductor, mix(held.hardness, piece.resistance(held.hardness), cover))
                                                         : held;
        return laid.raised(risen + (visible < 1.0F && shape.measure.y > 0.0F ? shapes.located(held).unresolved_slopes(gauge * section.energy() * shape.measure.y, visible) : Dual<2>()))
            .with<&Surface_state::surface, &Surface_state::recess, &Surface_state::edge, &Surface_state::contact, &Surface_state::element, &Surface_state::constituent, &Surface_state::wear>(
                with<&shading_surface_properties::opacity>(laid.surface, laid.surface.opacity * (1.0F - open * cover.value)),
                held.recess - risen,
                open > 0.0F || set ? max(held.edge, set ? -abs(shape.outside) : -shape.outside) : held.edge,
                set ? metal::min(held.contact, metal::abs(shape.outside.value)) : held.contact,
                open < 1.0F && inside ? shape.key : held.element,
                held.constituent + uint(set && inside),
                metal::max(held.wear, rubbed));
    };
    return gauge > 0.0F && shapes.stated(held) ? stamped() : held;
}

// --- [ETCHING]

inline auto material_etching::bitten(const Surface_state& held) const -> Dual<2> {
    const auto resisted = [&] {
        const Dual<2> resist = rough(held.stock, pitch, hurst, seed);
        return patches(resist, share, metal::length(resist.slope) * safe_div(undercut * metal::abs(depth), held.stock.footprint()));
    };
    return share > 0.0F ? stencil(held) * (pitch > 0.0F ? resisted() : Dual<2>(share)) : Dual<2>();
}

[[gnu::always_inline]] inline auto material_etching::lost(const Surface_state held) const -> Surface_loss {
    const Dual<2> open = depth > 0.0F ? bitten(held) : Dual<2>();
    return {open * depth, open.value};
}

[[gnu::always_inline]] inline auto material_etching::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    const Dual<2> open = bitten(held);
    const auto worked = with<&shading_surface_properties::roughness>(held.surface, face.roughness > 0.0F ? face.roughness : held.surface.roughness);
    return held.replaced(worked, taken.over(open), held.constituent, held.pores, held.color_ior).raised(open * (face(held.stock, face.seed) + metal::max(-depth, 0.0F)));
}

// --- [PRESSING]

[[gnu::always_inline]] inline auto material_pressing::operator()(const Surface_state held, const Surface_state second, const Dual<2> area) const -> Surface_state {
    struct Bearing {
        float share = 1.0F;
        Dual<2> excess MEANING("Meters the surface stands past the plate");
    };

    constexpr float hardest = 1.0e-7F;
    const Surface_location at = held.stock;
    const Dual<2> plate = second.height * depth;
    const Dual<2> relief = held.height.without_unresolved_variance();
    const Dual<2> above = relief - plate.without_unresolved_variance() - plane;
    const auto yielding = [&]() -> Bearing {
        const Dual<2> standing = with<&Dual<2>::variance>(above, metal::max(give * give, hardest * hardest) + held.height.variance + plate.variance);
        return {positive_share(standing).value, positive_part(standing)};
    };
    const auto watered = [&]() __attribute__((always_inline)) {
        const Dual<2> first = plane_axis(at, bearing(across)) * (1.0F / rib);
        const Dual<2> shifted = plane_axis(at, bearing(across + skew)) + (stray > 0.0F ? undulation(at, float3(reach), seed) * stray : Dual<2>());
        const Dual<2> other = shifted * (1.0F / (rib * (1.0F + stretch)));
        return (cospi((other - first).without_unresolved_variance() * 2.0F) + 1.0F) * 0.5F;
    };
    const Bearing touched = give > 0.0F ? yielding() : Bearing{1.0F, above};
    const Dual<2> met = rib > 0.0F ? watered() : Dual<2>(1.0F);
    const float worked = touched.share * met.value;
    const float kept = 1.0F - worked * domed(pressure);
    const float printed = worked * pressure * pressure;
    const Dual<2> pressed = relief - touched.excess * met * pressure;
    const Dual<2> face{pressed.value, pressed.slope, pressed.curvature, held.height.variance * kept + plate.variance * printed, held.height.slope_covariance * kept + plate.slope_covariance * printed};
    const Dual<2> height = mix(held.height, face, area);

    const float borne = worked * area.value;
    const float shut = closing * borne * held.pores.value;
    const float deepened = metal::exp2(darkening * borne);
    const auto dyed = darkening > 0.0F ? redyed(held, [&](const Band_spectrum own) { return own * deepened; }).surface : held.surface;
    const auto cleared = [&]() __attribute__((always_inline)) {
        return graphics::shading::repigmented(dyed, [&](const Pigment own) { return Pigment{own.absorption, own.scattering * (1.0F - shut)}; });
    };
    const float standing_fibers = 1.0F - pressure * borne;
    const auto finished = with<&shading_surface_properties::roughness, &shading_surface_properties::diffuse_roughness, &shading_surface_properties::fuzz, &shading_surface_properties::thickness>(
        shut > 0.0F ? cleared() : dyed,
        dyed.roughness * (1.0F - glazing * borne),
        dyed.diffuse_roughness * standing_fibers,
        dyed.fuzz * float4(float3(1.0F), standing_fibers),
        dyed.thickness * (1.0F - shut));
    const bool bears = area.value > 0.5F;
    return held.with<&Surface_state::surface,
        &Surface_state::height,
        &Surface_state::coat,
        &Surface_state::pores,
        &Surface_state::pore_depth,
        &Surface_state::pore_light,
        &Surface_state::wear,
        &Surface_state::edge,
        &Surface_state::element>(finished,
        height,
        height + max(held.coat - held.height, 0.0F),
        mix(held.pores, max(held.pores * (1.0F - closing * worked), second.pores * touched.share), area),
        mix(held.pore_depth, max(held.pore_depth * (1.0F - pressure * worked), second.pore_depth * (depth * pressure)), area),
        held.pore_light * (1.0F - area * (pressure * worked)),
        metal::max(held.wear, second.wear * borne),
        bears ? max(held.edge, second.edge) : held.edge,
        bears && second.element != 0U ? second.element : held.element);
}

#endif
