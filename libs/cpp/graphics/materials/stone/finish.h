#pragma once

#include "../stage.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 2.0F) material_slabs {
    simd_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of a slab, 0 for one that covers the wall");
    simd_float2 mirrored PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of neighboring pairs across and down that open like the pages of a book, the rest following each other");
    float strike PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the saw enters the block in");
    float dip PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Lean of the saw from the face of the block");
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Turn of the slab in its own plane");
    float kerf PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Depth in the block from one slab to the next");
    STAGE
} material_slabs;

typedef struct material_saw {
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Distance the block moves between two passes of the blade, 0 for a face without marks") USUAL(0.0F, 0.01F);
    float depth PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth of the deepest score") USUAL(0.0F, 0.0003F);
    float angle PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction the blade runs in");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 3.0F, "Radius of a disc, 0 for a wire or a frame that cuts straight");
} material_saw;

typedef struct ROLE(finish, 0.1F) material_stone_finish {
    float roughness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Roughness the last abrasive leaves on every mineral");
    float relief PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the relief between constituents that remains, 0 cutting them to one plane");
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth the softest mineral recedes under full tool pressure") USUAL(0.0F, 0.0005F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the undulation a brush or flame leaves, or depth of a pit");
    float swell_pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Spacing of pressure variations, swells or pits");
    float blows PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times a tool struck each place, every blow a pit as wide as the pitch, 0 for one continuous undulation");
    material_saw saw MEANING("Scores of the blade that cut the slab");
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light scattered by the crushed skin over that of the sound stone");
    float easing PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Distance over which the rim of a crystal rounds off");
    float fracture PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Steepest slope of the planes crystals break along, 0 cutting them flat");
    float chip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the splinters an abrasive tears out where crystals meet, 0 for none") USUAL(0.0F, 0.0005F);
    float chipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders torn open") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the pressure and undulation");
#ifdef __METAL_VERSION__
    auto abraded(const float own, const float contact = 1.0F) const -> float;
    auto dressed(const struct Surface_state held, const Dual<2> recession, const Dual<2> retained) const -> Surface_state;
#endif
    STAGE
} material_stone_finish;

#ifdef __METAL_VERSION__

#include "../structure/fractures.h"
#include "../structure/grain.h"
#include "../structure/strands.h"
#include "graphics/shading/geometry.h"
#include "graphics/shading/pigment.h"
#include "graphics/shading/strewing.h"

struct Crystal_border {
    float radius;

    auto feature() const -> float { return 1.0F; }

    auto integral(const float x) const -> float4 {
        const float level = metal::saturate(x);
        const float depth = metal::min(level, radius);
        const float cut = depth / radius;
        const float past = level - depth;
        const float loss = depth * cut * (1.0F - cut / 3.0F) + past;
        const float mean = depth * depth * cut * ((4.0F - cut) / 12.0F) + past * (loss - 0.5F * past);
        const float power = depth * depth * depth * cut * ((5.0F - cut) / 60.0F) + past * (mean - 0.5F * past * (loss - past / 3.0F));
        const float full = metal::max(x - 1.0F, 0.0F);
        return float4(mean + full * loss, 2.0F * (power + full * mean), loss, x < 1.0F ? cut * (2.0F - cut) : 0.0F);
    }

    auto steepness(const float x) const -> float { return integral(x).z; }

    auto bend(const float x) const -> float { return x > 0.0F && x < 1.0F ? 2.0F * metal::saturate(1.0F - x / radius) / radius : 0.0F; }
};

struct Stone_cut {
    Dual<2> recession;
    float opening = 0.0F;

