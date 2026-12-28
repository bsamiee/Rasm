#pragma once

#include "graphics/materials/coatings/films.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/solids.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/textiles/weave.h"
#include "graphics/materials/textiles/yarn.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/layering.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/weathering/liquids.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/signed_distance.h"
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

enum { material_layup_plies = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

// --- [REINFORCEMENT]

typedef struct ROLE(substance, 0.3F) material_chips {
    material_strands chips MEANING("Bundles of parallel fibers pressed over one another");
    material_fiber fiber;
    packed_float3 color COLOR("Color of a dry mass of the fibers, linear Rec.709");
    float thickness PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Thickness of a pressed bundle, seen where the plate is cut") USUAL(0.00005F, 0.0002F);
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
#ifdef __METAL_VERSION__
    auto dimpled(const Surface_location at) const -> Dual<2>;
    auto cut(const Surface_state held, const Surface_location at, const float below) const -> Surface_state;
#endif
} material_honeycomb;

// --- [LAYUP]

typedef enum __attribute__((enum_extensibility(closed))) material_reinforcement : uint32_t {
    material_reinforcement_cloth MEANING("Tows woven, or laid side by side under a few stitches"),
    material_reinforcement_chopped MEANING("Tow or strand chopped and pressed flat"),
    material_reinforcement_core MEANING("Honeycomb between the skins")
} material_reinforcement;

typedef struct material_ply {
    material_reinforcement reinforcement MEANING("What the ply holds");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Thickness of the cured ply, or depth of a core") USUAL(0.0001F, 0.02F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the ply in the plate");
} material_ply;

typedef struct material_layup {
    material_ply plies MEANING("Plies from the face inward")[material_layup_plies];
    uint32_t count PARAMETER(parameter_unit_one, 1, material_layup_plies, "Plies in that order");
    uint32_t repeats PARAMETER(parameter_unit_one, 1, 64, "Times the order is laid");
    uint32_t mirrored PARAMETER(parameter_unit_one, 0, 1, "1 where the stack turns back at its middle, as a balanced plate does");
    float interleaf PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness of the resin between plies") USUAL(0.0F, 0.0001F);
#ifdef __METAL_VERSION__
    auto cored() const -> bool;
    auto depth(const uint place) const -> float;
    auto laid(const uint index) const -> struct Laid_ply;
    auto section(const Dual<2> below) const -> Ply_section;
#endif
} material_layup;

typedef struct ROLE(substance, 0.3F) material_composite {
    material_layup layup;
    material_weave cloth MEANING("Tows and draft of the plies of cloth");
    material_chips chopped MEANING("Bundles of the chopped plies");
    material_honeycomb core;
    material_medium resin MEANING("Resin that fills the plate");
    float fiber_volume PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of a ply that is fiber, the rest resin") USUAL(0.15F, 0.65F);
    packed_float3 backing COLOR("Color behind the first ply, seen between its tows and through clear ones, linear Rec.709");
    float cover PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Mean depth of resin over the highest tow") USUAL(0.0F, 0.0005F);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Standard deviation of that depth over its mean, starving tows where it falls below 0") USUAL(0.0F, 0.8F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between places rich and poor in resin") USUAL(0.005F, 0.1F);
    float shrinkage PARAMETER(parameter_unit_one, 0.0F, 0.2F, "Share of its depth the resin loses as it cures, so that tows print through") USUAL(0.01F, 0.08F);
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness of the cured face");
    float cut_roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness a saw leaves on an edge") USUAL(0.3F, 0.8F);
    float pinholes PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the corners between tows where air left an open hole") USUAL(0.0F, 0.1F);
    float pinhole_size PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Breadth of the largest of those holes") USUAL(0.0001F, 0.0008F);
    float voids PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Volume share of air caught when the resin cures") USUAL(0.0F, 0.05F);
    float void_size PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Largest air pocket that remains after curing") USUAL(0.0001F, 0.002F);
    uint32_t seed MEANING("Draw of the layup");
    material_coating finish MEANING("Clear film over the plate");
    STAGE
} material_composite;

