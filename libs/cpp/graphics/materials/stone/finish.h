#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 2.0F) material_slabs {
    simd_float2 extent PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height of a slab, 0 for one that covers the wall");
    simd_float2 mirrored PARAMETER(parameter_unit_one, 0.0F, 1.0F, "1 where neighbors across and down open like the pages of a book, 0 where they follow each other");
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
    float wear PARAMETER(parameter_unit_meter, 0.0F, 0.005F, "Depth the softest mineral recedes") USUAL(0.0F, 0.0005F);
    float swell PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Height of the undulation a brush or flame leaves, or depth of a pit");
    float swell_pitch PARAMETER(parameter_unit_meter, 0.0001F, 0.5F, "Distance between swells");
    float blows PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Times a tool struck each place, every blow a pit as wide as the pitch, 0 for one continuous undulation");
    material_saw saw MEANING("Scores of the blade that cut the slab");
    float bruising PARAMETER(parameter_unit_one, 0.0F, 20.0F, "Light scattered by the crushed skin over that of the sound stone");
    float easing PARAMETER(parameter_unit_meter, 0.000001F, 0.01F, "Distance over which the rim of a crystal rounds off");
    float fracture PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Steepest slope of the planes crystals break along, 0 cutting them flat");
    float chip PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width of the splinters an abrasive tears out where crystals meet, 0 for none") USUAL(0.0F, 0.0005F);
    float chipping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the borders torn open") USUAL(0.0F, 0.4F);
    uint32_t seed MEANING("Draw of the undulation");
#ifdef __METAL_VERSION__
    auto dressed(const struct Surface_state held, const struct Stone_grain grain) const -> Surface_state;
#endif
    STAGE
} material_stone_finish;

// --- [PRESETS] -------------------------------------------------------------------------

PRESET material_slabs material_slabs_single = {.kerf = 0.024F};
PRESET material_slabs material_slabs_bookmatched = {.extent = {1.6F, 3.2F}, .mirrored = {1.0F, 0.0F}, .kerf = 0.024F};
PRESET material_slabs material_slabs_quadmatched = {.extent = {1.5F, 1.5F}, .mirrored = {1.0F, 1.0F}, .kerf = 0.024F};
PRESET material_slabs material_slabs_running = {.extent = {1.6F, 3.2F}, .kerf = 0.024F};
PRESET material_slabs material_slabs_tiles = {.extent = {0.6F, 0.6F}, .kerf = 0.3F};

PRESET material_stone_finish material_stone_finish_polished = {.roughness = 0.03F, .relief = 0.02F, .swell_pitch = 0.02F, .easing = 0.0002F};
PRESET material_stone_finish material_stone_finish_honed = {.roughness = 0.42F, .relief = 0.05F, .swell_pitch = 0.02F, .bruising = 0.25F, .easing = 0.0002F};
PRESET material_stone_finish material_stone_finish_sawn = {.roughness = 0.62F, .relief = 0.1F, .swell_pitch = 0.05F, .saw = {.pitch = 0.004F, .depth = 8.0e-5F, .radius = 0.6F}, .bruising = 1.0F, .easing = 0.0002F};
PRESET material_stone_finish material_stone_finish_leathered = {.roughness = 0.30F, .relief = 1.0F, .wear = 0.0005F, .swell = 0.0004F, .swell_pitch = 0.012F, .bruising = 0.1F, .easing = 0.0006F};
PRESET material_stone_finish material_stone_finish_flamed = {.roughness = 0.62F, .relief = 0.6F, .wear = 0.0003F, .swell = 0.0005F, .swell_pitch = 0.008F, .bruising = 1.2F, .easing = 0.0003F, .fracture = 0.45F};
PRESET material_stone_finish material_stone_finish_bush_hammered = {.roughness = 0.75F, .relief = 1.0F, .wear = 0.0003F, .swell = 0.0012F, .swell_pitch = 0.006F, .blows = 2.0F, .bruising = 2.0F, .easing = 0.0004F, .fracture = 0.9F};

#ifdef __METAL_VERSION__

#include "../structure/fractures.h"
#include "../structure/strands.h"
#include "../../shading/pigment.h"
#include "../../shading/strewing.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Stone_grain {
    float softness;
    Dual<2> edge;
    Dual<2> plane;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto bruised(const float3 color, const float bruising) -> float3 { return bruising > 0.0F ? deep_reflectance(absorption_ratio(color), float3(1.0F + bruising)) : color; }