    auto over(const Stone_cut other, const Dual<2> area) const -> Stone_cut { return {recession + area * other.recession, opening + area.value * other.opening}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto chipped_border(const Dual<2> edge, const Dual<2> depth) -> Dual<2> {
    const Dual<2> distance = abs(edge);
    const Dual<2> span = length(gradient(edge.without_unresolved_variance()));
    const Dual<2> near = distance - 0.5F * span;
    const Dual<2> far = distance + 0.5F * span;
    const auto crossed = [&] {
        const Dual<2> start = max(near, 0.0F);
        const Dual<2> front = min(depth, far) - start;
        const Dual<2> back = min(depth, max(-near, 0.0F));
        const Dual<2> first = depth - start - 0.5F * front;
        const Dual<2> second = depth - 0.5F * back;
        const Dual<2> mean = (first * front + second * back) / span;
        const float2 widths(front.value, back.value);
        const float2 levels(first.value, second.value);
        const float2 share = widths / span.value;
        const float cut = metal::saturate(share.x + share.y);
        const float power = metal::dot(share, levels * levels + widths * widths / 12.0F);
        const float2 direction = metal::copysign(1.0F, edge.value) * edge.slope;
        const auto moment = [](const float2 slope, const float weight) { return Dual<2>::outer(slope, slope * weight); };
        const auto slopes = (depth.slope_covariance + edge.slope_covariance) * cut + moment(direction, 4.0F * share.x * share.y) + moment(depth.slope - direction, share.x * (1.0F - cut))
                            + moment(depth.slope + direction, share.y * (1.0F - cut));
        return Dual<2>{mean.value, mean.slope, mean.curvature, metal::fdim(power, mean.value * mean.value) + cut * (depth.variance + edge.variance), slopes};
    };
    const auto flank = [&] { return with<&Dual<2>::variance>(depth - distance, depth.variance + edge.variance + span.value * span.value / 12.0F); };
    return near.value >= depth.value ? Dual<2>() : near.value >= 0.0F && far.value <= depth.value ? flank() : crossed();
}

struct Stone_tool {
    Dual<2> pressure = 1.0F;
    Dual<2> splinters;
    Dual<2> opening;
    float wear = 0.0F;
    float easing = 0.0F;
    float chip = 0.0F;
    float fracture = 0.0F;

    static auto on(const material_stone_finish& finish, const Surface_state& held) -> Stone_tool {
        const auto pressed = [&] {
            const Dual<2> load = undulation(held.site, float3(finish.swell_pitch), branch(finish.seed, 0U));
            return 1.0F + load / sqrt(1.0F + squared(load));
        };
        const auto torn = [&] {
            constexpr float run = 6.0F;
            return undulation(held.stock, float3(run * finish.chip), branch(finish.seed, 1U)) + normal_quantile(finish.chipping);
        };
        const bool chipped = finish.chip > 0.0F && finish.chipping > 0.0F;
        const bool scattered = chipped && finish.chipping < 1.0F;
        const Dual<2> field = scattered ? torn() : Dual<2>(float(chipped));
        return {
            .pressure = finish.wear > 0.0F ? pressed() : Dual<2>(1.0F),
            .splinters = field,
            .opening = scattered ? placed(float2(0.0F), 1.0F).averaged(Profile<Ramp_shape>{}, field) : field,
            .wear = finish.wear,
            .easing = finish.easing,
            .chip = finish.chip,
            .fracture = finish.fracture
        };
    }

    auto spalled(const float3 pole, const float3 outward, const Dual<2> plane) const -> Dual<2> {
        const float rise = metal::dot(pole, outward);
        const float scale = fracture / metal::length(float4(pole - rise * outward, fracture * rise));
        return plane * -metal::copysign(scale, rise);
    }

    auto plain() const -> Stone_cut { return {pressure * (0.5F * wear)}; }

    auto cut(const Dual<2> edge, const bool distinct, const Dual<2> plane, const float softness) const -> Stone_cut {
        const auto torn = [&] { return distinct ? chipped_border(edge / chip, opening) : placed(float2(0.0F), 1.0F).averaged(Profile<Crystal_border>{{-edge.value / chip}}, splinters); };
        const Dual<2> open = opening.value > 0.0F && edge.value > -FLT_MAX ? torn() : Dual<2>();
        const auto interior = [&] { return distinct ? saturate(-edge / easing) : Dual<2>(1.0F - Crystal_border{-edge.value / easing}.integral(1.0F).z); };
        const Dual<2> reached = wear > 0.0F && easing > 0.0F && edge.value > -FLT_MAX ? interior() : Dual<2>(1.0F);
        return {pressure * (softness * wear) * reached + open * chip - plane, open.value};
    }

    auto grain(const material_grain& kind, const Crystal& crystal, const Surface_location at) const -> Stone_cut {
        const auto worked = [&] {
            const bool distinct = crystal.cluster == 1.0F;
            const auto border = [&] {
                const auto& sites = crystal.sites;
                const auto wall = sites.wall(sites.other, INFINITY);
                const float scale = kind.size / metal::length(wall.slope / float3(1.0F, kind.elongation, 1.0F));
                return -sites.lifted(wall) * scale;
            };
            const auto broken = [&] {
                const float3 pole = shading::cap_direction(bearing(math_tau * crystal.draw.y), crystal.draw.w);
                const Dual<2> plane = spalled(pole, at.normal(), -along(dot(crystal.travel, pole), at));
                return distinct ? plane : hidden(plane, 1.0F);
            };
            const Dual<2> edge = distinct ? border() : Dual<2>(-0.5F * kind.size);
            return cut(edge, distinct, fracture > 0.0F ? broken() : Dual<2>(), 0.5F);
        };
        return kind.size > 0.0F && (wear > 0.0F || opening.value > 0.0F || fracture > 0.0F) ? worked() : plain();
    }

    auto applied(const material_stone_finish& finish, const Surface_state held, const Stone_cut cut) const -> Surface_state {
        const Dual<2> reached = 1.0F - held.pores;
        const auto polished = [&](const float own, const float exposed) { return metal::mix(finish.abraded(own, pressure.value * exposed), 1.0F, cut.opening * exposed); };
        const auto surface = with<&metal_surface_properties::roughness, &metal_surface_properties::coat_roughness>(held.surface,
            polished(held.surface.roughness, reached.value * (1.0F - held.surface.coat.a)),
            held.surface.coat.a > 0.0F ? polished(held.surface.coat_roughness, reached.value) : held.surface.coat_roughness);
        return finish.dressed(held.with<&Surface_state::surface>(surface), reached * cut.recession, mix(1.0F, finish.relief, reached));
    }
};

static inline auto bruised(const float3 color, const float bruising) -> float3 { return bruising > 0.0F ? deep_reflectance(absorption_ratio(color), float3(1.0F + bruising)) : color; }

static inline auto planed(const Surface_state held, const Dual<2> retained, const Dual<2> rise) -> Surface_state {
    const Dual<2> thickness = held.coat.without_unresolved_variance() - held.height.without_unresolved_variance();
    return held.with<&Surface_state::height, &Surface_state::coat>(held.height * retained + rise, mix(thickness, held.coat, retained) + rise);
}

static inline auto scored(const material_saw saw, const Surface_location at, const uint seed) -> Dual<2> {
    constexpr float mean_square_slope = 16.0F / 9.0F;
    const Strand_guide guide = saw.radius > 0.0F ? swept_guide(at, saw.angle, saw.radius) : straight_guide(at, saw.angle);
    const Dual<2> place = guide.across * (1.0F / saw.pitch);
    const float pass = metal::floor(place.value);
    const Dual<2> inside = place - (pass + 0.5F);
    const Dual<2> seen = noise_visibility(length(gradient(place.without_unresolved_variance())));
    return (squared(inside) * 4.0F - 1.0F) * (saw.depth * seen * unit_draws(int2(int(pass), 0), seed).x) + hidden(place, mean_square_slope * saw.depth * saw.depth, seen.value);
}

inline auto material_slabs::operator()(const Surface_state held) const -> Surface_state {
    constexpr float quarry = 32.0F;
    const float2 place = safe_div(held.stock.point.xy, extent);
    const float2 cell = metal::floor(place);
    const float2 inside = place - cell;
    const float2 pair = metal::floor(0.5F * cell);
    const auto matching = [&] { return float2(unit_draws(int2(pair), held.element).xy < mirrored); };
    const float2 flipped = (cell - 2.0F * pair) * (metal::any(mirrored != metal::rint(mirrored)) ? matching() : mirrored);
    const float2 facing = 1.0F - 2.0F * flipped;
    const bool2 cut = extent > 0.0F;
    const float2 local = metal::select(held.stock.point.xy, extent * (flipped + facing * inside), cut);
    const float2 page = metal::select(float2(0.0F), cell, cut);
    const float leaf = cut.x ? page.x + 0.5F * flipped.y : page.y;
    const int row = cut.x ? int(page.y - flipped.y) : 0;
    const float3 start = float(metal::any(cut)) * quarry * unit_draws(int4(row, 0, 0, 0), held.element).xyz;
    const metal::float3x3 block = turned(float3(0.0F, 0.0F, 1.0F), strike) * turned(float3(1.0F, 0.0F, 0.0F), dip) * turned(float3(0.0F, 0.0F, 1.0F), turn);
    const auto carried = [&](const float3 step) { return block * float3(facing * step.xy, step.z); };
    const float2 margin = extent * (0.5F - metal::abs(inside - 0.5F));
    const bool across = !cut.y || (cut.x && margin.x < margin.y);
    const float2 way = float2(across, !across) * metal::sign(inside - 0.5F);
    const Dual<2> edge(-(across ? margin.x : margin.y), float2(metal::dot(way, held.stock.dx.xy), metal::dot(way, held.stock.dy.xy)));
    return held.with<&Surface_state::stock, &Surface_state::edge, &Surface_state::element>(
        Surface_location{block * (float3(local, leaf * kerf + held.stock.point.z) + start), carried(held.stock.dx), carried(held.stock.dy)},
        metal::any(cut) ? max(edge, held.edge) : held.edge,
        metal::any(cut) ? hashed(int4(int2(page), 0, 0), held.element).x : held.element);
}

inline auto material_stone_finish::abraded(const float own, const float contact) const -> float {
    const float grit = roughness * roughness;
    return metal::sqrt(metal::sqrt(metal::min(1.0F, own * own * (own * own) + contact * (grit * grit))));
}

inline auto material_stone_finish::dressed(const Surface_state held, const Dual<2> recession, const Dual<2> retained) const -> Surface_state {
    constexpr uint blades = 2U;
    const auto crushed = [&](const float4 color) { return float4(bruised(color.rgb, bruising), color.a); };
    const auto surface = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius>(
        held.surface, crushed(held.surface.base), crushed(held.surface.subsurface), held.surface.subsurface_radius / float4(float3(1.0F + bruising), 1.0F));
    const auto swelled = [&] { return along(broken_face({.amplitude = swell, .reach = swell_pitch, .hurst = 1.0F, .ductility = 1.0F}, held.stock, seed), held.stock); };
    const auto struck = [&] {
        const float rise = safe_div(2.0F * swell, swell_pitch);
        const auto pitted = [&](const Dual<2> face, const Strewn<2> blow) { return min(face, (dot(blow.local, blow.local) - 1.0F) * (rise * blow.radius)); };
        const auto merged = [&](const Dual<2>, const Dual<2> pits, const Strewn_level level) {
            const Strewn_level once{.share = 1.0F - metal::exp(-level.share), .size = level.size, .seen = level.seen, .radius = level.radius, .spread = level.spread};
            return pits * level.seen + once.bowls(-rise);
        };
        return strewn<2>({.share = blows, .size = swell_pitch, .least = 0.5F}, held.site, seed, Dual<2>(0.0F), pitted, merged);
    };
    const Dual<2> dressed_face = (swell <= 0.0F     ? Dual<2>(0.0F)
                                     : blows > 0.0F ? struck()
                                                    : swelled())
                                 - recession + (saw.pitch > 0.0F && saw.depth > 0.0F ? scored(saw, held.site, branch(seed, blades)) : Dual<2>(0.0F));
    return planed(held.with<&Surface_state::surface>(surface), retained, dressed_face);
}

inline auto material_stone_finish::operator()(const Surface_state held) const -> Surface_state {
    const auto tool = Stone_tool::on(*this, held);
    const auto perimeter = [&] {
        const Dual<2> edge = -abs(held.edge);
        const Dual<2> bevel = fracture > 0.0F ? -fracture * max(edge + easing, 0.0F) : Dual<2>();
        return tool.cut(edge, true, bevel, 0.5F);
    };
    return tool.applied(*this, held, metal::abs(held.edge.value) < FLT_MAX ? perimeter() : tool.plain());
}

#endif
