#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(wear, 0.3F) material_impact {
    packed_float2 center PARAMETER(parameter_unit_meter, -100.0F, 100.0F, "Place of the blow");
    float hole PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius of what the blow knocked out") USUAL(0.0F, 0.02F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance over which cracks thin out by 2.72, 0 for none") USUAL(0.03F, 1.0F);
    uint32_t spokes PARAMETER(parameter_unit_one, 0, 256, "Cracks that run out from the blow") USUAL(8U, 60U);
    float unevenness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a spoke or a ring from its place, over the distance to the next") USUAL(0.3F, 0.9F);
    float straying PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Deviation of a spoke from its line, over the distance to the next") USUAL(0.0F, 0.4F);
    float first PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Radius of the innermost ring") USUAL(0.003F, 0.05F);
    float growth PARAMETER(parameter_unit_one, 1.05F, 10.0F, "Radius of each ring over the one inside it") USUAL(1.3F, 2.2F);
    float rings PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the shards near the blow a ring crosses") USUAL(0.2F, 0.9F);
    float opening PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Width a crack shows") USUAL(0.00005F, 0.0005F);
    float glint PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light a crack turns back");
    float crushed PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance past the hole over which the body is crushed white") USUAL(0.0F, 0.02F);
    float tilt PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Standard deviation of the slope of a shard") USUAL(0.0F, 0.03F);
    uint32_t seed MEANING("Draw of the cracks");
    STAGE
} material_impact;

#ifdef __METAL_VERSION__

#include "graphics/materials/structure/relief.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/materials/weathering/handling.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_impact::operator()(const Surface_state held) const -> Surface_state {
    struct Border {
        Dual<2> below;
        Dual<2> above;
        int index;
    };

    const auto struck = [&] {
        const Surface_location at = held.site;
        const float pixel = at.footprint();
        const Strand_guide polar = round_guide(at, float2(center));
        const Dual<2> radius = polar.across;
        const float count = float(spokes);
        const auto bounded = [&](const Dual<2> place, const float around, const uint stream) {
            const auto named = [&](const int index) { return around > 0.0F ? index - int(around) * int(metal::floor(float(index) / around)) : index; };
            const auto stands = [&](const int index) { return float(index) + unevenness * (unit_draws(int2(named(index), 0), stream).x - 0.5F); };
            const int whole = int(metal::floor(place.value));
            const int index = whole - int(stands(whole) > place.value) + int(stands(whole + 1) <= place.value);
            return Border{place - stands(index), stands(index + 1) - place, named(index)};
        };
        const float interval = metal::log(growth);
        const Dual<2> octave = log(max(radius, first) / first) / interval;
        const Surface_location run{float3(octave.value, 0.0F, 0.0F), float3(octave.slope.x, 0.0F, 0.0F), float3(octave.slope.y, 0.0F, 0.0F)};
        const Dual<2> strayed = straying > 0.0F ? undulation(run, float3(1.0F), branch(seed, 1U)) * straying : Dual<2>(0.0F);
        const Border sector = bounded(polar.along * count + strayed, count, branch(seed, 2U));
        const uint sector_key = branch(branch(seed, 3U), uint(sector.index));
        const Border band = bounded(octave + unit_draws(uint2(sector_key)).x, 0.0F, sector_key);
        const uint shard = branch(sector_key, as_type<uint>(band.index));
        const float left = metal::exp(-radius.value / reach);
        const auto kept = [&](const uint key, const float share) { return float(unit_draws(uint2(key)).x < share); };
        const float arc = math_tau / count;
        const auto line = [&](const Dual<2> away, const float gap) {
            const Dual<2> resolved = band_coverage(away, 0.5F * opening);
            return gap > 0.0F ? mix(Dual<2>(metal::min(opening / gap, 1.0F)), resolved, noise_visibility(pixel / gap)) : Dual<2>(float(opening > 0.0F));
        };
        const auto edge_of = [&](const Border border, const Dual<2> scale) { return min(border.below, border.above) * scale; };
        const bool near_next = sector.above.value < sector.below.value;
        const uint spoke_key = branch(branch(seed, 4U), uint(near_next ? (sector.index + 1) % int(spokes) : sector.index));
        const uint ring_key = branch(sector_key, as_type<uint>(band.index + int(band.above.value < band.below.value)));
        const Dual<2> beside = edge_of(sector, radius * arc);
        const Dual<2> across = edge_of(band, radius * interval);
        const Dual<2> spoke = line(beside, radius.value * arc) * kept(spoke_key, 2.0F * left);
        const Dual<2> ring = line(across, radius.value * interval) * kept(ring_key, rings * left) * coverage(first - radius);
        const Dual<2> cracked = spoke + ring - spoke * ring;
        const Dual<2> rim = radius - hole * (1.0F + 0.5F * unevenness * (2.0F * unit_draws(uint2(sector_key, 1U)).x - 1.0F));
        const float powder = crushed > 0.0F ? metal::exp(-metal::max(rim.value, 0.0F) / crushed) : 0.0F;
        const float2 leaned = tilt * left * normal_quantile(unit_draws(pcg(uint4(shard, seed, 5U, 0U))).xy);
        const Dual<2> rise = (beside * leaned.x + across * leaned.y) * (1.0F - cracked);
        const Surface_state broken = held.replaced(matte(beneath(held.surface, float3(1.0F)), 1.0F), metal::max(cracked.value * glint, powder), held.constituent).raised(rise);
        const float standing = hole > 0.0F ? 1.0F - coverage(rim).value : 1.0F;
        return broken.with<&Surface_state::surface, &Surface_state::edge>(
            with<&metal_surface_properties::opacity>(broken.surface, broken.surface.opacity * standing), hole > 0.0F ? max(held.edge, -rim) : held.edge);
    };
    return spokes > 0U && metal::min(reach, first) > 0.0F && growth > 1.0F ? struck() : held;
}

#endif
