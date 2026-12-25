#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "../structure/strands.h"

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.5F) material_strokes {
    packed_float2 pass PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Side of a patch worked in one direction and width of the tool across it, 0 for a layer thrown or poured all at once");
    float overlap PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Share of a patch the next one laps");
    float missed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the patches the tool skipped");
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean direction of the passes");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a patch from that direction");
    float bow PARAMETER(parameter_unit_per_meter, -20.0F, 20.0F, "Curvature of a pass, as an arm sweeps a trowel") USUAL(0.0F, 4.0F);
    float feather PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which a pass thins out at its edges and frays") USUAL(0.001F, 0.05F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge pushed out beside the tool") USUAL(0.0F, 0.0005F);
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the load between passes over the mean");
    float spending PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Load the tool lost from the start of a pass to its end over the mean");
    material_strands marks MEANING("Grooves and ridges bristles, stones or an edge draw along a pass");
    packed_float2 stipple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length along the pass and width of the lumps nap, droplets or a sponge leave, 0 for none") USUAL(0.0F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the lumps") USUAL(0.0F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of their size keeps, round lumps at 0 and ragged ones above") USUAL(0.45F, 0.75F);
    float peaking PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Lumps stand up as peaks above 0 and sink as pits below it");
    uint32_t seed MEANING("Draw of the hand");
#ifdef __METAL_VERSION__
    auto laid(const struct Surface_location at, const float leveling) const -> struct Stroked;
#endif
    STAGE
} material_strokes;

#ifdef __METAL_VERSION__

#include "../structure/fractures.h"
#include "../structure/relief.h"
#include "../weathering/fronts.h"

struct Stroked {
    Dual<2> rise = 0.0F;
    Dual<2> load = 1.0F;
    Dual<2> cover = 1.0F;
    float3 spread = 0.0F;

    friend auto operator+(const Stroked below, const Stroked above) -> Stroked {
        return {
            mix(below.rise, above.rise, above.cover),
            mix(below.load, above.load, above.cover),
            below.cover + above.cover * (1.0F - below.cover),
            metal::mix(below.spread, above.spread, above.cover.value)
        };
    }
};

