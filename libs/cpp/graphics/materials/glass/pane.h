#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/interlacing.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/section.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_glass_line_kinds = 2, material_glass_plies = 3 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_glass_constituent : uint32_t {
    material_glass_constituent_wire = material_solid_constituent_count,
    material_glass_constituent_coating,
    material_glass_constituent_backing,
    material_glass_constituent_filler,
    material_glass_constituent_came,
    material_glass_constituent_solder,
    material_glass_constituent_spacer,
    material_glass_constituent_seal
} material_glass_constituent;

typedef enum __attribute__((enum_extensibility(closed))) material_glass_pane : uint32_t {
    material_glass_pane_body MEANING("A body whose far face the model holds"),
    material_glass_pane_sheet MEANING("A pane modelled as one face seen from both sides"),
    material_glass_pane_cover MEANING("A pane laid in front of what stands there, as over a print, the cells of a module or the far pane of a double glazed unit")
} material_glass_pane;

// --- [MELT]

typedef struct SUBJECT(relief) material_glass_lines {
    float height PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Rise of a line over the glass beside it, 0 for none") USUAL(0.0F, 0.0003F);
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Mean distance to the next line") USUAL(0.0005F, 0.03F);
    float run PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Length over which a line comes and goes, 0 for lines without an end") USUAL(0.0F, 1.0F);
    float spread PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Spread of the logarithm of the height between strong lines and faint ones") USUAL(0.0F, 1.2F);
#ifdef __METAL_VERSION__
    auto operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2>;
#endif
} material_glass_lines;

