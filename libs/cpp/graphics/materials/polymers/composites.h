#pragma once

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layup.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/weave.h"
#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/impressions.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/coverage.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/symmetry.h"
#include "graphics/shading/light/optics.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "graphics/shading/surfaces/properties.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REINFORCEMENT]

typedef struct ROLE(substance, 0.3F) material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a dry mass of the fibers, linear Rec.709");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a bundle's slope against the face, which makes it flash alone") USUAL(0.0F, 0.1F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles") USUAL(0.0F, 0.3F);
    float tow_pitch PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the fine fiber packets across a bundle");
    float tow_rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of fiber packets above the pressed bundle");
#ifdef __METAL_VERSION__
    auto crown() const -> float { return chips.depth * metal::exp2(chips.depth_spread) + tow_rise + tilt * chips.width; }

    auto pressed(const Surface_state held) const -> Cloth_layer;
#endif
    STAGE
} material_chips;

typedef struct material_honeycomb {
    float cell PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between opposite walls of a cell") USUAL(0.003F, 0.0128F);
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the paper or foil, doubled where two ribbons are glued") USUAL(0.00002F, 0.0002F);
    packed_float3 color COLOR("Color of that paper or foil, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Paper at 0, bare foil at 1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a wall");
    float dimpling PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth a thin skin sinks between the walls as it cures") USUAL(0.0F, 0.00004F);
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height the adhesive climbs the walls from each skin") USUAL(0.0F, 0.002F);
#ifdef __METAL_VERSION__
    auto cells(const Pattern_period period) const -> Repeating_pattern;
    auto dimpled(const Surface_location at, const Pattern_period period) const -> Dual<2>;
    auto cut(const Surface_state held, const float depth, const material_constituent adhesive) const -> Surface_state;
#endif
} material_honeycomb;

// --- [PLATE]

typedef struct ROLE(substance, 0.3F) material_composite {
    material_layup layup MEANING("Sheets of the cloth, mats of the chopped bundles and cores, with the cured resin between them");
    material_weave cloth MEANING("Tows and draft of the sheets");
    material_chips chopped MEANING("Bundles of the mats");
    material_honeycomb core;
    material_constituent resin MEANING("Resin that fills the plate, as light crosses it");
    float fiber_volume PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of a ply that is fiber, the rest resin") USUAL(0.15F, 0.65F);
    float cover PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean depth of resin over the highest tow") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of that depth over its mean, starving tows where it falls below 0") USUAL(0.0F, 0.8F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between places rich and poor in resin") USUAL(0.005F, 0.1F);
    float shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Share of its depth the resin loses as it cures, so that tows print through") USUAL(0.01F, 0.08F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the cured face");
    material_marks pinholes MEANING("Holes air left in that face, crowding at the corners between tows");
    material_packing air MEANING("Bubbles caught in the resin, seen through a clear face and opened by a cut");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<Pattern_steps, 2>;
#endif
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