#ifdef __METAL_VERSION__

struct Laid_ply {
    material_ply ply;
    float top;
};

struct Hexagon_cell {
    Dual_vector<2, 2> offset;
    uint element;
};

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
    const Strand_sample sample = chips.drawn<material_strand_tooled / 2U>(straight_guide(held.stock, 0.0F), fiber);
    const float cover = sample.coverage();
    const float resolved = sample.order > 0.0F ? noise_visibility(metal::length(sample.offset().slope) / chips.width) : 0.0F;
    const float2 draw = normal_quantile(unit_draws(pcg(uint3(sample.element, 1U, 0U)))).xy;
    const auto towed = [&] {
        const Dual<2> phase = sample.offset() / tow_pitch;
        const Dual<2> seen = sample.order > 0.0F ? noise_visibility(length(gradient(phase))) : 0.0F;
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
    const auto surface = roughened(with<&metal_surface_properties::opacity>(laid.lit(held.surface), 1.0F), sample.spread + sample.texture.spread, held.stock);
    return {
        held.raised(rise + held.stock.hidden(tilt * tilt * cover, resolved)).with<&Surface_state::surface, &Surface_state::element>(surface, cover > 0.5F ? sample.element : held.element),
        sample.area()
    };
}

inline auto material_chips::operator()(const Surface_state held) const -> Surface_state {
    const Cloth_layer layer = pressed(held);
    const float share = layer.opacity.value;
    return layer.state.with<&Surface_state::surface, &Surface_state::constituent>(phase_mixed(held.surface, layer.state.surface, share), share > 0.5F ? 1U : held.constituent);
}

// --- [HONEYCOMB]

static inline auto hexagon_cell(const Surface_location at, const float pitch) -> Hexagon_cell {
    const float2 row = bearing(M_PI_F / 3.0F);
    const float2 point = at.point.xy / pitch;
    const float up = point.y / row.y;
    const float2 index = hexagon_rounded(float2(point.x - row.x * up, up));
    const float2 center = pitch * (float2(index.x, 0.0F) + index.y * row);
    return {{{{plane_axis(at, float2(1.0F, 0.0F)) - center.x, plane_axis(at, float2(0.0F, 1.0F)) - center.y}}}, pcg(uint3(as_type<uint2>(int2(index)), 0U)).x};
}

inline auto material_honeycomb::dimpled(const Surface_location at) const -> Dual<2> {
    constexpr float mean = 0.302F;
    constexpr float steepness = 1.21F;
    const auto sunk = [&] {
        const float radius = 0.5F * cell;
        const float seen = noise_visibility(at.footprint() / cell);
        const Dual<2> inside = max(1.0F - length_squared(hexagon_cell(at, cell).offset) * (1.0F / (radius * radius)), 0.0F);
        const float slope = dimpling / radius;
        return (squared(inside) * seen + mean * (1.0F - seen)) * -dimpling + at.hidden(steepness * slope * slope, seen);
    };
    return dimpling > 0.0F ? sunk() : Dual<2>();
}