struct Stroke_patch {
    Strand_guide path;
    Dual<2> inside = -INFINITY;
    float order = -1.0F;
    uint key = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leveled_share(const float leveling, const float wavelength) -> float {
    const float ratio = safe_div(leveling, wavelength);
    return metal::exp(-(ratio * ratio) * (ratio * ratio));
}

static inline auto peaked(const Dual<2> standard, const float peaking) -> Dual<2> {
    const float level = metal::exp(peaking * standard.value);
    return peaking == 0.0F ? standard : standard.mapped((level - 1.0F) / peaking, level, peaking * level);
}

static inline auto tooled(const material_strokes tool, const Strand_guide path, const float leveling, const uint key) -> Stroked {
    const auto drawn = [&] { return with<&material_strands::seed>(tool.marks, branch(tool.marks.seed, key)).drawn<material_strand_tooled>(path); };
    const auto dabbed = [&] {
        const Surface_location run{float3(path.along.value, path.across.value, 0.0F), float3(path.along.slope.x, path.across.slope.x, 0.0F), float3(path.along.slope.y, path.across.slope.y, 0.0F)};
        const float scale = metal::max(leveling / run.footprint(), 1.0F);
        const float3 pitch(tool.stipple[0], tool.stipple[1], metal::min(tool.stipple[0], tool.stipple[1]));
        const Dual<2> lumps = ruggedness({run.point, run.dx * scale, run.dy * scale}, pitch, tool.persistence, branch(tool.seed, key));
        return peaked(Dual<2>(lumps.value, lumps.slope / scale, lumps.curvature * (1.0F / (scale * scale)), 0.0F, scale > 1.0F ? 0.0F : lumps.slope_variance), tool.peaking) * tool.relief;
    };
    const Strand_sample grooves = tool.marks.density > 0.0F ? drawn() : empty_strands();
    const float kept = leveled_share(leveling, 2.0F * tool.marks.width);
    return {.rise = grooves.height * kept + (tool.relief > 0.0F && tool.stipple.y > 0.0F ? dabbed() : Dual<2>()), .spread = grooves.spread * (kept * kept)};
}

inline auto material_strokes::laid(const Surface_location at, const float leveling) const -> Stroked {
    const float straying = overlap / (1.0F - overlap);
    const material_strokes tool = *this;
    const float2 size(pass);
    const float pitch = size.x * (1.0F - overlap);
    const auto worked = [&] {
        const Dual<2> fray = feather > 0.0F ? unit_fields(at, 4.0F * feather, brownian, branch(seed, 1U))[0] * (feather / farthest_deviation) : Dual<2>();
        const auto placed = [&](const int2 cell) -> Stroke_patch {
            const uint4 words = hashed(int4(cell, 0, 0), seed);
            const float4 draws = unit_draws(words);
            const float own = unit_draws(uint2(words.x << 16U)).x;
            const float2 heading = bearing(direction + swing * (2.0F * draws.z - 1.0F));
            const float2 aside(-heading.y, heading.x);
            const float2 center = (float2(cell) + 0.5F + straying * (draws.xy - 0.5F)) * pitch;
            const Dual<2> along = plane_axis(at, heading) - metal::dot(center, heading);
            const Dual<2> across = plane_axis(at, aside) - metal::dot(center, aside) + squared(along) * (0.5F * bow);
            return {{along, across, false}, 0.5F * size.x - max(abs(along), abs(across)) + fray, own < missed ? -1.0F : draws.w, words.y};
        };
        struct Ranked {
            Stroke_patch top;
            Stroke_patch under;
        };
        const int2 home = int2(metal::floor(at.point.xy / pitch));
        const Ranked seen = fold(Steps<9U>(), Ranked{}, [&](const uint index, const Ranked held) {
            const Stroke_patch next = placed(home + int2(int(index % 3U), int(index / 3U)) - 1);
            const bool lies = next.order >= 0.0F && next.inside.value > -0.5F * (feather + metal::length(next.inside.slope));
            return !lies ? held : next.order > held.top.order ? Ranked{next, held.top} : next.order > held.under.order ? Ranked{held.top, next} : held;
        });
        const auto painted = [&](const Stroke_patch patch) -> Stroked {
            const float width = size.y > 0.0F ? metal::min(size.y, size.x) : size.x;
            const float lane = metal::floor(patch.path.across.value / width);
            const float4 draws = unit_draws(hashed(int4(int(lane), 0, 0, 0), patch.key));
            const Dual<2> travel = patch.path.along * (metal::copysign(1.0F, draws.x - 0.5F) / size.x);
            const Dual<2> beside = 0.5F * width - abs(patch.path.across - (lane + 0.5F) * width);
            const Stroked own = tooled(tool, patch.path, leveling, patch.key);
            const Dual<2> ridge = bead > 0.0F && feather > 0.0F ? exp(beside * (-1.0F / feather)) * (bead * leveled_share(leveling, 2.0F * feather)) : Dual<2>();
            return {own.rise + ridge, max(1.0F + load * (2.0F * draws.y - 1.0F) - travel * spending, 0.0F), coverage(-patch.inside, feather), own.spread};
        };
        const Stroked ground{.cover = 1.0F - metal::ceil(missed)};
        const Stroked above = seen.top.order >= 0.0F ? painted(seen.top) : Stroked{.cover = 0.0F};
        return (seen.under.order >= 0.0F && above.cover.value < 1.0F ? ground + painted(seen.under) : ground) + above;
    };
    return size.x > 0.0F ? worked() : tooled(tool, straight_guide(at, direction), leveling, 0U);
}

inline auto material_strokes::operator()(const Surface_state held) const -> Surface_state {
    const Stroked hand = laid(held.site, 0.0F);
    return held.with<&Surface_state::surface>(roughened(held.surface, hand.spread, held.site)).raised(hand.rise);
}

#endif