struct Tow_section {
    Dual<2> area;
    float3 axis;
    uint number;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [WETTING]

static inline auto wetted_fibers(const float3 dry, const material_fiber fiber, const float index, const float load, const float3 ground) -> float3 {
    const auto turned = [&](const float outside) {
        const float ratio = fiber.ior / outside;
        return 8.0F * M_1_PI_F * load / fiber.diameter * mean_dielectric_fresnel(metal::max(ratio, 1.0F / ratio));
    };
    return kubelka_munk_reflectance(turned(1.0F) * kubelka_munk_ratio(dry), float3(turned(index)), ground);
}

static inline auto cut_fibers(const material_fiber fiber, const float3 color, const Surface_location at, const float3 axis, const float roughness) -> metal_surface_properties {
    const float packing = 0.5F * fiber.roundness * fiber.roundness;
    const auto exposed = Cloth_sample::lying(fiber, color, axis * surface_axes(at), float3(0.0F, 0.0F, 1.0F), 0.0F, packing, 0U).lit(dielectric_surface());
    return with<&metal_surface_properties::roughness, &metal_surface_properties::thin_wall>(beneath(exposed, color), metal::max(exposed.roughness, roughness), 0.0F);
}

// --- [CHOPPED_FIBERS]

inline auto material_chips::pressed(const Surface_state held) const -> Cloth_layer {
    const Strand_sample sample = chips.sampled<material_strand_visits / 2U>(straight_guide(held.stock, 0.0F, held.period), fiber);
    const float cover = sample.coverage();
    const float resolved = sample.order > 0.0F ? frequency_clamp(metal::length(sample.offset().slope) / chips.width) : 0.0F;
    const float2 draw = normal_quantile(unit_draws(sample.element, 1U).xyz).xy;
    const auto towed = [&] {
        const Dual<2> phase = sample.offset() / tow_pitch;
        const Dual<2> seen = sample.order > 0.0F ? frequency_clamp(length(gradient(phase))) : 0.0F;
        const float power = 0.5F * M_PI_F * M_PI_F * tow_rise * tow_rise * cover;
        const Dual<2> spread = sample.order > 0.0F ? hidden(phase, power, seen.value) : held.stock.hidden(power / (tow_pitch * tow_pitch));
        return (0.5F + 0.5F * seen * cospi(phase * 2.0F)) * (tow_rise * sample.area()) + spread;
    };
    const Dual<2> packets = tow_pitch * tow_rise * cover > 0.0F ? towed() : Dual<2>();
    const Dual<2> tilted = sample.offset() * (tilt * resolved * draw.x) * sample.area();
    const Dual<2> rise = sample.height + sample.texture.rise.field() + packets + tilted;
    const float2 lean = metric_relief(held.stock, rise).slope;
    const float2 run = metric_relief(held.stock, sample.run()).slope * sample.half_length;
    const float2 way = run + safe_div(sample.texture.drift, cover) * float2(-run.y, run.x);
    const float standing = sample.half_length > 0.0F ? metal::sqrt(metal::saturate(1.0F - metal::length_squared(run))) : 0.0F;
    const float3 axis = safe_normalize(float3(way, metal::dot(way, lean) + standing));
    const float3 dyed = float3(color) * lognormal(shade * resolved, draw.y) * metal::exp(safe_div(sample.texture.tone, cover));
    const Cloth_sample laid = Cloth_sample::lying(fiber, dyed, axis, metal::normalize(float3(-lean, 1.0F)), 0.0F, 0.5F * fiber.roundness * fiber.roundness, sample.element);
    const auto surface = with<&metal_surface_properties::opacity>(laid.lit(held.surface), 1.0F);
    return {
        held.raised(rise + hidden(sample.texture.spread) + held.stock.hidden(tilt * tilt * cover, resolved))
            .with<&Surface_state::surface, &Surface_state::element>(surface, cover > 0.5F ? sample.element : held.element),
        sample.area()
    };
}

inline auto material_chips::operator()(const Surface_state held) const -> Surface_state {
    const Cloth_layer layer = pressed(held);
    const float share = layer.opacity.value;
    return layer.state.with<&Surface_state::surface, &Surface_state::constituent>(phase_mixed(held.surface, layer.state.surface, share), share > 0.5F ? 1U : held.constituent);
}

// --- [HONEYCOMB]

static inline auto in_plane(const Surface_location at) -> Dual_vector<2, 2> { return {{{plane_axis(at, float2(1.0F, 0.0F)), plane_axis(at, float2(0.0F, 1.0F))}}}; }

inline auto material_honeycomb::cells(const Pattern_period period) const -> Repeating_pattern {
    return repeating(shading_symmetry{}, metal::float2x2(float2(cell, 0.0F), cell * bearing(M_PI_F / 3.0F)), period);
}

inline auto material_honeycomb::dimpled(const Surface_location at, const Pattern_period period) const -> Dual<2> {
    constexpr float mean = 0.302F;
    constexpr float steepness = 1.21F;
    const auto sunk = [&] {
        const float radius = 0.5F * cell;
        const float seen = frequency_clamp(at.footprint() / cell);
        const auto offset = in_plane(at) - cells(period).nearest(float2(0.0F), at.point.xy).origin;
        const Dual<2> inside = max(1.0F - length_squared(offset) * (1.0F / (radius * radius)), 0.0F);
        const float slope = dimpling / radius;
        return (squared(inside) * seen + mean * (1.0F - seen)) * -dimpling + at.hidden(steepness * slope * slope, seen);
    };
    return dimpling * cell > 0.0F ? sunk() : Dual<2>();
}

inline auto material_honeycomb::cut(const Surface_state held, const float depth, const material_constituent adhesive) const -> Surface_state {
    constexpr float mean_sheets = 4.0F / 3.0F;
    constexpr float mean_reach = 0.446F;
    constexpr float steepness = 1.2F;
    constexpr float shallowest = 0x1p-10F;
    constexpr float glued = 0.75F;
    const Surface_location at = held.stock;
    const float2 row = bearing(M_PI_F / 3.0F);
    const float3 outward = at.normal();
    const auto place = in_plane(at);
    const Pattern_cell found = cells(held.period).cell(float2(0.0F), at.point.xy);
    const auto offset = place - found.middle;
    const float half_wall = 0.5F * wall * (metal::abs(found.wall.x) > glued ? 2.0F : 1.0F);

    const Dual<2> below(-at.point.z, float2(-at.dx.z, -at.dy.z));
    const Dual<2> climbed = fillet > 0.0F ? fillet * squared(max(1.0F - min(below, depth - below) / fillet, 0.0F)) : Dual<2>();
    const Dual<2> open = found.distance(place) - half_wall;
    const Dual<2> foil = shape_coverage(open);
    const Dual<2> solid = shape_coverage(open - climbed);

    const auto reached = [&](const float2 facing) {
        const float rate = -metal::dot(outward.xy, facing);
        const float side = metal::copysign(1.0F, rate);
        return side * rate > shallowest ? (0.5F * cell - dot(offset, side * facing)) * (side / rate) : Dual<2>(INFINITY);
    };
    const Dual<2> across = min(reached(float2(1.0F, 0.0F)), min(reached(row), reached(float2(row.x, -row.y))));
    const float bottom = outward.z > shallowest ? metal::max(depth - below.value, 0.0F) / outward.z : 2.0F * cell;
    const Dual<2> behind = min(across, Dual<2>(bottom));
    const float seen = frequency_clamp(at.footprint() / cell);
    const float share = metal::min(2.0F * mean_sheets * wall / cell, 1.0F);
    const Dual<2> hollow = (1.0F - solid) * behind * seen + mean_reach * cell * (1.0F - share) * (1.0F - seen);
    const auto paper = with<&metal_surface_properties::conductor>(dielectric_surface(float3(color), roughness), float4(float3(color), metalness));
    const float bead = safe_div(solid.value - foil.value, solid.value) * seen;
    const auto walled = bead > 0.0F ? phase_mixed(paper, adhesive.surface(), bead) : paper;
    return held
        .with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(
            walled, found.own.key(0U, held.element).x, held.local_visibility * (1.0F - fiber_horizon(hollow.value, cell)))
        .raised(at.hidden(steepness * (1.0F - share), seen) - hollow);
}

// --- [TOWS]

static inline auto pressed_tows(const material_weave& cloth) -> float2 {
    return float2(cloth.warp.yarn.diameter, cloth.weft.yarn.diameter) * metal::sqrt(1.0F - float2(cloth.warp.compression, cloth.weft.compression));
}

static inline auto tow_breadths(const material_weave& cloth) -> float2 {
    const float2 round(cloth.warp.yarn.diameter, cloth.weft.yarn.diameter);
    return metal::min(round * metal::rsqrt(1.0F - float2(cloth.warp.compression, cloth.weft.compression)), float2(cloth.warp.pitch, cloth.weft.pitch));
}

static inline auto weft_shows(const material_weave& cloth, const float2 at) -> bool {
    const float2 pitch(cloth.warp.pitch, cloth.weft.pitch);
    const float2 cell = metal::floor(at / pitch);
    const bool2 within = metal::abs(at - (cell + 0.5F) * pitch) < 0.5F * tow_breadths(cloth);
    return cloth.ground(cell) ? !within.x : within.y;
}

static inline auto tow_crown(const material_weave& cloth) -> float {
    const float2 pressed = pressed_tows(cloth);
    const float strain = cloth.warp.crimp + cloth.weft.crimp;
    const float2 crimps = strain > 0.0F ? float2(cloth.warp.crimp, cloth.weft.crimp) / strain : float2(0.5F);
    const float2 tops = 0.5F * (crimps * (pressed.x + pressed.y) + pressed);
    return metal::max(tops.x, tops.y);
}

static inline auto tow_section(const material_weave& cloth, const Surface_location at, const Dual<2> rise, const float thickness, const int side) -> Tow_section {
    const float2 pitch(cloth.warp.pitch, cloth.weft.pitch);
    const float2 pressed = pressed_tows(cloth);
    const float2 facing = side == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
    const Dual<2> across = plane_axis(at, facing);
    const Dual<2> along = plane_axis(at, facing.yx) / pitch[1 - side] - 0.5F;
    const float number = metal::floor(across.value / pitch[side]);
    const float first = metal::floor(along.value);
    const auto lifted = [&](const float other) { return cloth.ground(side == 0 ? float2(number, other) : float2(other, number)) == (side == 0) ? 1.0F : -1.0F; };
    const float2 ends(lifted(first), lifted(first + 1.0F));
    const Dual<2> level = mix(ends.x, ends.y, 0.5F - 0.5F * cospi(along - first));
    const float height = 0.5F * thickness * safe_div(pressed[side], pressed.x + pressed.y);
    const float width = 0.5F * tow_breadths(cloth)[side];
    const auto lens = [&] {
        const Dual<2> beside = (across - (number + 0.5F) * pitch[side]) / width;
        const Dual<2> above = (rise - level * (0.5F * thickness - height)) / height;
        const float seen = frequency_clamp(at.footprint() / (2.0F * height));
        return shape_coverage(squared(beside) + squared(above) - 1.0F) * seen + M_PI_F * width * height / (pitch[side] * thickness) * (1.0F - seen);
    };
    return {metal::min(height, width) > 0.0F ? lens() : Dual<2>(), float3(facing.yx, 0.0F), as_type<uint>(int(number)) * 2U + uint(side)};
}

static inline auto between_tows(const float2 pitch) {
    return [pitch](const Surface_location at) {
        const auto along = [&](const int axis) {
            const Dual<2> turns = in_plane(at)[axis] / pitch[axis];
            const float width = metal::length(turns.slope);
            return 1.0F + cospi(2.0F * turns) * (4.0F / 3.0F * frequency_clamp(width)) + cospi(4.0F * turns) * (1.0F / 3.0F * frequency_clamp(2.0F * width));
        };
        return along(0) * along(1);
    };
}

// --- [PLATE]

inline auto material_composite::spacings() const -> metal::array<Pattern_steps, 2> {
    const float2 repeat = float2(cloth.ground.repeat()) * float2(cloth.warp.pitch, cloth.weft.pitch);
    const Pattern_steps weave{float2(repeat.x, 0.0F), float2(0.0F, repeat.y), layup.laid(0U, layup.whole()).turn};
    const Pattern_steps comb{float2(core.cell, 0.0F), core.cell * bearing(M_PI_F / 3.0F), 0.0F};
    return {{layup.holds(material_ply_body_sheet) ? weave : Pattern_steps{}, layup.holds(material_ply_body_core) ? comb : Pattern_steps{}}};
}

[[gnu::always_inline]] inline auto material_composite::operator()(const Surface_state held) const -> Surface_state {
    constexpr float tilted = 0x1p-6F;
    constexpr float finest = 1.0e-6F;
    const Surface_location at = held.stock;
    const float2 tows(cloth.warp.pitch, cloth.weft.pitch);
    const Ply_stack stack = layup.whole();
    const Laid_ply first = layup.laid(0U, stack);
    const bool woven = first.ply.body == material_ply_body_sheet && stack.depth > 0.0F && metal::max(cloth.warp.yarn.diameter, cloth.weft.yarn.diameter) > 0.0F;
    const bool bundled = first.ply.body == material_ply_body_mat && chopped.chips.active();
    const bool aired = air.volume * air.grading.coarsest() > 0.0F;
    const auto matrix = layup.adhesive.surface();
    const auto wet = [&](const float3 dry, const material_fiber fiber, const float load) { return wetted_fibers(dry, fiber, resin.index(), load, float3(layup.adhesive.color)); };
    const auto scattered = [&](const float coarsening, const float density, const uint seed) {
        const float scale = metal::exp2(coarsening);
        return with<&material_chips::chips>(chopped,
            with<&material_strands::length, &material_strands::width, &material_strands::density, &material_strands::seed>(
                chopped.chips, chopped.chips.length * scale, chopped.chips.width * scale, density, seed));
    };
    const auto reinforce = [&](thread Cloth_layer& laid, const bool sheet, const float coarsening, const float density, const uint seed)
                               __attribute__((noinline)) { laid = sheet ? cloth.woven<true>(laid.state) : scattered(coarsening, density, seed).pressed(laid.state); };

    const auto faced = [&](const float sanded) -> Surface_state {
        constexpr float silvered = 0.5F;
        const Surface_state raw = held.with<&Surface_state::height>(held.coat);
        const Surface_location site = first.seat(at);
        const float crown = woven ? tow_crown(cloth) : bundled ? chopped.crown() : 0.0F;
        const Surface_state bed =
            raw.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(matrix, 0U, branch(raw.element ^ layup.seed, 0U)).raised(Dual<2>(sanded - crown));
        const auto laid = [&] {
            Cloth_layer layer{raw.with<&Surface_state::stock>(site), 0.0F};
            reinforce(layer, woven, first.ply.coarsening, chopped.chips.density, chopped.chips.seed);
            return Cloth_layer{layer.state.raised(Dual<2>(sanded)), layer.opacity};
        };
        const Cloth_layer fibers = woven || bundled ? laid() : Cloth_layer{bed, 0.0F};
        const float share = fibers.opacity.value;
        const Dual<2> crest = woven ? mix(bed.height, fibers.state.height, fibers.opacity, 1.0F) : fibers.state.height;

        const auto holed = [&] {
            constexpr float most = 64.0F / 9.0F;
            return woven ? pinholes.landed(site, 0.0F, between_tows(tows), most) : pinholes.landed(site);
        };
        const Impression holes = pinholes.active() && sanded <= 0.0F ? holed() : Impression{};
        const bool uneven = cover * unevenness * reach > 0.0F && sanded <= 0.0F;
        const Dual<2> poured = uneven ? 1.0F + unevenness * undulation(site, float3(reach), branch(held.element ^ layup.seed, ~1U)) : Dual<2>(1.0F);
        const Dual<2> level = raw.height + crown + cover * poured + holes.rise;
        const Dual<2> top = sanded > 0.0F ? min(crest, level) : crest;
        const Dual<2> depth = level - top;
        const Dual<2> filled = shape_coverage(-depth);
        const float submersion = metal::max(depth.value, 0.0F);

        const auto bubbled = [&] {
            const float critical = 1.0F / metal::max(resin.index(), 1.0F);
            const float ring = 1.0F - critical * critical;
            const auto caught = [&](const Dual<2> over, const Boolean_element<2> pocket) {
                const Dual<2> rim = length(pocket.local);
                return over + (1.0F - over) * (shape_coverage(rim - 1.0F) - shape_coverage(rim - critical));
            };
            const auto merged = [&](const Dual<2> over, const Dual<2> found, const Boolean_level sieve) { return over + (1.0F - over) * (found * sieve.seen + sieve.covered() * ring); };
            const float largest = air.grading.coarsest();
            const Boolean_model law{.share = 1.5F * air.volume * (cover + crown) / air.grading.diameter(), .size = largest, .least = air.grading.finest() / largest, .levels = 2U};
            return boolean_fold<2>(law, site, branch(air.seed, 1U), Dual<2>(), caught, merged);
        };
        const float trapped = aired ? bubbled().value : 0.0F;

        const material_fiber fiber = !woven ? chopped.fiber : weft_shows(cloth, site.point.xy) ? cloth.weft.yarn.fiber : cloth.warp.yarn.fiber;
        const auto exposed = with<&metal_surface_properties::opacity, &metal_surface_properties::thin_wall>(fibers.state.surface, 1.0F, 0.0F);
        const auto soaked = beneath(exposed, wet(exposed.base.rgb, fiber, fiber_volume * first.ply.depth()));
        const auto embedded = phase_mixed(bed.surface, soaked, share);
        const auto seen = trapped > 0.0F ? phase_mixed(embedded, metallic_beneath(embedded, float3(1.0F), silvered, 0.0F), trapped) : embedded;
        const float polish = sanded > 0.0F ? layup.adhesive.roughness : roughness;
        const auto starved = phase_mixed(bed.surface, sanded > 0.0F ? soaked : exposed, share);
        const Dual<2> cured = mix(top, level - shrinkage * depth, filled);
        const Dual<2> dimples = layup.holds(material_ply_body_core) ? core.dimpled(at, held.period) : Dual<2>();
        const float shadow = holes.pressed.value * fiber_horizon(holes.rise.value, pinholes.size);
        return fibers.state.with<&Surface_state::surface,
            &Surface_state::stock,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pores,
            &Surface_state::constituent,
            &Surface_state::element,
            &Surface_state::local_visibility>(phase_mixed(starved, submerged(seen, resin, polish, submersion), filled.value),
            at,
            top + dimples,
            cured + dimples,
            max(raw.pores, 1.0F - filled),
            share > 0.5F ? 1U : 0U,
            share > 0.5F ? fibers.state.element : bed.element,
            metal::mix(raw.local_visibility, fibers.state.local_visibility, share) * (1.0F - shadow));
    };

    const auto sawn = [&](const Dual<2> below) -> Surface_state {
        constexpr float packing = 0.7F;
        constexpr float fullest = 0.95F;
        const Aggregate_sample pore = aired ? air.pores(at) : Aggregate_sample{};
        const Dual<2> open = aired ? pore.occupied_share() : Dual<2>();
        const auto stacked = [&](const Laid_ply ply, const Surface_state before) -> Surface_state {
            const Surface_state body = before.with<&Surface_state::surface, &Surface_state::constituent>(matrix, 0U);
            const float2 repeat = ply.index > 0U ? (tows + float2(chopped.chips.length, chopped.chips.width)) * unit_draws(before.element, 4U).xy : float2(0.0F);
            const Surface_location seat{before.stock.point + float3(repeat, 0.0F), before.stock.dx, before.stock.dy, before.stock.curvature};
            const float load = fiber_volume * stack.depth;
            const Dual<2> above(seat.point.z, float2(seat.dx.z, seat.dy.z));
            const auto sheet = [&] {
                const Dual<2> rise = above + 0.5F * ply.ply.thickness;
                return fold(Steps<2U>(), body, [&](const uint side, const Surface_state crossed) {
                    const material_yarn yarn = side == 0U ? cloth.warp.yarn : cloth.weft.yarn;
                    const Tow_section found = tow_section(cloth, seat, rise, ply.ply.thickness, int(side));
                    const auto face = cut_fibers(yarn.fiber, wet(float3(yarn.color), yarn.fiber, load), seat, found.axis, layup.adhesive.roughness);
                    return crossed.replaced(face, found.area, 1U).with<&Surface_state::element>(found.area.value > 0.5F ? branch(body.element, found.number) : crossed.element);
                });
            };
            const auto mat = [&] {
                Cloth_layer layer{body.with<&Surface_state::stock>(seat), 0.0F};
                reinforce(layer, false, ply.ply.coarsening, -metal::log(1.0F - metal::min(fiber_volume / packing, fullest)), body.element);
                const auto bare = layer.state.surface;
                const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::thin_wall>(
                    beneath(bare, wet(bare.base.rgb, chopped.fiber, load)), metal::max(bare.roughness, layup.adhesive.roughness), 0.0F);
                const Dual<2> taken = layer.opacity * shape_coverage(above);
                return body.replaced(face, taken, 1U).with<&Surface_state::element>(taken.value > 0.5F ? layer.state.element : body.element);
            };
            const auto pitted = [&](const Surface_state cured) {
                return cured.replaced(matrix, open, 2U)
                    .with<&Surface_state::pores, &Surface_state::local_visibility>(max(cured.pores, open), cured.local_visibility * (1.0F - 0.5F * open.value))
                    .raised(pore.relief);
            };
            switch (ply.ply.body) {
            case material_ply_body_sheet:
                return pitted(metal::min(tows.x, tows.y) > 0.0F ? sheet() : body);
            case material_ply_body_mat:
                return pitted(chopped.chips.active() ? mat() : body);
            case material_ply_body_core:
                return core.cut(before, ply.ply.thickness, layup.adhesive).with<&Surface_state::constituent>(3U);
            }
        };
        return layup.cut(held, 0U, stacked, below).with<&Surface_state::stock>(at);
    };

    const Dual<2> below(-at.point.z, float2(-at.dx.z, -at.dy.z));
    const bool bare = first.ply.body == material_ply_body_core;
    const bool molded = metal::length(below.slope) <= tilted * at.footprint() && below.value <= cover + 0.5F * first.ply.thickness;
    return stack.depth > 0.0F && (bare || !molded) ? sawn(bare ? below : below - cover) : faced(below.value > finest ? below.value : 0.0F);
}

#endif