static inline auto scored(const material_saw saw, const Surface_location at, const uint seed) -> Dual<2> {
    constexpr float mean_square_slope = 16.0F / 9.0F;
    const Strand_guide guide = saw.radius > 0.0F ? swept_guide(at, saw.angle, saw.radius) : straight_guide(at, saw.angle);
    const Dual<2> place = guide.across * (1.0F / saw.pitch);
    const float pass = metal::floor(place.value);
    const Dual<2> inside = place - (pass + 0.5F);
    const float seen = noise_visibility(metal::length(place.slope));
    return (inside * inside * 4.0F - 1.0F) * (saw.depth * seen * unit_draws(int2(int(pass), 0), seed).x) + hidden(place, mean_square_slope * saw.depth * saw.depth, seen);
}

inline auto material_slabs::operator()(const Surface_state held) const -> Surface_state {
    constexpr float quarry = 32.0F;
    const float2 place = safe_div(held.stock.point.xy, extent);
    const float2 cell = metal::floor(place);
    const float2 inside = place - cell;
    const float2 flipped = mirrored * (cell - 2.0F * metal::floor(0.5F * cell));
    const float2 facing = 1.0F - 2.0F * flipped;
    const bool2 cut = extent > 0.0F;
    const float2 local = metal::select(held.stock.point.xy, extent * (flipped + facing * inside), cut);
    const float2 page = metal::select(float2(0.0F), cell, cut);
    const float leaf = page.x + 0.5F * flipped.y;
    const float3 start = float(metal::any(cut)) * quarry * unit_draws(int4(int(page.y - flipped.y), 0, 0, 0), held.element).xyz;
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

inline auto material_stone_finish::dressed(const Surface_state held, const Stone_grain grain) const -> Surface_state {
    constexpr uint blades = 2U;
    const float coated = float(held.surface.coat.a > 0.0F);
    const auto crushed = [&](const float4 color) { return float4(bruised(color.rgb, bruising), color.a); };
    const auto worn_smooth = [&](const float own, const float reached) { return metal::mix(own, metal::sqrt(metal::length(float2(own * own, roughness * roughness))), reached); };
    const auto torn = [&] {
        constexpr uint splinters = 1U;
        constexpr float run = 6.0F;
        return saturate(grain.edge * (1.0F / chip) + undulation(held.stock, float3(run * chip), branch(seed, splinters)) + normal_quantile(chipping));
    };
    const Dual<2> open = chip > 0.0F && chipping > 0.0F && grain.edge.value > -INFINITY ? torn() : Dual<2>(0.0F);
    const auto surface = with<&metal_surface_properties::base, &metal_surface_properties::subsurface, &metal_surface_properties::subsurface_radius, &metal_surface_properties::roughness, &metal_surface_properties::coat_roughness>(held.surface,
        crushed(held.surface.base),
        crushed(held.surface.subsurface),
        held.surface.subsurface_radius / float4(float3(1.0F + bruising), 1.0F),
        metal::mix(worn_smooth(held.surface.roughness, 1.0F - coated), 1.0F, (1.0F - coated) * open.value),
        metal::mix(worn_smooth(held.surface.coat_roughness, coated), 1.0F, coated * open.value));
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
    const auto spalled = [&] {
        const float steepness = metal::length(grain.plane.slope) / metal::max(held.stock.footprint(), FLT_MIN);
        return grain.plane * metal::rsqrt(1.0F + steepness * steepness / (fracture * fracture));
    };
    const auto receded = [&] { return saturate(grain.edge * (-1.0F / easing)) * (-grain.softness * wear); };
    const Dual<2> dressed_face = (grain.softness * wear > 0.0F ? receded() : Dual<2>(0.0F)) + (swell <= 0.0F ? Dual<2>(0.0F) : blows > 0.0F ? struck() : swelled()) + (fracture > 0.0F ? spalled() : Dual<2>(0.0F)) - open * chip + (saw.pitch > 0.0F && saw.depth > 0.0F ? scored(saw, held.site, branch(seed, blades)) : Dual<2>(0.0F));
    return held.with<&Surface_state::surface>(surface).raised(held.height * (relief - 1.0F) + dressed_face);
}

inline auto material_stone_finish::operator()(const Surface_state held) const -> Surface_state { return dressed(held, {.softness = 0.0F, .edge = -INFINITY, .plane = 0.0F}); }

#endif
