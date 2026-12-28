#pragma once

#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"
#include "strands.h"

#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/fields/gaussian_field.h"
#include "graphics/shading/fields/guides.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#include "relief.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum material_application_path : uint32_t {
    material_application_path_line MEANING("Side by side across a patch, bowed as an arm sweeps"),
    material_application_path_circle MEANING("Round the middle of a patch, as a sponge or a pad is worked")
} material_application_path;

typedef struct ROLE(finish, 0.5F) material_application {
    packed_float2 pass PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Side of a patch worked in one direction and width of the tool across it, 0 for a layer thrown or poured all at once");
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a patch along its passes, from 1 to 8 sides, 0 for one as long as its side. A patch one tool wide is a single stroke")
        USUAL(0.0F, 1.0F);
    material_application_path path MEANING("Way the tool runs within a patch");
    float overlap PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Share of a patch the next one laps");
    float lap PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the tool that runs over the pass beside it, where the load of both adds up") USUAL(0.0F, 0.3F);
    float missed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the patches the tool skipped");
    float ordered PARAMETER(parameter_unit_one, -1.0F, 1.0F, "How far patches follow one another row by row, each over the last, 0 in any order and below 0 from the other side");
    packed_float2 day PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height worked in one go, the next one lapping it to the right and below, 0 for a face worked without a stop")
        USUAL(0.0F, 6.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean direction of the passes");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a patch from that direction");
    material_guide turn MEANING("Further turn of a patch in radians, read over the whole patch, so passes follow a drawing, an edge or the piece they are laid on");
    float bow PARAMETER(parameter_unit_per_meter, -20.0F, 20.0F, "Curvature of a pass, as an arm sweeps a trowel") USUAL(0.0F, 4.0F);
    float feather PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which a pass thins out at its edges and frays") USUAL(0.001F, 0.05F);
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge pushed out beside the tool") USUAL(0.0F, 0.0005F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge left across a pass where the tool lifts") USUAL(0.0F, 0.001F);
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the load between passes over the mean");
    float spending PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Load the tool lost from the start of a pass to its end over the mean");
    float dry PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Load over the mean below which a pass breaks into streaks and bares what lies under it, 0 for a tool that never runs dry") USUAL(0.0F, 1.0F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the streaks of a dry pass") USUAL(0.0005F, 0.01F);
    material_strands marks MEANING("Grooves and ridges bristles, stones or an edge draw along a pass");
    packed_float2 stipple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length along the pass and width of the lumps nap, droplets or a sponge leave, 0 for none") USUAL(0.0F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the lumps") USUAL(0.0F, 0.005F);
    float persistence PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Height each halving of their size keeps, round lumps at 0 and ragged ones above") USUAL(0.45F, 0.75F);
    float peaking PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Lumps stand up as peaks above 0 and sink as pits below it");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and open pores a pass of mean load closes");
    float darkening PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Change of tone where the heaviest pass closed the skin, below 0 darker") USUAL(-0.5F, 0.0F);
    uint32_t seed MEANING("Draw of the hand");
#ifdef __METAL_VERSION__
    auto laid(const Surface_location at, const float leveling, const Dual<2> stray = 0.0F, const Pattern_period period = {}) const -> struct Application_sample;
    auto marked(const Strand_guide along, const float leveling, const uint key) const -> struct Application_sample;
#endif
    STAGE
} material_application;

#ifdef __METAL_VERSION__

struct Application_sample {
    Dual<2> rise MEANING("Meters the tool raised or cut, over the mean of the layer") = 0.0F;
    Dual<2> load MEANING("Matter laid over the mean") = 1.0F;
    Dual<2> cover MEANING("Share of the face the passes touched") = 1.0F;
    float3 spread MEANING("Slopes a pixel hides inside the marks") = 0.0F;
    Strand_guide path MEANING("Way along and across the pass on top, from the middle of its patch") = {};
    uint key MEANING("Draw of that patch") = 0U;
    uint day MEANING("Draw of the day it was laid on, 0 for a face worked without a stop") = 0U;
    Dual<2> closed MEANING("Share of the roughness and open pores the passes closed") = 0.0F;
    float tone MEANING("Tone over that of the untouched face") = 1.0F;
};

struct Application_patch {
    Strand_guide path;
    Dual<2> edge MEANING("Meters inside the patch before it frays") = -INFINITY;
    float order = 0.0F;
    uint key = 0U;
    uint day = 0U;
};

struct Application_lane {
    Dual<2> load;
    Dual<2> ridge;
};