inline auto material_honeycomb::cut(const Surface_state held, const Surface_location at, const float below) const -> Surface_state {
    constexpr float mean_sheets = 4.0F / 3.0F;
    constexpr float mean_reach = 0.446F;
    constexpr float steepness = 1.2F;
    constexpr float shallowest = 0x1p-10F;
    const float2 row = bearing(M_PI_F / 3.0F);
    const Hexagon_cell place = hexagon_cell(at, cell);
    const float3 outward = at.normal();
    const Dual<2> glued = abs(place.offset[0]);
    const Dual<2> single = row.x * abs(place.offset[0]) + row.y * abs(place.offset[1]);
    const float sheets = glued.value > single.value ? 2.0F : 1.0F;
    const Dual<2> foil = coverage(0.5F * cell - max(glued, single) - 0.5F * sheets * wall);
    const auto reached = [&](const float2 facing) {
        const float rate = -metal::dot(outward.xy, facing);
        const float side = metal::copysign(1.0F, rate);
        return side * rate > shallowest ? (0.5F * cell - dot(place.offset, side * facing)) * (side / rate) : Dual<2>(INFINITY);
    };
    const Dual<2> across = min(reached(float2(1.0F, 0.0F)), min(reached(row), reached(float2(row.x, -row.y))));
    const float bottom = outward.z > shallowest ? metal::max(below, 0.0F) / outward.z : 2.0F * cell;
    const Dual<2> depth = min(across, Dual<2>(bottom));
    const float seen = noise_visibility(at.footprint() / cell);
    const float share = metal::min(2.0F * mean_sheets * wall / cell, 1.0F);
    const Dual<2> hollow = (1.0F - foil) * depth * seen + mean_reach * cell * (1.0F - share) * (1.0F - seen);
    const auto paper = with<&metal_surface_properties::conductor>(dielectric_surface(float3(color), roughness), float4(float3(color), metalness));
    return held.with<&Surface_state::surface, &Surface_state::element, &Surface_state::local_visibility>(paper, place.element, held.local_visibility * (1.0F - fiber_horizon(hollow.value, cell)))
        .raised(at.hidden(steepness * (1.0F - share), seen) - hollow);
}

// --- [LAYUP]

inline auto material_layup::cored() const -> bool {
    return fold(Steps<material_layup_plies>(count), false, [&](const uint index, const bool held) { return held || plies[index].reinforcement == material_reinforcement_core; });
}

inline auto material_layup::depth(const uint place) const -> float {
    return fold(Steps<material_layup_plies>(place), 0.0F, [&](const uint index, const float above) { return above + plies[index].thickness; });
}

inline auto material_layup::laid(const uint index) const -> Laid_ply {
    const uint side = count * repeats;
    const bool turned = index >= side;
    const uint order = turned ? 2U * side - 1U - index : index;
    const material_ply own = plies[order % count];
    const float above = float(order / count) * depth(count) + depth(order % count);
    return {own, turned ? 2.0F * float(repeats) * depth(count) - above - own.thickness : above};
}

inline auto material_layup::section(const Dual<2> below) const -> Ply_section {
    struct Reached {
        float above;
        uint place;
    };

    const uint side = count * repeats;
    const float period = depth(count);
    const float middle = float(repeats) * period;
    const bool turned = mirrored != 0U && below.value > middle;
    const float within = turned ? 2.0F * middle - below.value : below.value;
    const float turns = metal::clamp(metal::floor(safe_div(within, period)), 0.0F, float(repeats - 1U));
    const Reached reached = fold(Steps<material_layup_plies>(count - 1U), Reached{turns * period, 0U}, [&](const uint index, const Reached held) {
        const float next = held.above + plies[index].thickness;
        return index == held.place && within >= next ? Reached{next, index + 1U} : held;
    });
    const uint order = uint(turns) * count + reached.place;
    const uint last = (mirrored != 0U ? 2U : 1U) * side - 1U;
    const uint index = turned ? last - order : order;
    const Laid_ply own = laid(index);
    const Dual<2> upper = index > 0U ? below - own.top : Dual<2>(INFINITY);
    const Dual<2> lower = index < last ? own.top + own.ply.thickness - below : Dual<2>(INFINITY);
    const bool raised = upper.value < lower.value;
    return {index, raised ? index - 1U : index + 1U, raised ? upper : lower};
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
        const float seen = noise_visibility(at.footprint() / (2.0F * height));
        return coverage(squared(beside) + squared(above) - 1.0F) * seen + M_PI_F * width * height / (pitch[side] * thickness) * (1.0F - seen);
    };
    return {metal::min(height, width) > 0.0F ? lens() : Dual<2>(), float3(facing.yx, 0.0F), as_type<uint>(int(number)) * 2U + uint(side)};
}

