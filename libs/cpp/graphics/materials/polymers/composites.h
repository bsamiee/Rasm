#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/textiles/fibers.h"
#include "graphics/materials/textiles/weave.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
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

typedef enum __attribute__((enum_extensibility(closed))) material_composite_constituent : uint32_t {
    material_composite_constituent_resin,
    material_composite_constituent_bubble MEANING("As material_inclusions names one"),
    material_composite_constituent_fiber,
    material_composite_constituent_core
} material_composite_constituent;

ROWS(material_constituent);

// --- [REINFORCEMENT]

typedef struct SUBJECT(form) material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a dry mass of the fibers, linear Rec.709");
    float tilt PARAMETER(parameter_unit_radian, 0.0F, 0.5F, "Standard deviation of a bundle's slope against the face, which makes it flash alone") USUAL(0.0F, 0.1F);
    float shade PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of tone between bundles") USUAL(0.0F, 0.3F);
    float tow_pitch PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Distance between the fine fiber packets across a bundle");
    float tow_rise PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Height of fiber packets above the pressed bundle");
#ifdef __METAL_VERSION__
    auto crown() const -> float { return chips.depth * metal::exp2(chips.depth_spread) + tow_rise + tilt * chips.width; }

    auto pressed(const Surface_state& held) const -> Cloth_layer;
#endif
} material_chips;

typedef struct SUBJECT(form) material_honeycomb {
    float cell PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Distance between opposite walls of a cell") USUAL(0.003F, 0.0128F);
    float wall PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the paper or foil, doubled where two ribbons are glued") USUAL(0.00002F, 0.0002F);
    packed_float3 color COLOR("Color of that paper or foil, linear Rec.709");
    float metalness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Paper at 0, bare foil at 1");
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of a wall");
    float dimpling PARAMETER(parameter_unit_meter, 0.0F, 0.001F, "Depth a thin skin sinks between the walls as it cures") USUAL(0.0F, 0.00004F);
    float fillet PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height the adhesive climbs the walls from each skin") USUAL(0.0F, 0.002F);
#ifdef __METAL_VERSION__
    [[gnu::always_inline]] auto cells(const Pattern_period period) const -> Repeating_pattern {
        return repeating(shading_symmetry{}, metal::float2x2(float2(cell, 0.0F), cell * bearing(M_PI_F / 3.0F)), period);
    }

    auto dimpled(const Surface_location& at, const Pattern_period period) const -> Dual<2>;
    auto cut(const Surface_state& held, const float depth, const material_constituent& adhesive) const -> Surface_state;
#endif
} material_honeycomb;

// --- [PLATE]

