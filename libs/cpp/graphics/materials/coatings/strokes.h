#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/strands.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/fractures.h"
#include "graphics/materials/structure/relief.h"
#include "graphics/materials/weathering/fronts.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/signed_distance.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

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
    auto laid(const struct Surface_location at, const float leveling) const -> struct Stroke_sample;
#endif
    STAGE
} material_strokes;

#ifdef __METAL_VERSION__

struct Stroke_sample {
    Dual<2> rise = 0.0F;
    Dual<2> load = 1.0F;
    Dual<2> cover = 1.0F;
    float3 spread = 0.0F;
};

struct Stroke_patch {
    Strand_guide path;
    Dual<2> inside = -INFINITY;
    float order = -1.0F;
    uint key = 0U;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto leveling_response(const float leveling, const float wavelength) -> float {
    const float ratio = safe_div(leveling, wavelength);
    return metal::exp(-(ratio * ratio) * (ratio * ratio));
}

static inline auto shape_stipple(const Dual<2> standard, const float peaking) -> Dual<2> {
    const float level = metal::exp(peaking * standard.value);
    return peaking == 0.0F ? standard : standard.mapped((level - 1.0F) / peaking, level, peaking * level);
}

static inline auto sample_tool_marks(const material_strokes tool, const Strand_guide path, const float leveling, const uint key) -> Stroke_sample {
    const auto drawn = [&] { return with<&material_strands::seed>(tool.marks, branch(tool.marks.seed, key)).drawn<material_strand_tooled / 2U, Tooled_relief>(path); };
    const auto dabbed = [&] {
        const Surface_location run{float3(path.along.value, path.across.value, 0.0F), float3(path.along.slope.x, path.across.slope.x, 0.0F), float3(path.along.slope.y, path.across.slope.y, 0.0F)};
        const float scale = metal::max(safe_div(leveling, run.footprint()), 1.0F);
        const float3 pitch(tool.stipple[0], tool.stipple[1], metal::min(tool.stipple[0], tool.stipple[1]));
        const Dual<2> lumps = ruggedness(Surface_location{run.point, run.dx * scale, run.dy * scale}, pitch, tool.persistence, branch(tool.seed, key));
        const metal::float2x2 frame(1.0F / scale);
        return shape_stipple((scale > 1.0F ? lumps.without_unresolved_variance() : lumps).pulled_back(frame), tool.peaking) * tool.relief;
    };
    const Tooled_relief grooves = tool.marks.active() ? drawn() : Tooled_relief{};
    const float kept = leveling_response(leveling, 2.0F * tool.marks.width);
    return {.rise = grooves.height * kept + (tool.relief > 0.0F && metal::all(float2(tool.stipple) > 0.0F) ? dabbed() : Dual<2>()), .spread = grooves.spread * (kept * kept)};
}

inline auto material_strokes::laid(const Surface_location at, const float leveling) const -> Stroke_sample {
    const float straying = overlap / (1.0F - overlap);
    const material_strokes tool = *this;
    const float2 size(pass);
    const float pitch = size.x * (1.0F - overlap);
    const auto worked = [&] {
        constexpr uint rows = 5U;
        constexpr uint candidates = rows * rows;
        constexpr uint lanes = Ranking<candidates>::lanes;
        constexpr uint slots = (candidates + lanes - 1U) / lanes * lanes;
        const float fade = metal::min(feather, 0.25F * size.x);
        const float width = size.y > 0.0F ? metal::min(size.y, size.x) : size.x;
        const Dual<2> fray = fade > 0.0F ? unit_fields(at, 4.0F * fade, brownian, branch(seed, 1U))[0] * (fade / farthest_deviation) : Dual<2>();
        const int2 home = int2(metal::floor(at.point.xy / pitch));
        const auto placed = [&](const int2 cell) -> Stroke_patch {
            const uint4 words = hashed(int4(cell, 0, 0), seed);
            const float4 draws = unit_draws(words);
            const float own = unit_draws(uint2(words.x << 16U)).x;
            const float2 heading = bearing(direction + swing * (2.0F * draws.z - 1.0F));
            const float2 aside(-heading.y, heading.x);
            const float2 center = (float2(cell) + 0.5F + straying * (draws.xy - 0.5F)) * pitch;
            const Dual<2> along = plane_axis(at, heading) - metal::dot(center, heading);
            const Dual<2> across = plane_axis(at, aside) - metal::dot(center, aside);
            const Dual<2> run = across + squared(along) * (0.5F * bow);
            return {{along, run, false}, 0.5F * size.x - max(abs(along), abs(across)) + fray, own < missed ? -1.0F : draws.w, words.y};
        };
        const auto patch_at = [&](const uint index) { return placed(home + int2(int(index % rows), int(index / rows)) - int(rows / 2U)); };
        const auto seen = fold(Steps<candidates>(), Ranking<slots>{}, [&](const uint index, const auto held) {
            const Stroke_patch next = patch_at(index);
            return next.order >= 0.0F && coverage(-next.inside, fade).value > 0.0F ? held.met(-next.order, index) : held;
        });
        struct Pass_coverage {
            Stroke_patch dominant;
            Dual<2> imprint;
            Dual<2> ridge;
            Dual<2> load;
            Dual<2> cover;
            float power;
            metal::float3x3 crossing = metal::float3x3(0.0F);
        };
        const auto projection = [](const metal::float2x2 frame) {
            const auto square = [](const float2 v) { return float3(v * v, v.x * v.y); };
            return metal::float3x3(square(frame[0]), square(frame[1]), float3(2.0F * frame[0] * frame[1], metal::dot(frame[0], frame[1].yx)));
        };
        const auto painted = [&](const Pass_coverage below, const Stroke_patch patch) -> Pass_coverage {
            const float lane = metal::floor(patch.path.across.value / width);
            const auto draws = unit_draws(pcg(uint3(patch.key, 2U, 0U)));
            const Dual<2> travel = patch.path.along * (metal::copysign(1.0F, draws.x - 0.5F) / size.x);
            const Dual<2> beside = 0.5F * width - abs(patch.path.across - (lane + 0.5F) * width);
            const Dual<2> pressed = max(1.0F + load * (2.0F * draws.y - 1.0F) - travel * spending, 0.0F);
            const Dual<2> ridge = bead > 0.0F && fade > 0.0F ? exp(beside * (-1.0F / fade)) * (bead * leveling_response(leveling, 2.0F * fade)) : Dual<2>();
            const Dual<2> visible = (1.0F - below.cover) * coverage(-patch.inside, fade);
            const Dual<2> amount = visible * pressed;
            const float power = amount.value * pressed.value;
            const bool foremost = amount.value > below.imprint.value;
            const Strand_guide crossed = foremost ? below.dominant.path : patch.path;
            return {
                foremost ? patch : below.dominant,
                max(below.imprint, amount),
                below.ridge + ridge * amount,
                below.load + amount,
                below.cover + visible,
                foremost ? power : below.power,
                below.crossing + projection(crossed.metric()) * (foremost ? below.power : power)
            };
        };
        const Pass_coverage passes = fold(
            Steps<candidates>(),
            Pass_coverage{},
            [&](const uint rank, const Pass_coverage held) { return seen.order(rank) < INFINITY ? painted(held, patch_at(seen.visit(rank))) : held; },
            [](const Pass_coverage held) { return held.cover.value < 1.0F; });
        const Dual<2> filled = missed == 0.0F ? 1.0F - passes.cover : Dual<2>();
        const Dual<2> covered = passes.cover + filled;
        const Dual<2> area = covered.value > 0.0F ? covered : Dual<2>(1.0F);
        const Stroke_sample imprint = passes.power > 0.0F ? sample_tool_marks(tool, passes.dominant.path, leveling, passes.dominant.key) : Stroke_sample{};
        const Dual<2> resolved = max(2.0F * passes.imprint - passes.load, 0.0F);
        const float unresolved = metal::max(passes.power - resolved.value * resolved.value / area.value, 0.0F);
        const auto slopes = Dual<2>::outer(imprint.rise.slope, imprint.rise.slope) + imprint.rise.slope_covariance;
        const float3 variance(slopes[0].x, slopes[1].y, slopes[0].y);
        const auto frame = passes.dominant.path.metric();
        const auto inverse = metal::float2x2(frame[1].y, -frame[0].y, -frame[1].x, frame[0].x) * safe_div(1.0F, metal::determinant(frame));
        const float3 crossed = passes.crossing * (projection(inverse) * (imprint.spread + variance));
        const float3 spread = imprint.spread * passes.power + variance * unresolved + crossed;
        return Stroke_sample{(passes.ridge + imprint.rise * resolved) / area, (passes.load + filled) / area, covered, spread};
    };
    return size.x > 0.0F ? worked() : sample_tool_marks(tool, straight_guide(at, direction), leveling, 0U);
}

inline auto material_strokes::operator()(const Surface_state held) const -> Surface_state {
    const Stroke_sample hand = laid(held.site, 0.0F);
    return held.with<&Surface_state::surface>(roughened(held.surface, hand.spread, held.site)).raised(hand.rise * hand.cover);
}

#endif
