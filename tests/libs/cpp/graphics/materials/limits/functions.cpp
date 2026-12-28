#include "functions.hpp"

#include <metal_stdlib>

#include "graphics/materials/aggregates/marks.h"
#include "graphics/materials/aggregates/packing.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/weathering/damp.h"
#include "graphics/materials/weathering/fading.h"
#include "graphics/materials/wood/sawing.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/surfaces/folding.h"
#include "graphics/shading/surfaces/lit_surface.h"
#include "graphics/shading/surfaces/properties.h"

namespace functions {

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

constexpr auto counted = [](const uint, const uint held) { return held + 1U; };

}

auto rounds(const std::uint32_t wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto rounds(const float wanted) -> std::uint32_t { return fold(Steps<most_rounds>(wanted), 0U, counted); }

auto octaves(const Octaves spectrum) -> std::uint32_t {
    return octave_fold(
        0U, metal_octaves_parameters{.detail = spectrum.detail, .roughness = spectrum.roughness, .lacunarity = spectrum.lacunarity}, [](const uint held, const auto) { return held + 1U; });
}

auto octave_limit() -> std::uint32_t { return metal_octaves_limit_count; }

auto mixed(const Surface& first, const Surface& second, const float share) -> Surface {
    return __builtin_bit_cast(Surface, phase_mixed(__builtin_bit_cast(metal_surface_properties, first), __builtin_bit_cast(metal_surface_properties, second), share));
}

auto pressed(const Marks& marks, const std::array<float, 2> at, const float texel, const float tile) -> Pressed {
    const material_marks struck{
        .clustering = {.reach = float3(2.5F, 2.5F, 0.0F), .contrast = marks.contrast},
        .share = marks.share,
        .size = 1.0F,
        .least = 0.5F,
        .abundance = 1.0F,
        .depth = 0.25F,
        .easing = marks.easing,
        .stretch = marks.stretch,
        .turn = 0.5F,
        .evenness = marks.evenness,
        .halvings = marks.halvings,
        .seed = 7U
    };
    const Dual<2> rise =
        struck.landed(Surface_location{float3(at[0], at[1], 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F), 1.0F, {{float3(tile, 0.0F, 0.0F), float3(0.0F, tile, 0.0F)}}}).rise;
    return {.depth = -rise.value, .steepness = (metal::length_squared(rise.slope) + rise.slope_variance()) / (texel * texel)};
}

auto stony(const float cut, const std::array<float, 2> at, const float texel) -> float {
    const std::array<material_sieve, 2> sieves{{{1.0F, 1.0F}, {0.7F, 0.0F}}};
    const material_packing sown{
        .grading = {.sieves = {.first = sieves.data(), .count = static_cast<std::uint32_t>(sieves.size())}},
        .shape = {.flatness = 1.0F, .elongation = 1.0F, .roundness = 1.0F},
        .volume = 0.1F,
        .seed = 7U
    };
    const Surface_location form{float3(at[0], at[1], 0.0F), float3(texel, 0.0F, 0.0F), float3(0.0F, texel, 0.0F)};
    const Particle_exposure sawn{.settings = {.cut = cut}};
    return sown.met(sawn.settings.section(form), sawn).occupied_share().value;
}

auto tilted(const Plane& plane, const std::array<float, 2> slope) -> std::array<float, 3> {
    const auto vector = [](const std::array<float, 3>& held) { return float3(held[0], held[1], held[2]); };
    const float3 normal = shading::Tangent_plane{vector(plane.across), vector(plane.down), vector(plane.outward)}.tilted(float2(slope[0], slope[1]));
    return {normal.x, normal.y, normal.z};
}

auto sawn(const Board& board, const std::array<float, 3> at) -> std::array<float, 3> {
    const material_sawing saw{.distance = 0.14F, .feed = board.feed, .kerf = board.kerf, .match = static_cast<material_match>(board.match)};
    const Surface_location own{float3(at[0], at[1], at[2]), float3(1e-4F, 0.0F, 0.0F), float3(0.0F, -1e-4F, 0.0F), -1.0F};
    const float3 log = saw.cut(unformed(own).with<&Surface_state::unit>(Surface_unit{.within = own, .address = int3(board.place[0], board.place[1], 0)})).point.value();
    return {log.x, log.y, log.z};
}

auto damp_height(const Wall wall, const float years) -> float {
    return material_capillary_height(
        {.thickness = wall.thickness, .suction = wall.suction, .water_content = wall.water_content, .evaporation = packed_float2(wall.evaporation, 0.0F), .open = packed_float2(1.0F, 0.0F)},
        years,
        0.0F,
        0.0F);
}

auto fading_dose(const float lightfastness, const float filtered) -> float { return material_fading_dose(lightfastness, filtered); }

auto folded(const std::span<const Crease> creases, const float relaxation, const std::array<float, 2> at, const float texel) -> Folded_sheet {
    const Sheet_stiffness stiffness{.thickness = 1.0e-4F, .relaxation = relaxation, .crossing = 3.0e-3F};
    const Creased_sheet flat = Creased_sheet::laid(Dual_vector<2, 2>{{{Dual<2>(at[0], float2(texel, 0.0F)), Dual<2>(at[1], float2(0.0F, texel))}}});
    const Creased_sheet found = fold(Steps<most_rounds>(uint(creases.size())), flat, [&](const uint index, const Creased_sheet held) {
        const Crease crease = creases[index];
        const Sheet_crease made{
            .from = packed_float2(crease.from[0], crease.from[1]),
            .to = packed_float2(crease.to[0], crease.to[1]),
            .angle = crease.angle,
            .taper = crease.taper,
            .band = 5.0e-4F,
            .crossing = Sheet_crossing(crease.crossing)
        };
        return creased(held, made, stiffness);
    });
    return {found.height.value, {found.height.slope.x / texel, found.height.slope.y / texel}, {found.drawn.x, found.drawn.y}};
}

auto worn(const std::span<const Loss> events, const float thickness) -> Worn {
    const Marked_wear all = fold(Steps<most_rounds>(uint(events.size())), Marked_wear{}, [&](const uint index, const Marked_wear held) {
        return held.joined(Marked_wear::of(Dual<2>(events[index].mean, float2(0.0F), metal::float2x2(0.0F), events[index].variance)));
    });
    return {all.bared(thickness), all.pierced(thickness).value, all.under(thickness).depth.value};
}

}