typedef struct ROLE(substance, 0.3F) SUBJECT(form) material_composite {
    material_layup layup MEANING("Sheets of the cloth, mats of the chopped bundles, cores of the comb and fills, with the cured resin between them");
    material_weave cloth MEANING("Tows and draft of the sheets");
    material_chips chopped MEANING("Bundles of the mats");
    material_honeycomb core;
    material_constituent_rows substances MEANING("Matter of the fills, each naming one: a gelcoat, a skin coat, a core of foam");
    material_constituent resin MEANING("Resin that fills the plate, as light crosses it");
    float fiber_volume PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of a ply that is fiber, the rest resin") USUAL(0.15F, 0.65F);
    float cover PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean depth of resin over the highest tow") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of that depth over its mean, starving tows where it falls below 0") USUAL(0.0F, 0.8F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between places rich and poor in resin") USUAL(0.005F, 0.1F);
    float shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Share of its depth the resin loses as it cures, so that tows print through, the less the thicker a gelcoat lies over them")
        USUAL(0.01F, 0.08F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the cured face");
    material_marks pinholes MEANING("Holes air left in that face, crowding at the corners between tows");
    material_packing air MEANING("Bubbles caught in the resin, seen through a clear face and opened by a cut");
#ifdef __METAL_VERSION__
    auto spacings() const -> metal::array<shading_pattern_steps, 2>;
#endif
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Tow_section {
    Dual<2> area;
    float3 axis;
    uint number;
};

struct Tow_lay {
    float2 pitch MEANING("Meters from one tow to the next, of the warp and of the weft");
    float2 thickness MEANING("Of a tow where a crossing presses it");
    float2 breadth;
    float crown MEANING("Meters the highest tow stands over the middle of the cloth");

    static auto of(const material_weave& cloth) -> Tow_lay {
        const metal::float4x2 tows = metal::transpose(metal::float2x4(cloth.warp.form(), cloth.weft.form()));
        const float2 pitch(cloth.warp.pitch, cloth.weft.pitch);
        const float2 tops = 0.5F * (thread_bending(tows[2]) * (tows[1].x + tows[1].y) + tows[1]);
        return {pitch, tows[1], metal::min(tows[0], pitch), metal::max(tops.x, tops.y)};
    }

    auto weft_shows(const material_weave& cloth, const float2 at) const -> bool {
        const float2 cell = metal::floor(at / pitch);
        const bool2 within = metal::abs(at - (cell + 0.5F) * pitch) < 0.5F * breadth;
        return cloth.ground(cell) ? !within.x : within.y;
    }

    auto gaps(const Surface_location& at) const -> Dual<2> {
        const auto along = [&](const int axis) __attribute__((always_inline)) {
            const Dual<2> turns = in_plane(at)[axis] / pitch[axis];
            const float width = metal::length(turns.slope);
            const float broad = frequency_clamp(width);
            const float fine = frequency_clamp(2.0F * width);
            const Dual<2> gap = 1.0F + cospi(2.0F * turns);
            return (1.0F - broad) + gap * ((broad - fine) + (2.0F / 3.0F * fine) * gap);
        };
        return along(0) * along(1);
    }

    auto section(const material_weave& cloth, const Surface_location& at, const Dual<2> rise, const float depth, const int side) const -> Tow_section {
        const float2 facing = side == 0 ? float2(1.0F, 0.0F) : float2(0.0F, 1.0F);
        const Dual<2> across = plane_axis(at, facing);
        const Dual<2> along = plane_axis(at, facing.yx) / pitch[1 - side] - 0.5F;
        const float number = metal::floor(across.value / pitch[side]);
        const float first = metal::floor(along.value);
        const auto lifted = [&](const float other) { return cloth.ground(side == 0 ? float2(number, other) : float2(other, number)) == (side == 0) ? 1.0F : -1.0F; };
        const float2 ends(lifted(first), lifted(first + 1.0F));
        const Dual<2> level = mix(ends.x, ends.y, 0.5F - 0.5F * cospi(along - first));
        const float height = 0.5F * depth * safe_div(thickness[side], thickness.x + thickness.y);
        const float width = 0.5F * breadth[side];
        const auto lens = [&] {
            const Dual<2> beside = (across - (number + 0.5F) * pitch[side]) / width;
            const Dual<2> above = (rise - level * (0.5F * depth - height)) / height;
            const float seen = frequency_clamp(at.footprint() / (2.0F * height));
            return shape_coverage(squared(beside) + squared(above) - 1.0F) * seen + M_PI_F * width * height / (pitch[side] * depth) * (1.0F - seen);
        };
        return {metal::min(height, width) > 0.0F ? lens() : Dual<2>(), float3(facing.yx, 0.0F), as_type<uint>(int(number)) * 2U + uint(side)};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CHOPPED_FIBERS]

[[gnu::always_inline]] inline auto material_chips::pressed(const Surface_state& held) const -> Cloth_layer {
    const Strand_sample sample = chips.sampled<material_strand_visits / 2U>(straight_guide(held.stock, 0.0F, held.period), fiber);
    const float cover = sample.coverage();
    const float resolved = sample.order > 0.0F ? frequency_clamp(metal::length(sample.offset.slope) / chips.width) : 0.0F;
    const float2 draw = normal_quantile(unit_draws(sample.element, 1U).xyz).xy;
    const auto towed = [&]() __attribute__((always_inline)) {
        const Dual<2> phase = sample.offset / tow_pitch;
        const Dual<2> seen = sample.order > 0.0F ? frequency_clamp(length(gradient(phase))) : 0.0F;
        const float power = 0.5F * M_PI_F * M_PI_F * tow_rise * tow_rise * cover;
        const Dual<2> spread = sample.order > 0.0F ? unresolved_slopes(phase, power, seen.value) : held.stock.unresolved_slopes(power / (tow_pitch * tow_pitch));
        return (0.5F + 0.5F * seen * cospi(phase * 2.0F)) * (tow_rise * sample.area()) + spread;
    };
    const Dual<2> packets = tow_pitch * tow_rise * cover > 0.0F ? towed() : Dual<2>();
    const Dual<2> tilted = sample.offset * (tilt * resolved * draw.x) * sample.area();
    const Dual<2> rise = sample.height + sample.texture.rise.field() + packets + tilted;
    const float2 lean = metric_relief(held.stock, rise).slope;
    const float2 run = metric_relief(held.stock, sample.run).slope * sample.half_length;
    const float2 way = run + safe_div(sample.texture.drift, cover) * float2(-run.y, run.x);
    const float standing = sample.half_length > 0.0F ? metal::sqrt(metal::saturate(1.0F - metal::length_squared(run))) : 0.0F;
    const float3 axis = safe_normalize(float3(way, metal::dot(way, lean) + standing));
    const float3 dyed = float3(color) * lognormal(shade * resolved, draw.y) * metal::exp(safe_div(sample.texture.tone, cover));
    const Cloth_sample laid = Cloth_sample::lying(fiber, dyed, axis, slope_normal(lean), 0.0F, fiber.packing(), sample.element);
    const auto surface = with<&shading_surface_properties::opacity>(laid.lit(held.surface), 1.0F);
    return {
        held.raised(rise + unresolved_slopes(sample.texture.spread) + held.stock.unresolved_slopes(tilt * tilt * cover, resolved))
            .with<&Surface_state::surface, &Surface_state::element>(surface, cover > 0.5F ? sample.element : held.element),
        sample.area()
    };
}

// --- [HONEYCOMB]

inline auto material_honeycomb::dimpled(const Surface_location& at, const Pattern_period period) const -> Dual<2> {
    constexpr float mean = 0.302F;
    constexpr float steepness = 1.21F;
    const auto sunk = [&] {
        const float radius = 0.5F * cell;
        const float seen = frequency_clamp(at.footprint() / cell);
        const auto offset = in_plane(at) - cells(period.on(at)).nearest(float2(0.0F), at.point.xy).origin;
        const Dual<2> inside = max(1.0F - length_squared(offset) * (1.0F / (radius * radius)), 0.0F);
        const float slope = dimpling / radius;
        return (squared(inside) * seen + mean * (1.0F - seen)) * -dimpling + at.unresolved_slopes(steepness * slope * slope, seen);
    };
    return dimpling * cell > 0.0F ? sunk() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_honeycomb::cut(const Surface_state& held, const float depth, const material_constituent& adhesive) const -> Surface_state {
    constexpr float mean_sheets = 4.0F / 3.0F;
    constexpr float mean_reach = 0.446F;
    constexpr float steepness = 1.2F;
    constexpr float shallowest = 0x1p-10F;
    constexpr float glued = 0.75F;
    const Surface_location at = held.stock;
    const float2 row = bearing(M_PI_F / 3.0F);
    const float3 outward = at.normal();
    const auto place = in_plane(at);
    const Pattern_cell found = cells(held.period.on(at)).cell(float2(0.0F), at.point.xy);
    const auto offset = place - found.middle;
    const float half_wall = 0.5F * wall * (metal::abs(found.wall.x) > glued ? 2.0F : 1.0F);

    const Dual<2> below = at.along(float3(0.0F, 0.0F, -1.0F));
    const Dual<2> climbed = fillet > 0.0F ? fillet * squared(max(1.0F - min(below, depth - below) / fillet, 0.0F)) : Dual<2>();
    const Dual<2> open = found.distance(place) - half_wall;
    const Dual<2> foil = shape_coverage(open);
    const Dual<2> solid = shape_coverage(open - climbed);

    const auto reached = [&](const float2 facing) __attribute__((always_inline)) {
        const float rate = -metal::dot(outward.xy, facing);
        const float side = metal::copysign(1.0F, rate);
        return side * rate > shallowest ? (0.5F * cell - dot(offset, side * facing)) * (side / rate) : Dual<2>(INFINITY);
    };
    const Dual<2> across = min(reached(float2(1.0F, 0.0F)), min(reached(row), reached(float2(row.x, -row.y))));
    const Dual<2> bottom = outward.z > shallowest ? max(depth - below, 0.0F) / outward.z : outward.z < -shallowest ? max(below, 0.0F) / -outward.z : Dual<2>(INFINITY);
    const Dual<2> behind = min(across, bottom);
    const float seen = frequency_clamp(at.footprint() / cell);
    const float share = metal::min(2.0F * mean_sheets * wall / cell, 1.0F);
    const Dual<2> hollow = (1.0F - solid) * behind * seen + mean_reach * cell * (1.0F - share) * (1.0F - seen);
    const auto paper = with<&shading_surface_properties::conductor>(dielectric_surface(float3(color), roughness), float4(float3(color), metalness));
    const float bead = safe_div(solid.value - foil.value, solid.value) * seen;
    const auto walled = bead > 0.0F ? phase_mixed(paper, adhesive.surface(), bead) : paper;
    return held
        .with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(
            walled, found.own.key(0U, held.element).x, held.local_visibility * (1.0F - fiber_horizon(hollow.value, cell)))
        .raised(at.unresolved_slopes(steepness * (1.0F - share), seen) - hollow);
}

// --- [PLATE]

inline auto material_composite::spacings() const -> metal::array<shading_pattern_steps, 2> {
    const float2 repeat = float2(cloth.ground.repeat()) * float2(cloth.warp.pitch, cloth.weft.pitch);
    const shading_pattern_steps weave{float2(repeat.x, 0.0F), float2(0.0F, repeat.y), layup.laid(0U, layup.whole()).turn};
    const shading_pattern_steps comb{float2(core.cell, 0.0F), core.cell * bearing(M_PI_F / 3.0F), 0.0F};
    return {{layup.holds(material_ply_body_sheet) ? weave : shading_pattern_steps{}, layup.holds(material_ply_body_core) ? comb : shading_pattern_steps{}}};
}

[[gnu::always_inline]] inline auto material_composite::operator()(const Surface_state whole) const -> Surface_state {
    constexpr float3 outward(0.0F, 0.0F, 1.0F);
    constexpr float tilted = 0x1p-6F;
    constexpr float finest = 1.0e-6F;
    constexpr float richest = 64.0F / 9.0F;
    constexpr float packing = 0.7F;
    constexpr float loosest = 0.05F;
    const Surface_state held = whole.with<&Surface_state::height>(whole.coat);
    const Surface_location at = held.stock;
    const Tow_lay tows = Tow_lay::of(cloth);
    const Ply_stack stack = layup.whole();
    const Laid_ply first = layup.laid(0U, stack);
    const Dual<2> below = -at.along(outward);
    const bool level = metal::length(below.slope) <= tilted * at.footprint();
    const bool molded = level && below.value <= finest;
    const bool glazed = first.ply.body == material_ply_body_sheet || first.ply.body == material_ply_body_mat;
    const bool clear = glazed && level && below.value <= cover + 0.5F * first.ply.thickness;
    const bool spun = metal::min(tows.pitch.x, tows.pitch.y) > 0.0F && metal::max(cloth.warp.yarn.diameter, cloth.weft.yarn.diameter) > 0.0F;
    const bool aired = air.volume * air.grading.coarsest() > 0.0F;
    const float torn = molded ? 0.0F : layup.adhesive.roughness;
    const auto matrix = layup.adhesive.surface();

    const auto soaked = [&](const shading_surface_properties& dry, const material_fiber fiber, const float load, const float polish) __attribute__((always_inline)) {
        const auto filled = [&]() __attribute__((always_inline)) {
            const auto turned = [&](const float outside) {
                const float ratio = fiber.ior / outside;
                return 8.0F * M_1_PI_F * load / fiber.diameter * mean_dielectric_fresnel(metal::max(ratio, 1.0F / ratio));
            };
            const Pigment wet{Pigment::from(Band_spectrum::reflecting(dry.base.rgb, dry.metamerism)).absorption * turned(1.0F), turned(resin.index())};
            return with<&shading_surface_properties::opacity, &shading_surface_properties::roughness, &shading_surface_properties::thin_wall>(
                beneath(dry, wet.over(Band_spectrum::reflecting(float3(layup.adhesive.solved().color)))), 1.0F, metal::max(dry.roughness, polish), 0.0F);
        };
        return fiber.diameter > 0.0F ? by_reference(filled) : dry;
    };

    struct Reinforcement {
        Cloth_layer layer;
        Dual<2> depth;
    };

    const auto reinforced = [&](const Surface_state& ground, const Laid_ply& ply) __attribute__((always_inline)) {
        return by_reference<true>([&]() __attribute__((always_inline)) -> Reinforcement {
            const bool sheet = ply.ply.body == material_ply_body_sheet && spun;
            const bool mat = ply.ply.body == material_ply_body_mat && chopped.chips.active();
            const auto pressed = [&]() __attribute__((always_inline)) {
                const float scale = metal::exp2(ply.ply.coarsening);
                const float count = clear ? chopped.chips.density : -metal::log(metal::max(1.0F - fiber_volume / packing, loosest));
                const auto bundles = with<&material_strands::length, &material_strands::width, &material_strands::density, &material_strands::seed>(
                    chopped.chips, chopped.chips.length * scale, chopped.chips.width * scale, count, ply.index > 0U ? ground.element : chopped.chips.seed);
                return with<&material_chips::chips>(chopped, bundles).pressed(ground);
            };
            const Cloth_layer layer = sheet ? cloth.woven<true>(ground) : mat ? pressed() : Cloth_layer{ground, 0.0F};
            const float crown = sheet ? tows.crown : mat ? chopped.crown() : 0.0F;
            const Dual<2> rise = layer.state.height - ground.height;
            return {layer, crown - (sheet ? mix(Dual<2>(-crown), rise, layer.opacity, 1.0F) : rise)};
        });
    };

    const bool exposed = aired && !molded && !clear;
    const Packed pore = exposed ? air.pores(at) : Packed{};
    const Dual<2> open = exposed ? pore.occupied_share() : Dual<2>();
    const auto stacked = [&](const Laid_ply ply, const Surface_state& before) __attribute__((always_inline)) -> Surface_state {
        const Surface_state body = before.with<&Surface_state::surface, &Surface_state::constituent>(matrix, uint(material_composite_constituent_resin));
        const float2 repeat = ply.index > 0U ? (tows.pitch + float2(chopped.chips.length, chopped.chips.width)) * unit_draws(before.element, 4U).xy : float2(0.0F);
        const Surface_location seat = before.stock.shifted(float3(repeat, 0.0F));
        const Dual<2> above = seat.along(outward);
        const auto overlooked = [&]() __attribute__((always_inline)) {
            return by_reference([&]() __attribute__((always_inline)) {
                const auto [layer, sunk] = reinforced(body.with<&Surface_state::stock>(seat), ply);
                const Dual<2> depth = above + sunk;
                const Dual<2> filled = shape_coverage(-depth);
                const Dual<2> cut = molded ? depth : max(depth, 0.0F);
                const float share = layer.opacity.value;
                const material_fiber fiber = ply.ply.body == material_ply_body_mat ? chopped.fiber : spun && tows.weft_shows(cloth, seat.point.xy) ? cloth.weft.yarn.fiber : cloth.warp.yarn.fiber;
                const auto bare = with<&shading_surface_properties::opacity, &shading_surface_properties::thin_wall>(layer.state.surface, 1.0F, 0.0F);
                const auto wet = share > 0.0F ? soaked(bare, fiber, fiber_volume * ply.ply.depth(), 0.0F) : matrix;
                const auto soaked_face = phase_mixed(matrix, wet, share);
                const auto drowned = resin.over(soaked_face, metal::max(depth.value, 0.0F), molded ? roughness : torn);
                const bool fibrous = share > 0.5F;
                return layer.state
                    .with<&Surface_state::stock, &Surface_state::height, &Surface_state::coat>(before.stock, before.height - cut, before.height - cut * (1.0F - filled * (1.0F - shrinkage)))
                    .with<&Surface_state::surface, &Surface_state::pores>(
                        phase_mixed(molded ? phase_mixed(matrix, bare, share) : soaked_face, drowned, filled.value), max(before.pores, molded ? 1.0F - filled : Dual<2>()))
                    .with<&Surface_state::constituent, &Surface_state::element, &Surface_state::local_visibility>(
                        uint(fibrous ? material_composite_constituent_fiber : material_composite_constituent_resin),
                        fibrous ? layer.state.element : before.element,
                        metal::mix(before.local_visibility, layer.state.local_visibility, share));
            });
        };
        const auto crossed = [&]() __attribute__((always_inline)) {
            const Dual<2> rise = above + 0.5F * ply.ply.thickness;
            return fold(Steps<2U>(spun ? 2U : 0U), body, [&](const uint side, const Surface_state& around) __attribute__((always_inline)) {
                const material_yarn yarn = side == 0U ? cloth.warp.yarn : cloth.weft.yarn;
                const Tow_section found = tows.section(cloth, seat, rise, ply.ply.thickness, int(side));
                const float tight = yarn.fiber.packing();
                const auto ends = Cloth_sample::lying(yarn.fiber, float3(yarn.color), found.axis * surface_axes(seat), outward, 0.0F, tight, 0U).lit(dielectric_surface());
                return around.replaced(soaked(ends, yarn.fiber, fiber_volume * stack.depth, torn), found.area, uint(material_composite_constituent_fiber))
                    .with<&Surface_state::element>(found.area.value > 0.5F ? branch(body.element, found.number) : around.element);
            });
        };
        const auto poured = [&]() __attribute__((always_inline)) {
            const material_constituent matter = substances.first[metal::clamp(ply.ply.substance, 1U, substances.count) - 1U];
            const auto face = matter.surface();
            return body.with<&Surface_state::surface, &Surface_state::hardness>(with<&shading_surface_properties::roughness>(face, metal::max(face.roughness, torn)), matter.resistance(body.hardness));
        };
        const auto pitted = [&](const Surface_state& cured) __attribute__((always_inline)) {
            return cured.replaced(matrix, open, uint(material_composite_constituent_bubble))
                .with<&Surface_state::pores, &Surface_state::local_visibility>(max(cured.pores, open), cured.local_visibility * (1.0F - 0.5F * open.value))
                .raised(pore.front.relief);
        };
        switch (ply.ply.body) {
        case material_ply_body_sheet:
            return pitted(level && above.value >= -0.5F * ply.ply.thickness ? overlooked() : crossed());
        case material_ply_body_mat:
            return pitted(overlooked());
        case material_ply_body_core:
            return core.cut(before, ply.ply.thickness, layup.adhesive).with<&Surface_state::constituent>(uint(material_composite_constituent_core));
        case material_ply_body_fill:
            return pitted(substances.count > 0U ? poured() : body);
        }
    };

    const bool woven = first.ply.body == material_ply_body_sheet && spun;
    const bool cured = molded && glazed;
    const Surface_location site = first.seat(at);
    const auto crowded = [&](const Surface_location place) { return woven ? tows.gaps(place) : Dual<2>(1.0F); };
    const Impression holes = cured && pinholes.active() ? pinholes.landed(site, 0.0F, crowded, woven ? richest : 1.0F) : Impression{};
    const Dual<2> pooled = cured && cover * unevenness * reach > 0.0F ? undulation(site, float3(reach), branch(held.element ^ layup.seed, ~1U)) * (cover * unevenness) + holes.rise : holes.rise;
    const auto printed = [&]() -> Dual<2> {
        const Laid_ply bearing = layup.laid(first.ply.plies(), stack);
        const float rate = safe_div(math_tau, bearing.ply.body == material_ply_body_sheet ? metal::min(tows.pitch.x, tows.pitch.y) : 2.0F * chopped.chips.width);
        const float power = -expm1(-2.0F * rate * bearing.ply.thickness);
        return power > 0.0F ? reinforced(held.with<&Surface_state::stock>(bearing.seat(at)), bearing).depth * (-shrinkage * metal::exp(-rate * first.ply.depth()) * metal::rsqrt(power)) : Dual<2>();
    };
    const Dual<2> through = molded && first.ply.body == material_ply_body_fill && shrinkage > 0.0F && stack.count > first.ply.plies() ? printed() : Dual<2>();
    const Dual<2> dimples = molded && first.ply.body != material_ply_body_core && layup.holds(material_ply_body_core) ? core.dimpled(at, held.period) : Dual<2>();

    const Surface_state plate = layup.cut(held, uint(material_composite_constituent_resin), stacked, below - (glazed ? cover : 0.0F) - pooled);
    const float shadow = holes.pressed.value * fiber_horizon(holes.rise.value, pinholes.size);
    const Surface_state faced = plate.with<&Surface_state::stock, &Surface_state::local_visibility>(at, plate.local_visibility * (1.0F - shadow)).raised(pooled + through + dimples);
    return aired && clear ? faced >> material_inclusions{.bodies = air, .deepest = 1.0F} : faced;
}

#endif