struct Application_cover {
    Application_patch dominant;
    Dual<2> imprint;
    Dual<2> ridge;
    Dual<2> load;
    Dual<2> cover;
    Dual<2> reached;
    float power;
    metal::float3x3 crossing = metal::float3x3(0.0F);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

static inline auto leveling_response(const float leveling, const float wavelength) -> float {
    const float ratio = safe_div(leveling, wavelength);
    return metal::exp(-(ratio * ratio) * (ratio * ratio));
}

static inline auto shape_stipple(const Dual<2> standard, const float peaking) -> Dual<2> {
    const float level = metal::exp(peaking * standard.value);
    return peaking == 0.0F ? standard : standard.mapped((level - 1.0F) / peaking, level, peaking * level);
}

[[gnu::always_inline]] inline auto material_application::marked(const Strand_guide along, const float leveling, const uint key) const -> Application_sample {
    const auto dabbed = [&] {
        const Surface_location run = along.location();
        const float scale = metal::max(safe_div(leveling, run.footprint()), 1.0F);
        const float3 pitch(stipple[0], stipple[1], metal::min(stipple[0], stipple[1]));
        const Dual<2> lumps = ruggedness(Surface_location{run.point, run.dx * scale, run.dy * scale}, pitch, persistence, branch(seed, key));
        return shape_stipple((scale > 1.0F ? lumps.without_unresolved_variance() : lumps).pulled_back(metal::float2x2(1.0F / scale)), peaking) * relief;
    };
    const auto drawn = [&] { return with<&material_strands::seed>(marks, branch(marks.seed, key)).drawn<material_strand_tooled / 2U, Tooled_relief>(along); };
    const Tooled_relief grooves = marks.active() ? drawn() : Tooled_relief{};
    const float kept = leveling_response(leveling, 2.0F * marks.width);
    const bool lumpy = relief > 0.0F && metal::all(float2(stipple) > 0.0F);
    return {.rise = grooves.height * kept + (lumpy ? dabbed() : Dual<2>()), .spread = grooves.spread * (kept * kept), .path = along, .key = key};
}

// --- [PASSES]

[[gnu::always_inline]] inline auto material_application::laid(const Surface_location at, const float leveling, const Dual<2> stray, const Pattern_period period) const -> Application_sample {
    const auto worked = [&] {
        constexpr uint deepest = 12U;
        constexpr uint2 most(6U, 18U);
        constexpr float longest = 8.0F;
        constexpr float later = 256.0F;
        const bool circling = path == material_application_path_circle;
        const float straying = overlap / (1.0F - overlap);

        const float2 stated(circling ? pass[0] : metal::clamp(length, pass[0], longest * pass[0]), pass[0]);
        const float2 heading = bearing(direction);
        const float2 pitch = stated * (1.0F - overlap);
        const Repeating_lattice lattice = repeating(metal::float2x2(heading * pitch.x, float2(-heading.y, heading.x) * pitch.y), period.length);
        const float2 fitted(metal::length(lattice.cell[0]), metal::length(lattice.cell[1]));
        const float2 size = stated * fitted / pitch;
        const float2 half_size = 0.5F * size;
        const metal::float2x2 base = rotation(lattice.cell[0] / fitted.x);
        const Lattice_repeat days = Lattice_repeat::fitted(period, float2(day));
        const auto day_at = [&](const float2 point) { return metal::select(float2(0.0F), metal::floor(point / days.pitch), days.pitch > 0.0F); };
        const float2 today = day_at(at.point.xy);

        const float pixel = at.footprint();
        const float seen = noise_visibility(pixel / metal::min(fitted.x, fitted.y));
        const float fade = metal::min(feather, 0.25F * size.y);
        const float border = 1.5F * fade + 0.5F * metal::min(pixel, size.y);
        const float widest = turn.field != 0U || turn.response.knots.count != 0U ? M_PI_2_F : metal::min(swing, M_PI_2_F);
        const float2 sides = half_size + float2(0.0F, 0.5F * metal::abs(bow) * half_size.x * half_size.x);
        const auto spanned = [&](const float2 half_sides) {
            const float2 leaned = bearing(metal::min(widest, metal::precise::atan2(half_sides.y, half_sides.x)));
            return metal::dot(half_sides, leaned);
        };
        const float2 reach = (circling ? half_size : float2(spanned(sides), spanned(sides.yx))) + border + metal::abs(stray.value);
        const float2 around = reach / fitted + 0.5F * straying;
        const float2 place = lattice.inverse * at.point.xy - 0.5F;
        const float2 home = metal::floor(place);
        const float2 first = metal::ceil(place - around);
        const uint2 count = metal::min(uint2(metal::max(metal::floor(place + around) - first + 1.0F, 0.0F)), most);

        const auto patch_at = [&](const uint index) -> Application_patch {
            const float2 cell = first + float2(index % count.x, index / count.x);
            const uint4 words = hashed(int4(lattice.wrapped(int2(cell)), 0, 0), seed);
            const float4 draws = unit_draws(words);
            const float own = unit_draws(uint2(words.x << 16U)).x;
            const float2 center = lattice.cell * (cell + 0.5F + straying * (draws.xy - 0.5F));
            const float turned = swing * (2.0F * draws.z - 1.0F) + turn.mean(center, metal::float2x2(base[0] * size.x, base[1] * size.y));
            const metal::float2x2 frame = base * rotation(turned);
            const Dual<2> along = plane_axis(at, frame[0]) - metal::dot(center, frame[0]);
            const Dual<2> across = plane_axis(at, frame[1]) - metal::dot(center, frame[1]);
            const auto lined = [&] { return Strand_guide{along, across + squared(along) * (0.5F * bow) + stray, false}; };
            const Strand_guide guide = circling ? round_guide(at, center).steered(stray) : lined();
            const Dual<2> edge = circling ? half_size.y - guide.across : min(half_size.x - abs(along), half_size.y - abs(guide.across));
            const float2 after = cell - home;
            const float row = (after.y * float(most.x) + after.x) * metal::sign(ordered);
            const float2 worked_on = day_at(center);
            const float2 days_after = worked_on - today;
            const float order = metal::mix(draws.w, row, metal::abs(ordered)) + later * (3.0F * days_after.y + days_after.x);
            return {guide, own < missed ? Dual<2>(-INFINITY) : edge, order, words.y, metal::any(days.pitch > 0.0F) ? days.key(worked_on, seed, 1U).x : 0U};
        };
        const auto over = fold(Steps<most.x * most.y>(count.x * count.y), Ranking<deepest>{}, [&](const uint index, const auto held) {
            const Application_patch next = patch_at(index);
            return next.edge.value > -border ? held.met(-next.order, index) : held;
        });

        const float breadth = circling ? half_size.y : size.y;
        const float tool = pass[1] > 0.0F ? metal::min(pass[1], breadth) : breadth;
        const float lanes = metal::max(metal::rint((breadth / tool - lap) / (1.0F - lap)), 1.0F);
        const float width = breadth / ((lanes - 1.0F) * (1.0F - lap) + 1.0F);
        const float step = width * (1.0F - lap);
        const float soft = metal::min(fade, step - (width - step));
        const float beading = fade > 0.0F ? leveling_response(leveling, 2.0F * fade) : 0.0F;
        const auto run_at = [&](const Application_patch patch) -> Application_lane {
            const Dual<2> from = circling ? patch.path.across : patch.path.across * ((patch.key & 1U) == 0U ? 1.0F : -1.0F) + half_size.y;
            const float lane = metal::clamp(metal::floor(from.value / step), 0.0F, lanes - 1.0F);
            const auto drawn = [&](const float index) { return unit_draws(pcg(uint3(patch.key, 2U, uint(index)))); };
            const auto carried = [&](const float3 draws) {
                const Dual<2> travel = circling ? Dual<2>() : patch.path.along * (metal::copysign(1.0F, draws.x - 0.5F) / size.x);
                return max(1.0F + (load * (2.0F * draws.y - 1.0F) - travel * spending) * seen, 0.0F);
            };
            const float3 own = drawn(lane);
            const Dual<2> since = from - lane * step;
            const Dual<2> until = (lane < lanes - 1.0F ? step : width) - since;
            const auto lapped = [&] {
                const Dual<2> entered = coverage(0.5F * soft - since, soft);
                const Dual<2> remaining = coverage(since - (width - step) - 0.5F * soft, soft);
                return carried(own) * entered + (remaining.value > 0.0F ? carried(drawn(lane - 1.0F)) * remaining : Dual<2>());
            };
            const auto ridged = [&] {
                const Dual<2> beside = abs(circling && lane == 0.0F ? until : min(since, until));
                const Dual<2> ahead = abs(half_size.x - patch.path.along * metal::copysign(1.0F, own.x - 0.5F));
                return exp(beside * (-1.0F / fade)) * bead + (circling ? Dual<2>() : exp(ahead * (-1.0F / fade)) * lip);
            };
            return {(lane > 0.0F ? lapped() : carried(own)) * (breadth / (lanes * width)), beading * (bead + lip) > 0.0F ? ridged() * beading : Dual<2>()};
        };

        const auto projection = [](const metal::float2x2 frame) {
            const auto square = [](const float2 v) { return float3(v * v, v.x * v.y); };
            return metal::float3x3(square(frame[0]), square(frame[1]), float3(2.0F * frame[0] * frame[1], metal::dot(frame[0], frame[1].yx)));
        };
        const float roughest = metal::exp2(-brownian);
        const auto painted = [&](const Application_cover below, const Application_patch patch) -> Application_cover {
            const Surface_location local = patch.path.location();
            const auto frayed = [&] { return patch.edge + ruggedness(local, 4.0F * fade, roughest, branch(patch.key, 1U)) * (fade / farthest_deviation); };
            const Dual<2> inside = coverage(fade > 0.0F && metal::abs(patch.edge.value) < border ? -frayed() : -patch.edge, fade);
            const Application_lane run = run_at(patch);
            const auto broken = [&] { return patches(ruggedness(local, float3(circling ? streak : size.x, streak, streak), roughest, branch(patch.key, 2U)), run.load * (1.0F / dry)); };
            const bool thirsty = dry * streak > 0.0F && run.load.value < dry;
            const Dual<2> pressed = thirsty ? Dual<2>(dry) : run.load;
            const Dual<2> visible = (1.0F - below.cover) * (thirsty ? inside * broken() : inside);
            const Dual<2> amount = visible * pressed;
            const float power = amount.value * pressed.value;
            const bool foremost = amount.value > below.imprint.value;
            const Strand_guide crossed = foremost ? below.dominant.path : patch.path;
            return {
                foremost ? patch : below.dominant,
                max(below.imprint, amount),
                below.ridge + run.ridge * amount,
                below.load + amount,
                below.cover + visible,
                below.reached + (1.0F - below.reached) * inside,
                foremost ? power : below.power,
                below.crossing + projection(crossed.metric()) * (foremost ? below.power : power)
            };
        };
        const Application_cover passes = fold(
            Steps<deepest>(),
            Application_cover{},
            [&](const uint rank, const Application_cover held) { return over.order(rank) < INFINITY ? painted(held, patch_at(over.visit(rank))) : held; },
            [](const Application_cover held) { return held.cover.value < 1.0F; });

        const Dual<2> filled = missed == 0.0F ? 1.0F - passes.reached : Dual<2>();
        const Dual<2> covered = passes.cover + filled;
        const Dual<2> area = covered.value > 0.0F ? covered : Dual<2>(1.0F);
        const Application_sample imprint = passes.power > 0.0F ? marked(passes.dominant.path, leveling, passes.dominant.key) : Application_sample{};
        const Dual<2> resolved = max(2.0F * passes.imprint - passes.load, 0.0F);
        const float unresolved = metal::max(passes.power - resolved.value * resolved.value / area.value, 0.0F);
        const auto slopes = Dual<2>::outer(imprint.rise.slope, imprint.rise.slope) + imprint.rise.slope_covariance;
        const float3 variance(slopes[0].x, slopes[1].y, slopes[0].y);
        const auto frame = passes.dominant.path.metric();
        const auto inverse = metal::float2x2(frame[1].y, -frame[0].y, -frame[1].x, frame[0].x) * safe_div(1.0F, metal::determinant(frame));
        const float3 crossed = passes.crossing * (projection(inverse) * (imprint.spread + variance));
        const float unseen = (load * load / 3.0F + spending * spending / 12.0F) * (1.0F - seen * seen);
        return Application_sample{
            (passes.ridge + imprint.rise * resolved) / area,
            (passes.load + filled) / area + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen),
            covered,
            imprint.spread * passes.power + variance * unresolved + crossed,
            passes.dominant.path,
            passes.dominant.key,
            passes.dominant.day
        };
    };
    const Application_sample hand = pass[0] > 0.0F ? worked() : marked(straight_guide(at, direction).steered(stray), leveling, 0U);
    const float heaviest = metal::saturate(hand.load.value / (1.0F + load)) * hand.cover.value;
    return with<&Application_sample::closed, &Application_sample::tone>(hand, saturate(hand.load * burnish) * hand.cover, 1.0F + darkening * heaviest);
}

[[gnu::always_inline]] inline auto material_application::operator()(const Surface_state held) const -> Surface_state {
    const Application_sample hand = laid(held.site, 0.0F, 0.0F, held.period);
    const auto worked = retoned(roughened(held.surface, hand.spread, held.site), hand.tone, hand.closed.value);
    return held.with<&Surface_state::surface, &Surface_state::pores>(worked, held.pores * (1.0F - hand.closed)).raised(hand.rise * hand.cover);
}

#endif