static inline auto corner_holes(const Surface_location at, const Lattice_repeat grid, const float share, const float size, const float stray, const uint seed) -> Dual<2> {
    constexpr float rim = 1.0F / 3.0F;
    constexpr float mean_area = 0.38F;
    const float2 index = metal::rint(at.point.xy / grid.pitch);
    const float4 draw = unit_draws(grid.key(index, seed, 3U));
    const float radius = 0.5F * metal::min(size, 0.5F * metal::min(grid.pitch.x, grid.pitch.y)) * metal::exp2(-draw.w);
    const float2 center = (index + stray * (draw.yz - 0.5F)) * grid.pitch;
    const auto opened = [&] {
        const Dual<2> away = length(plane_axis(at, float2(1.0F, 0.0F)) - center.x, plane_axis(at, float2(0.0F, 1.0F)) - center.y);
        return smoothstep(0.0F, rim, 1.0F - away / radius);
    };
    const float seen = noise_visibility(at.footprint() / size);
    const float mean = metal::min(share * mean_area * 0.25F * M_PI_F * size * size / (grid.pitch.x * grid.pitch.y), 1.0F);
    return (draw.x < share ? opened() : Dual<2>()) * seen + mean * (1.0F - seen);
}

// --- [LAMINATE]

[[gnu::always_inline]] inline auto material_composite::operator()(const Surface_state held) const -> Surface_state {
    constexpr float silvered = 0.5F;
    const Surface_location at = held.stock;
    const float2 tows(cloth.warp.pitch, cloth.weft.pitch);
    const auto oriented = [&](const float turn, const uint index) -> Surface_location {
        const auto axis = rotation(-turn);
        const auto into = [&](const float3 value) { return float3(axis * value.xy, value.z); };
        const float2 repeat = index > 0U ? (tows + float2(chopped.chips.length, chopped.chips.width)) * unit_draws(pcg(uint3(held.element ^ seed, index, 4U))).xy : float2(0.0F);
        return {into(at.point) + float3(repeat, 0.0F), into(at.dx), into(at.dy)};
    };
    const auto reinforce = [&](thread Cloth_layer& laid, const bool woven, const uint key) __attribute__((noinline)) {
        const auto bundled = [&] { return with<&material_chips::chips>(chopped, with<&material_strands::seed>(chopped.chips, key)).pressed(laid.state); };
        laid = woven ? cloth.woven<true>(laid.state) : bundled();
    };
    const auto wet = [&](const float3 dry, const material_fiber fiber, const float load) { return wetted_fibers(dry, fiber, resin.ior, load, float3(backing)); };

    const auto faced = [&](const Surface_state ground) -> Surface_state {
        const Surface_state raw = ground.with<&Surface_state::height>(ground.coat);
        const Surface_location site = oriented(layup.plies[0].turn, 0U);
        const bool woven = layup.plies[0].reinforcement == material_reinforcement_cloth && metal::max(cloth.warp.yarn.diameter, cloth.weft.yarn.diameter) > 0.0F;
        const bool bundled = layup.plies[0].reinforcement == material_reinforcement_chopped && chopped.chips.active();
        const float crown = woven ? tow_crown(cloth) : bundled ? chopped.crown() : 0.0F;
        const Surface_state bed =
            raw.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(dielectric_surface(float3(backing), roughness), 0U, branch(raw.element ^ seed, 0U))
                .raised(Dual<2>(-crown));
        const auto laid = [&] {
            Cloth_layer layer{raw.with<&Surface_state::stock>(site), 0.0F};
            reinforce(layer, woven, chopped.chips.seed);
            return layer;
        };
        const Cloth_layer fibers = woven || bundled ? laid() : Cloth_layer{bed, 0.0F};
        const float share = fibers.opacity.value;
        const Dual<2> top = woven ? mix(bed.height, fibers.state.height, fibers.opacity, 1.0F) : fibers.state.height;

        const uint field = branch(held.element ^ seed, 5U);
        const Dual<2> uneven = cover * unevenness > 0.0F ? 1.0F + unevenness * undulation(site, float3(reach), field) : Dual<2>(1.0F);
        const Dual<2> level = raw.height + crown + cover * uneven;
        const Lattice_repeat corners = Lattice_repeat::fitted(held.period, woven ? tows : float2(chopped.chips.width), woven ? float2(cloth.ground.repeat()) : float2(1.0F));
        const Dual<2> hole = pinholes * pinhole_size > 0.0F && (woven || bundled) ? corner_holes(site, corners, pinholes, pinhole_size, woven ? 0.2F : 1.0F, branch(seed, 6U)) : Dual<2>();
        const Dual<2> depth = level - top;
        const Dual<2> filled = coverage(-depth) * (1.0F - hole);
        const float submersion = metal::max(depth.value, 0.0F);

        const auto bubbled = [&] {
            const float critical = 1.0F / metal::max(resin.ior, 1.0F);
            const float ring = 1.0F - critical * critical;
            const auto caught = [&](const Dual<2> over, const Boolean_element<2> pocket) {
                const Dual<2> rim = length(pocket.local);
                return over + (1.0F - over) * (coverage(rim - 1.0F) - coverage(rim - critical));
            };
            const auto merged = [&](const Dual<2> over, const Dual<2> found, const Boolean_level sieve) { return over + (1.0F - over) * (found * sieve.seen + sieve.covered() * ring); };
            const Boolean_model law{.share = 1.5F * voids * (cover + crown) / void_size, .size = void_size, .least = 0.3F, .levels = 2U};
            return boolean_fold<2>(law, site, branch(seed, 2U), Dual<2>(), caught, merged);
        };
        const float trapped = voids * void_size > 0.0F ? bubbled().value : 0.0F;

        const material_fiber fiber = !woven ? chopped.fiber : weft_shows(cloth, site.point.xy) ? cloth.weft.yarn.fiber : cloth.warp.yarn.fiber;
        const auto exposed = with<&metal_surface_properties::opacity, &metal_surface_properties::thin_wall>(fibers.state.surface, 1.0F, 0.0F);
        const auto soaked = beneath(exposed, wet(exposed.base.rgb, fiber, fiber_volume * layup.plies[0].thickness));
        const auto embedded = phase_mixed(bed.surface, soaked, share);
        const auto seen = trapped > 0.0F ? phase_mixed(embedded, metallic_beneath(embedded, float3(1.0F), silvered, 0.0F), trapped) : embedded;
        const auto starved = phase_mixed(bed.surface, exposed, share);
        const auto surface = phase_mixed(starved, submerged(seen, resin, roughness, submersion), filled.value);

        const Dual<2> cured = mix(top, level - shrinkage * depth, filled);
        const Dual<2> dimples = layup.cored() ? core.dimpled(oriented(0.0F, 0U)) : Dual<2>();
        const float shadow = hole.value * fiber_horizon(submersion, pinhole_size);
        return fibers.state.with<&Surface_state::surface,
            &Surface_state::stock,
            &Surface_state::height,
            &Surface_state::coat,
            &Surface_state::pores,
            &Surface_state::constituent,
            &Surface_state::element,
            &Surface_state::local_visibility>(surface,
            at,
            top + dimples,
            cured + dimples,
            max(raw.pores, 1.0F - filled),
            share > 0.5F ? 1U : 0U,
            share > 0.5F ? fibers.state.element : bed.element,
            metal::mix(raw.local_visibility, fibers.state.local_visibility, share) * (1.0F - shadow));
    };

    const auto sawn = [&]() -> Surface_state {
        const Dual<2> below(-at.point.z, float2(-at.dx.z, -at.dy.z));
        const float whole = layup.depth(layup.count) * float(layup.repeats << layup.mirrored);
        const auto matrix = dielectric_surface(float3(backing), cut_roughness);
        const auto filled = [&](const uint index) { return held.with<&Surface_state::surface, &Surface_state::constituent, &Surface_state::element>(matrix, 0U, branch(held.element ^ seed, index)); };
        const auto stacked = [&](const uint index) -> Surface_state {
            const Laid_ply own = layup.laid(index);
            const Surface_location site = oriented(own.ply.turn, index);
            const Surface_state body = filled(index);
            const Dual<2> under = below - own.top;
            const auto woven = [&] {
                const Dual<2> rise = 0.5F * own.ply.thickness - under;
                const auto tow = [&](const Surface_state before, const int side) {
                    const material_yarn& yarn = side == 0 ? cloth.warp.yarn : cloth.weft.yarn;
                    const Tow_section found = tow_section(cloth, site, rise, own.ply.thickness, side);
                    const auto face = cut_fibers(yarn.fiber, wet(float3(yarn.color), yarn.fiber, fiber_volume * whole), site, found.axis, cut_roughness);
                    const Surface_state crossed = before.replaced(face, found.area, 1U);
                    return crossed.with<&Surface_state::element>(found.area.value > 0.5F ? branch(body.element, found.number) : before.element);
                };
                return tow(tow(body, 0), 1);
            };
            const auto bundled = [&] {
                const Dual<2> sheet = under / chopped.thickness + undulation(site, float3(0.5F * chopped.chips.length), body.element);
                Cloth_layer layer{body.with<&Surface_state::stock>(site), 0.0F};
                reinforce(layer, false, branch(body.element, as_type<uint>(int(metal::floor(sheet.value)))));
                const auto bare = layer.state.surface;
                const auto face = with<&metal_surface_properties::roughness, &metal_surface_properties::thin_wall>(
                    beneath(bare, wet(bare.base.rgb, chopped.fiber, fiber_volume * whole)), metal::max(bare.roughness, cut_roughness), 0.0F);
                return body.replaced(face, layer.opacity, 1U).with<&Surface_state::element>(layer.opacity.value > 0.5F ? layer.state.element : body.element);
            };
            const auto formed = [&]() -> Surface_state {
                switch (own.ply.reinforcement) {
                case material_reinforcement_cloth:
                    return woven();
                case material_reinforcement_chopped:
                    return chopped.chips.active() ? bundled() : body;
                case material_reinforcement_core:
                    return core.cut(body, site, own.ply.thickness - under.value).with<&Surface_state::constituent>(3U);
                }
            };
            return own.ply.thickness > 0.0F ? formed() : body;
        };
        const auto pitted = [&](const Surface_state bonded) {
            struct Pores {
                Dual<2> share;
                Dual<2> depth;
            };

            const auto open = [](const Pores before, const Boolean_element<3> pocket) {
                const Dual<2> bowl = (1.0F - length_squared(pocket.local)) * pocket.radius;
                return Pores{max(before.share, coverage(-bowl)), max(before.depth, bowl)};
            };
            const auto merged = [&](const Pores before, const Pores found, const Boolean_level level) {
                const Dual<2> opening = found.share * level.seen + level.covered();
                const Dual<2> cavity = found.depth * level.seen + level.covered() * (0.4F * level.radius) + at.hidden(1.6F * level.share, level.seen);
                return Pores{before.share + (1.0F - before.share) * opening, before.depth + (1.0F - before.share) * cavity};
            };
            const Boolean_model law{.share = -metal::log(1.0F - voids), .size = void_size, .least = 0.3F, .levels = 2U};
            const Pores pores = boolean_fold<3>(law, at, branch(seed, 1U), Pores{}, open, merged);
            return bonded.replaced(matrix, pores.share, 2U)
                .with<&Surface_state::pores, &Surface_state::local_visibility>(max(bonded.pores, pores.share), bonded.local_visibility * (1.0F - 0.5F * pores.share.value))
                .raised(-pores.depth);
        };
        const Surface_state edge = layup.section(below).joined(layup.interleaf, stacked, filled);
        return voids * void_size > 0.0F ? pitted(edge) : edge;
    };

    const auto coated = [&] {
        const Surface_state plate = finish.over(held, faced);
        return plate.with<&Surface_state::surface>(with<&metal_surface_properties::coat_thickness>(plate.surface, metal::max(plate.coat.value - plate.height.value, plate.surface.coat_thickness)));
    };
    const material_ply first = layup.plies[0];
    const bool cut = layup.depth(layup.count) > 0.0F && (at.point.z < -0.5F * first.thickness || metal::abs(at.normal().z) < 0.5F);
    return cut || first.reinforcement == material_reinforcement_core ? sawn() : coated();
}

#endif