typedef struct SUBJECT(form) material_glass_forming {
    material_glass_lines lines MEANING("Lines the melt kept as it was stretched, broad ones and fine ones between them")[material_glass_line_kinds];
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction a sheet was drawn or its cylinder blown in, which seeds follow too");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 2.0F, "Radius a disc was spun out to, whose lines run round it, 0 for a sheet drawn or blown") USUAL(0.05F, 0.7F);
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Middle of that disc, from the middle of the piece where the surface is laid in pieces, each with a disc of its own");
    float wobble PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Deviation of a ring from a circle") USUAL(0.0F, 0.004F);
    float bullion PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Glass left standing at the center") USUAL(0.0F, 0.02F);
    float bullion_radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius over which it thins out") USUAL(0.01F, 0.08F);
    float scar PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the torn ring where the iron broke off") USUAL(0.0F, 0.004F);
    float scar_radius PARAMETER(parameter_unit_meter, 0.0F, 0.2F, "Radius of that scar") USUAL(0.004F, 0.02F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Rise of the folded edge of a whole disc, 0 for a pane cut from one") USUAL(0.0F, 0.002F);
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Breadth of that fold") USUAL(0.0005F, 0.004F);
    uint32_t seed SEED("Draw of the sheet or the disc");
#ifdef __METAL_VERSION__
    auto guide(const Surface_location at) const -> Strand_guide;
    auto operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_forming;

typedef struct SUBJECT(relief) material_glass_roller {
    field_pressing figure MEANING("Figure engraved in the roller in ranks, its lengths in meters. Dishes strewn by a hammer are a figure of the face");
    float chill PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the figure the melt left unfilled as it set, which lowers it and blunts its seams") USUAL(0.0F, 0.4F);
    float girth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Travel of the sheet over one turn of the roller, 0 where no joint shows") USUAL(0.3F, 1.5F);
    float joint PARAMETER(parameter_unit_meter, -0.002F, 0.002F, "Height of the line the joint of the engraving prints once a turn") USUAL(-0.0001F, 0.0001F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_roller;

typedef struct SUBJECT(light) material_glass_trails {
    material_strands threads MEANING("Threads of glass that run down the face, side by side at their pitch, grooves where their depth lies below 0");
    material_strands drops MEANING("Drops that hang on those threads, one after another along the same pitch, their gap the glass between two");
    float sway PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Standard deviation of a thread from its line") USUAL(0.0F, 0.002F);
    float reach PARAMETER(parameter_unit_meter, 0.001F, 10.0F, "Length over which it strays") USUAL(0.02F, 0.2F);
#ifdef __METAL_VERSION__
    auto operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2>;
#endif
} material_glass_trails;

typedef struct SUBJECT(form) material_glass_ply {
    material_constituent medium MEANING("Glass, interlayer or color of the ply");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Thickness of the ply, 0 for none") USUAL(0.0002F, 0.012F);
} material_glass_ply;

typedef struct SUBJECT(color) material_glass_color {
    material_constituent medium MEANING("Glass the pieces are cut from");
    float share PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Pieces of that glass, over the sum of all shares");
} material_glass_color;

ROWS(material_glass_color);

typedef struct ROLE(substance, 0.5F) SUBJECT(form) material_glass {
    material_solid sheet MEANING("Near ply: its melt, what hangs in it, its cracks and both faces of the pane");
    material_glass_ply plies
        MEANING("Plies behind it in turn, as an interlayer and a second pane, or clear glass under a flash of color. Clear plies in front of a cloudy one color what it sends back")
        [material_glass_plies];
    material_glass_forming forming MEANING("How the maker stretched the melt");
    material_glass_roller roller;
    material_glass_trails trails MEANING("Threads and drops laid on the near face");
    material_face mold MEANING("Form the sheet sagged into in the kiln, which bends both faces alike");
    material_glass_color_rows palette MEANING("Glasses the near ply of a piece is cut from, none for that of the sheet");
    float tint_spread PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Standard deviation between pieces of the logarithm of the light they absorb") USUAL(0.0F, 0.4F);
    float bleed PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside a piece over which fused color thins toward its border, 0 for a cut edge") USUAL(0.0F, 0.004F);
    float rim PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Breadth of the seam or flange along each edge of a piece, 0 for none") USUAL(0.0F, 0.012F);
    float rim_depth PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Further glass light crosses there") USUAL(0.0F, 0.06F);
    uint32_t seed SEED("Draw of the color of a piece");
    uint32_t side PARAMETER(parameter_unit_one, 0, 1, "Face in view: the near one at 0, the far one at 1");
    material_glass_pane pane MEANING("How it stands in the model");
    float cavity PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Gas between a pane laid in front and what stands behind it, 0 where it lies on it") USUAL(0.0F, 0.02F);
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 3>;
    auto dyed(const Surface_state& held) const -> material_constituent;
    auto stacked(const Surface_state held, const float depth) const -> struct Glass_stack;
#endif
    STAGE
} material_glass;

// --- [IN_THE_SHEET]

typedef struct ROLE(finish, 0.2F) SUBJECT(pattern) material_wires {
    material_interlacing net MEANING("Wires rolled into the sheet, as a square net, a welded one or the hexagons of chicken wire");
    packed_float3 color REFLECTANCE("Reflectance of the metal head-on, linear Rec.709");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the metal");
    float anisotropy PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Stretch of a highlight across the round of a wire");
    float depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Depth of the net over the thickness");
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Standard deviation of the distance the rollers dragged the net from its place");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 1> { return {{net.step()}}; }
#endif
    STAGE
} material_wires;

typedef struct ROLE(finish, 0.2F) SUBJECT(light) material_fluorescence {
    packed_float3 color TINT("Light given off over white light of the same energy, linear Rec.709");
    float yield PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Photons given off over photons absorbed") USUAL(0.05F, 0.6F);
    float emission PARAMETER(parameter_unit_micrometer, 0.3F, 1.0F, "Mean wavelength of the light given off") USUAL(0.42F, 0.65F);
    packed_float2 band PARAMETER(parameter_unit_micrometer, 0.0F, 1.0F, "Center of the band that excites it, and its width at half height") USUAL(0.03F, 0.45F);
    float absorption PARAMETER(parameter_unit_per_meter, 0.0F, 1000000.0F, "Light the ions absorb at the center of that band, 0 for a glass that never glows") USUAL(1.0F, 2000.0F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance inside the edge of a piece over which trapped light leaves it") USUAL(0.001F, 0.01F);
    STAGE
} material_fluorescence;

#ifdef __METAL_VERSION__

struct Glass_stack {
    Constituent_mixture body MEANING("Every ply by the way light has through it"){};
    float clouded MEANING("Turns light has lost its way by on one way through the body") = 0.0F;
    float3 tint MEANING("Light absorbed on one way through the clear plies in front of it") = 0.0F;
    float front MEANING("Thickness of those plies") = 0.0F;
    float taken MEANING("Meters later events take that the plies so far did not hold") = 0.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [STRETCHED_MELT]

inline auto material_glass_lines::operator()(const Dual<2> across, const Dual<2> along, const int2 cells, const uint field) const -> Dual<2> {
    constexpr float grouped = 0.2F;
    const int groups = cells.x > 0 ? metal::max(int(metal::rint(grouped * float(cells.x))), 1) : 0;
    const auto drawn_at = [&](const Dual<2> place, const int count, const uint stream) {
        return gradient_noise(branch(field, stream)).tiled(int2(count, cells.y))(Place<2, 2, true>{{{{place, along}}}, metal::float2x2(1.0F), int2(0), 0U, 0U});
    };
    const Dual<2> line = drawn_at(across, cells.x, 1U) * (0.5F * height);
    return spread > 0.0F ? line * exp(drawn_at(across * (groups > 0 ? float(groups) / float(cells.x) : grouped), groups, 2U) * spread - 0.5F * spread * spread) : line;
}

inline auto material_glass_forming::guide(const Surface_location at) const -> Strand_guide {
    const auto spun = [&] {
        const Strand_guide polar = round_guide(at, float2(center));
        return wobble > 0.0F ? polar.steered(rough(at, 0.7F * radius, 1.0F, branch(seed, 1U)) * wobble) : polar;
    };
    return radius > 0.0F ? spun() : straight_guide(at, direction);
}

inline auto material_glass_forming::operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2> {
    const Strand_guide path = guide(at);
    const auto middle = [&] {
        const auto torn = [&] {
            constexpr float2 lip(0.72F, 0.14F);
            constexpr float crispness = 4.5F;
            const Dual<2> jag = rough(at, 0.5F * scar_radius, 0.5F, branch(seed, 2U));
            const Dual<2> away = path.across - (lip.x + jag * lip.y) * scar_radius;
            return max(1.0F - abs(away) * (crispness / scar_radius), 0.0F) * max(0.7F + jag * 0.4F, 0.0F) * scar;
        };
        const auto folded = [&] { return exp(-squared((path.across - radius + rim_width) * (2.0F / rim_width))) * rim; };
        const Dual<2> thinned = bullion * bullion_radius > 0.0F ? exp(-squared(path.across / bullion_radius)) * bullion : Dual<2>();
        return thinned + (scar * scar_radius > 0.0F ? torn() : Dual<2>()) + (rim * rim_width > 0.0F ? folded() : Dual<2>());
    };
    return fold(Steps<material_glass_line_kinds>(), radius > 0.0F ? middle() : Dual<2>(), [&](const uint index, const Dual<2> held) {
        const material_glass_lines own = lines[index];
        const uint field = branch(seed, index + 3U);
        const auto round = [&] {
            const int arcs = own.run > 0.0F ? int(metal::max(metal::rint(math_tau * radius / own.run), 1.0F)) : 0;
            return own(path.across / own.pitch, path.along * float(arcs), int2(0, arcs), field);
        };
        const auto straight = [&] {
            const Repeating_lattice tile = repeating(metal::float2x2(float2(own.pitch, 0.0F), float2(0.0F, own.run)), period.on(at), direction + M_PI_2_F);
            const metal::float2x2 axes = metal::transpose(tile.stated);
            return own(plane_axis(at, axes[0]) / own.pitch, plane_axis(at, axes[1]) * safe_div(1.0F, own.run), tile.cells(), field);
        };
        return own.height * own.pitch > 0.0F ? held + (radius > 0.0F ? round() : straight()) : held;
    });
}

// --- [IMPRESSED_FIGURES]

inline auto material_glass_roller::operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2> {
    const float blunted = chill * safe_div(figure.pitch.x * figure.pitch.x, 16.0F * metal::abs(figure.depth));
    const auto filled_in = with<&field_pressing::depth, &field_pressing::fillet>(figure, figure.depth * (1.0F - chill), figure.fillet + blunted);
    const Dual<2> engraved = filled_in(at, period, figure.corners.first);
    const auto printed = [&] {
        constexpr float breadth = 0.0008F;
        const Repeating_guide turned = straight_guide(at, figure.turn, float2(0.0F, girth), period);
        const Dual<2> across = turned.path.across;
        return mound(across - metal::rint(across.value / turned.step.y) * turned.step.y, breadth, at.footprint()) * joint;
    };
    return girth > 0.0F && joint != 0.0F ? engraved + printed() : engraved;
}

inline auto material_glass_trails::operator()(const Surface_location& at, const Pattern_period period) const -> Dual<2> {
    const auto laid = [&] {
        const Surface_location swayed = sway > 0.0F ? at.moved(float3(bearing(threads.orientation + M_PI_2_F), 0.0F), undulation(at, float3(reach), threads.seed) * sway) : at;
        const Strand_guide path = straight_guide(swayed, 0.0F, period);
        const Dual<2> risen = threads.relief(path);
        const Dual<2> hung = drops.relief(path);
        return metal::min(threads.depth, drops.depth) < 0.0F ? risen + hung : max(risen, hung);
    };
    return threads.active() ? laid() : Dual<2>();
}

// --- [PANE]

inline auto material_glass::spacings() const -> metal::array<shading_pattern_steps, 3> {
    return {
        {roller.figure.steps(),
            grid_steps(float2(0.0F, roller.joint != 0.0F ? roller.girth : 0.0F), roller.figure.turn),
            grid_steps(float2(trails.drops.length + trails.drops.gap, trails.threads.pitch), trails.threads.orientation)}
    };
}

inline auto material_glass::dyed(const Surface_state& held) const -> material_constituent {
    const float4 draw = unit_draws(held.unit.own.element, seed, 1U);
    const Steps<field_rows_limit> colors(palette.count);
    const auto weight = [&](const uint index) { return palette.first[index].share; };
    const float total = fold(colors, 0.0F, [&](const uint index, const float sum) { return sum + weight(index); });
    const auto cut = [&] { return palette.first[weighted_index(colors, draw.x, total, weight)].medium; };
    const material_constituent chosen = (total > 0.0F ? cut() : sheet.matrix).solved();
    const float strength = metal::exp(tint_spread * normal_quantile(draw.y)) * (1.0F - 0.5F * bordering(held, -min(held.edge, 0.0F), bleed).value);
    return strength != 1.0F ? chosen.attenuating(float3(chosen.absorption) * strength, float3(chosen.scattering), chosen.asymmetry) : chosen;
}

[[gnu::always_inline]] inline auto material_glass::stacked(const Surface_state held, const float depth) const -> Glass_stack {
    return by_reference([&]() __attribute__((always_inline)) -> Glass_stack {
        constexpr uint count = material_glass_plies + 1U;
        constexpr float cloudy = 0.25F;
        const float worn = held.surroundings.worn.value;
        const float left = metal::max(depth - (side > 0U ? 0.0F : worn), 0.0F);
        const material_constituent cut = dyed(held);
        const material_constituent near = sheet.zoning.active(left) ? sheet.zoning.dispersed(held, cut, left) : cut;
        return fold(Steps<count>(), Glass_stack{.taken = worn}, [&](const uint index, const Glass_stack before) __attribute__((always_inline)) {
            const uint place = side > 0U ? count - 1U - index : index;
            const material_constituent medium = place > 0U ? plies[place - 1U].medium.solved() : near;
            const float whole = place > 0U ? plies[place - 1U].thickness : depth;
            const float crossed = metal::max(whole - before.taken, 0.0F);
            const float clouded = (1.0F - medium.asymmetry) * crossed * metal::dot(float3(medium.scattering), float3(1.0F / 3.0F));
            const bool covered = clouded >= cloudy && before.clouded < cloudy;
            const Glass_stack below = covered ? Glass_stack{.tint = before.body.absorbed, .front = before.body.share} : before;
            return Glass_stack{below.body.joined(medium, crossed), below.clouded + clouded, below.tint, below.front, metal::max(before.taken - whole, 0.0F)};
        });
    });
}

MEANING("A pane in front of what stands there. A solid ground lies under it as under a coat. A clear one joins it to a single body with the gas between them, its walls as much deeper, and "
        "drops too small to resolve scatter light forward") [[gnu::always_inline]] static inline auto
glazed(const Surface_state held, const Surface_state pane, const float cavity) -> Surface_state {
    return by_reference([&]() __attribute__((always_inline)) -> Surface_state {
        constexpr float bending = 0.3F;
        constexpr float forward = 0.9F;
        constexpr float densest = 0.98F;
        const auto& behind = held.surface;
        const Clear_matter near = Clear_matter::of(pane.surface);
        const Clear_matter far = Clear_matter::of(behind);
        const float sunk = near.thickness + cavity;
        const Dual<2> beads = metric_relief(held.site, held.coat - held.height);
        const auto joined = [&]() __attribute__((always_inline)) {
            const float beyond = far.thickness * behind.opacity;
            const float whole = sunk + beyond;
            const float rate = safe_div(1.0F, whole);
            const auto glass = Constituent_mixture{}.joined(near.medium, near.thickness).joined(far.medium, beyond).settled(0.0F);
            const float filled = rate * (near.thickness + beyond);
            const float misted = densest * behind.coat.a * -expm1(-beads.slope_variance() / (bending * bending));
            const float turned = -rate * metal::log(1.0F - misted);
            const float3 own = filled * float3(glass.scattering);
            return glass.attenuating(filled * float3(glass.absorption), own + turned, metal::mix(glass.asymmetry, forward, safe_div(turned, turned + shading::channel_mean(own))))
                .filling(pane.surface, whole);
        };
        const float clear = 1.0F - behind.opacity * (1.0F - (behind.transmission.a > 0.0F ? far.share : 0.0F));
        const auto solid = with<&shading_surface_properties::transmission, &shading_surface_properties::opacity>(behind, float4(behind.transmission.rgb, 0.0F), 1.0F);
        const auto over = near.medium.over(solid, near.thickness, near.roughness);
        const Dual<2> inside = unit_coverage(held.edge) * float(near.thickness > 0.0F);
        const Dual<2> top = max((metal::isfinite(held.bed.value) ? held.bed : Dual<2>()) + pane.coat + sunk, held.coat);
        const Dual<2> face = mix(held.coat, top, inside);
        const bool fronted = inside.value > 0.5F;
        const Surface_wall first = pane.pieces.wall();
        const bool separated = fronted && clear > 0.5F && cavity > 0.0F && far.thickness * behind.opacity > 0.0F;
        return held.with<&Surface_state::surface,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pieces,
            &Surface_state::cavity,
            &Surface_state::front_glass,
            &Surface_state::drop_slope,
            &Surface_state::drop_index>(phase_mixed(behind, clear > 0.0F ? phase_mixed(over, joined(), clear) : over, inside.value),
            fronted && clear > 0.5F ? face : held.height,
            face,
            fronted ? held.pieces.raised(sunk).cracked(first).cracked(pane.pieces.other_wall(first)) : held.pieces,
            separated ? cavity : held.cavity,
            separated ? near.thickness : held.front_glass,
            separated ? metal::packed_float2(beads.slope) : held.drop_slope,
            separated ? metal::mix(1.0F, behind.coat_ior, behind.coat.a) : held.drop_index);
    });
}

[[gnu::always_inline]] inline auto material_glass::operator()(const Surface_state held) const -> Surface_state {
    const uint piece = held.unit.own.element;
    const bool turned = side > 0U;
    const bool covers = pane == material_glass_pane_cover;
    const auto own = with<&material_glass_forming::seed>(forming, forming.seed ^ piece);
    const float depth = sheet.thickness + (rim > 0.0F ? unit_coverage(-held.edge - rim, 0.5F * rim).value * rim_depth : 0.0F);
    const float share = safe_div(depth, fold(Steps<material_glass_plies>(), depth, [&](const uint index, const float sum) { return sum + plies[index].thickness; }));
    const auto formed = [&](const Surface_state& at) __attribute__((always_inline)) {
        const Glass_stack stack = stacked(at, depth);
        const float thickness = stack.body.share;
        const float drawn = forming.radius > 0.0F ? math_tau * own.guide(at.stock).along.value + M_PI_2_F : forming.direction;
        material_solid body =
            with<&material_solid::matrix, &material_solid::zoning, &material_solid::thickness>(sheet, thickness > 0.0F ? stack.body.settled(0.0F) : sheet.matrix, material_zoning{}, thickness);
        each(Steps<material_solid_inclusions>(), [&](const uint index) {
            const material_inclusions hung = body.inclusions[index];
            const float2 within = share * float2(hung.shallowest, hung.deepest);
            const float2 span = turned ? 1.0F - within.yx : within;
            body.inclusions[index] = with<&material_inclusions::direction, &material_inclusions::shallowest, &material_inclusions::deepest>(hung, hung.direction + drawn, span.x, span.y);
        });
        each(Steps<2U>(turned ? 2U : 0U), [&](const uint index) {
            const material_face opposite = sheet.faces[1U - index];
            body.faces[index] = opposite;
        });
        const Dual<2> figure = roller(at.stock, at.period) + own(at.stock, at.period) + trails(at.stock, at.period);
        const Surface_state made = body.formed(at, turned ? Dual<2>() : figure);
        const auto thickened = [&]() __attribute__((always_inline)) { return material_constituent::of(made.surface).filling(made.surface, metal::max(made.surface.thickness + figure.value, 0.0F)); };
        const auto shown = turned && figure.value != 0.0F ? thickened() : made.surface;
        const auto cased = stack.front > 0.0F ? overlaid(shown, metal::exp(-2.0F * stack.tint), shown.ior, body.faces[0].roughness, stack.front) : shown;
        return made.with<&Surface_state::surface, &Surface_state::height>(cased, made.height - stack.front).raised(mold(at.stock, branch(mold.seed, 1U)));
    };
    const Surface_state bare = covers ? held.with<&Surface_state::height, &Surface_state::coat, &Surface_state::pieces>(Dual<2>(), Dual<2>(), Surface_pieces{}) : held;
    const Surface_state made = sheet.cleaved(piece > 0U && forming.radius > 0.0F ? bare.with<&Surface_state::stock>(held.unit.within * wall_axes) : bare, formed);
    const Surface_state whole = made.with<&Surface_state::stock, &Surface_state::surface, &Surface_state::pieces>(
        held.stock, pane == material_glass_pane_sheet ? sheeted(made.surface) : made.surface, piece > 0U ? made.pieces.parted(held.unit.piece(held.edge)) : made.pieces);
    return covers ? glazed(held, whole, cavity) : whole;
}

// --- [IN_THE_SHEET]

[[gnu::always_inline]] static inline auto behind_glass(const Surface_state held, const float depth, const shading_surface_properties body, const Dual<2> area, const uint kind) -> Surface_state {
    const float below = metal::max(metal::mix(-held.surroundings.worn.value, held.surface.thickness, depth), 0.0F);
    return immersed(held, body, Clear_matter::of(held.surface), below, area, kind);
}

[[gnu::always_inline]] inline auto material_wires::operator()(const Surface_state held) const -> Surface_state {
    const auto meshed = [&]() __attribute__((always_inline)) {
        const float reach = 13.0F * net.ways.first[0].pitch;
        const Dual<2> dragged = material_roughness{.amplitude = stray, .wavelength = reach, .hurst = 2.0F, .ductility = 1.0F}(held.stock, net.seed);
        const Interlacing_sample seen = net(held.stock.moved(float3(1.0F, 1.0F, 0.0F), dragged), held.period);
        const auto wire = with<&shading_surface_properties::anisotropy>(
            material_constituent{.color = color, .metalness = 1.0F, .roughness = roughness}.surface(held.surface), raster_moment(held.stock, seen.heading) * -anisotropy);
        return behind_glass(held, depth, wire, seen.area, material_glass_constituent_wire);
    };
    return net.ways.count > 0U ? meshed() : held;
}

[[gnu::always_inline]] inline auto material_fluorescence::operator()(const Surface_state held) const -> Surface_state {
    const auto glowing = [&]() __attribute__((always_inline)) {
        const auto& surface = held.surface;
        const float index = metal::max(surface.ior, 1.0F);
        const float cone = 1.0F - metal::sqrt(metal::max(1.0F - 1.0F / (index * index), 0.0F));
        const float lost = 1.0F - material_constituent::of(surface).transmitted(surface.thickness).a;
        const float facing = 0.5F * metal::mix(cone, 1.0F, lost);
        const float2 half_extent = float3(held.unit.half_extent).xy;
        const float gathered = metal::all(metal::isfinite(half_extent)) && reach > 0.0F ? half_extent.x * half_extent.y / ((half_extent.x + half_extent.y) * reach) : 0.0F;
        const float edging = (1.0F - 2.0F * facing) * gathered * bordering(held, -min(held.edge, 0.0F), reach).value;
        const float strongest = metal::max3(color.x, color.y, color.z);
        const float returned = yield * band.x / emission * -expm1(-absorption * surface.thickness) * (facing + edging) * strongest;
        return with<&shading_surface_properties::fluorescence, &shading_surface_properties::fluorescence_band>(surface, float4(float3(color) / strongest, metal::saturate(returned)), float2(band));
    };
    return absorption * yield > 0.0F ? held.with<&Surface_state::surface>(glowing()) : held;
}

#endif
