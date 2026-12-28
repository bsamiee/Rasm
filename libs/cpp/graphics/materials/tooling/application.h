#pragma once

#include "data/parameters/vectors.h"
#include "graphics/materials/fibers/strands.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/filtered.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) material_application_path : uint32_t {
    material_application_path_line MEANING("Side by side across a patch, bowed as an arm sweeps"),
    material_application_path_circle MEANING("Round the middle of a patch, as a sponge or a pad is worked"),
    material_application_path_border MEANING("Along the border of the area worked, as edges are cut in before a wall is rolled")
} material_application_path;

#ifdef __METAL_VERSION__
struct Application_ground {
    Dual<2> height MEANING("Meters the ground stands at") = 0.0F;
    Dual<2> plane MEANING("Meters the tool rides at, from face to face over the joints of a wall") = 0.0F;
    float corner MEANING("Meters to the nearest inside corner") = INFINITY;

    static auto under(const Surface_state& held) -> Application_ground { return {held.coat, metal::isfinite(held.bed.value) ? held.bed : Dual<2>(), held.corner_distance}; }

    auto climbed(const Strand_guide& path, const float way) const -> Dual<2> {
        const auto run = path.metric();
        const float2 ahead = float2(run[1].y, -run[1].x) * safe_div(way, wedge(run[0], run[1]));
        const Dual<2> steep = dot(gradient(height.without_unresolved_variance()), ahead);
        const float cosine = metal::rsqrt(1.0F + steep.value * steep.value);
        const float rate = cosine * cosine * cosine;
        return steep.mapped(steep.value * cosine, rate, -3.0F * steep.value * rate * cosine * cosine);
    }
};
#endif

typedef struct ROLE(finish, 0.5F) SUBJECT(relief) material_application {
    packed_float2 pass PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Side of a patch worked in one direction and width of the tool across it, 0 for a layer thrown or poured all at once");
    float length PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Length of a patch along its passes, from 1 to 8 sides, 0 for one as long as its side. A patch one tool wide is a single stroke")
        USUAL(0.0F, 1.0F);
    material_application_path path MEANING("Way the tool runs within a patch");
    float overlap PARAMETER(parameter_unit_one, 0.0F, 0.4F, "Share of a patch the next one laps");
    float lap PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Share of the tool that runs over the pass beside it, where the load of both adds up") USUAL(0.0F, 0.3F);
    float build PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the matter laid before that stays under a later pass, 0 where the tool strikes it off and 1 where washes add up");
    float missed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the patches the tool skipped");
    float ordered PARAMETER(parameter_unit_one, -1.0F, 1.0F, "How far patches follow one another row by row, each over the last, 0 in any order and below 0 from the other side");
    packed_float2 day PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Width and height worked in one go, the next one lapping it to the right and below, 0 for a face worked without a stop")
        USUAL(0.0F, 6.0F);
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Mean direction of the passes");
    float swing PARAMETER(parameter_unit_radian, 0.0F, 3.1416F, "Largest turn of a patch from that direction");
    float bow PARAMETER(parameter_unit_per_meter, -20.0F, 20.0F, "Curvature of a pass, as an arm sweeps a trowel") USUAL(0.0F, 4.0F);
    material_guide turn MEANING("Further turn of a patch in radians, read over the whole patch, so passes follow a drawing, an edge or the piece they are laid on");
    material_guide area MEANING("Meters inside the area worked, below 0 outside it. Passes whose middle lies outside are left out, none where it follows no field");
    float feather PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance over which a pass thins out at its edges and frays") USUAL(0.001F, 0.05F);
    float drops PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Width of the largest drops the edge of a spray breaks into, finer ones between them, 0 for an edge that thins evenly")
        USUAL(0.0F, 0.001F);
    float push PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the start of a pass over which the tool is pressed in before it runs free") USUAL(0.0F, 0.1F);
    float pressed PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load pressed out at that start, which closes the face by as much more") USUAL(0.0F, 0.5F);
    packed_float2 returned PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of its width a tool comes back over on its other edge, and how far that levels and closes what it laid, 0 for one that lifts away");
    float bead PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge pushed out beside the tool") USUAL(0.0F, 0.0005F);
    float lip PARAMETER(parameter_unit_meter, 0.0F, 0.02F, "Height of the ridge left across a pass where the tool lifts") USUAL(0.0F, 0.001F);
    float load PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Spread of the load between passes over the mean");
    float spending PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Load the tool lost from the start of a pass to its end over the mean");
    float dry PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Load over the mean below which a pass breaks into streaks and bares what lies under it, 0 for a tool that never runs dry") USUAL(0.0F, 1.0F);
    float streak PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance between the streaks of a dry pass") USUAL(0.0005F, 0.01F);
    float compliance PARAMETER(
        parameter_unit_meter, 0.0F, 1.0F, "Depth of a hollow a pass of mean load still reaches, a loaded one more and a dry one less, 0 for a tool that follows its ground everywhere")
        USUAL(0.0F, 0.02F);
    float wiping PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load pulled off a steep slope the tool runs down and pushed onto one it climbs") USUAL(0.0F, 0.5F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from an inside corner within which the tool no longer lies flat and presses nothing") USUAL(0.0F, 0.1F);
    float gathering PARAMETER(parameter_unit_one, -1.0F, 4.0F, "Load the tool leaves in that corner over the mean, below 0 where the corner is starved") USUAL(0.0F, 1.0F);
    packed_float3 tint TINT("Second color the tool was loaded with, over the first");
    float second PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load in that color");
    float parting PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance across the tool between streaks of the two colors, 0 where they were mixed before") USUAL(0.001F, 0.05F);
    float mixing PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the two that mixed by the end of a pass");
    material_strands marks MEANING("Grooves and ridges bristles, stones, teeth or an edge draw along a pass, the way the tool runs");
    packed_float2 stipple PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Length along the pass and width of the lumps nap, droplets or a sponge leave, 0 for none") USUAL(0.0F, 0.03F);
    float relief PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the lumps") USUAL(0.0F, 0.005F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of those lumps, 4 for round ones of one size, 1 for smooth ones and 0.4 for ragged ones") USUAL(0.4F, 4.0F);
    float peaking PARAMETER(parameter_unit_one, -4.0F, 4.0F, "Lumps stand up as peaks above 0 and sink as pits below it");
    float burnish PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the roughness and open pores a pass of mean load closes");
    float darkening PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Relative change of linear color at peak pressure, including the return stroke. Below 0 darker, above 0 lighter") USUAL(-0.5F, 0.5F);
    uint32_t seed SEED("Draw of the hand");
#ifdef __METAL_VERSION__
    auto extent() const -> float2;
    auto spacings() const -> metal::array<shading_pattern_steps, 2>;

    auto laid(const Surface_location at, const float leveling, const Dual<2> stray = 0.0F, const Pattern_period period = {}, const Application_ground ground = {}) const -> struct Application_sample;
    auto marked(const Strand_guide along, const float leveling, const uint key) const -> struct Application_sample;
#endif
    STAGE
} material_application;

#ifdef __METAL_VERSION__

struct Application_sample {
    Dual<2> rise MEANING("Meters the tool raised or cut, over the mean of the layer") = 0.0F;
    Dual<2> load MEANING("Matter laid over the mean") = 1.0F;
    Dual<2> cover MEANING("Share of the face the passes touched") = 1.0F;
    Strand_guide path MEANING("Way along the pass on top as the tool ran, and across it, from the middle of its patch") = {};
    uint key MEANING("Draw of that pass") = 0U;
    uint day MEANING("Draw of the day it was laid on, 0 for a face worked without a stop") = 0U;
    Dual<2> closed MEANING("Share of the roughness and open pores the passes closed") = 0.0F;
    Dual<2> second MEANING("Share of the load in the second color") = 0.0F;
    float3 tone MEANING("Color over that of the untouched face, linear Rec.709") = 1.0F;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [MARKS]

static inline auto leveling_response(const float leveling, const float wavelength) -> float {
    const float ratio = safe_div(leveling, wavelength);
    return metal::exp(-(ratio * ratio) * (ratio * ratio));
}

[[gnu::always_inline]] inline auto material_application::marked(const Strand_guide along, const float leveling, const uint key) const -> Application_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Application_sample {
        const auto dabbed = [&] {
            const Surface_location run = along.location();
            const float level = safe_div(leveling, run.footprint(), 1.0F);
            const float3 pitch(stipple[0], stipple[1], metal::min(stipple[0], stipple[1]));
            const auto lumps_over = [&](const float wide)
                                        __attribute__((always_inline)) { return rough(run.widened(wide), pitch, hurst, branch(seed, key)).pulled_back(metal::float2x2(1.0F / wide)); };
            const auto flowed = [&]() -> Dual<2> {
                const Dual<2> laid_down = lumps_over(1.0F);
                const Dual<2> lost = lumps_over(level);
                return with<&Dual<2>::variance, &Dual<2>::slope_covariance>(
                    laid_down, metal::max(laid_down.variance - lost.variance, 0.0F), remaining_slopes(laid_down.slope_covariance - lost.slope_covariance));
            };
            const Dual<2> lumps = leveling <= 0.0F ? lumps_over(1.0F) : level > 1.0F ? lumps_over(level).without_unresolved_variance() : flowed();
            const float swell = metal::exp(peaking * lumps.value);
            return lumps.mapped(lumps.value * exprel(peaking * lumps.value, swell), swell, peaking * swell) * relief;
        };
        const auto drawn = [&] { return with<&material_strands::seed>(marks, branch(marks.seed, key)).relief<material_strand_visits / 2U>(along); };
        const Dual<2> grooves = marks.active() ? drawn() : Dual<2>();
        const float kept = leveling_response(leveling, 2.0F * marks.width);
        const bool lumpy = relief > 0.0F && metal::all(float2(stipple) > 0.0F);
        return {.rise = grooves * kept + (lumpy ? dabbed() : Dual<2>()), .path = along, .key = key};
    });
}

// --- [PASSES]

inline auto material_application::extent() const -> float2 {
    constexpr float longest = 8.0F;
    return float2(path == material_application_path_circle ? pass[0] : metal::clamp(length, pass[0], longest * pass[0]), pass[0]);
}

inline auto material_application::spacings() const -> metal::array<shading_pattern_steps, 2> {
    const float2 pitch = extent() * (1.0F - overlap);
    const float2 along(day[0], day[0] > 0.0F ? 0.0F : day[1]);
    return {{{float2(pitch.x, 0.0F), float2(0.0F, pitch.y), direction}, {along, float2(0.0F, day[1]) - float2(0.0F, along.y), 0.0F}}};
}

[[gnu::always_inline]] inline auto material_application::laid(const Surface_location at, const float leveling, const Dual<2> stray, const Pattern_period period, const Application_ground ground) const
    -> Application_sample {
    return by_reference([&]() __attribute__((always_inline)) -> Application_sample {
        const float flat = ground.corner < radius ? metal::smoothstep(0.0F, radius, ground.corner) : 1.0F;
        const auto finished = [&](const Application_sample hand, const Dual<2> pressure) __attribute__((always_inline)) {
            const float peak = 1.0F + load + 0.5F * spending + (push > 0.0F ? 2.0F * pressed : 0.0F) + (returned[0] > 0.0F ? returned[1] : 0.0F);
            const float heaviest = metal::saturate(pressure.value / peak) * hand.cover.value * flat;
            const float3 color = metal::mix(float3(1.0F), float3(tint), hand.second.value * hand.cover.value);
            return with<&Application_sample::closed, &Application_sample::tone>(hand, saturate(pressure * burnish) * hand.cover * flat, color * (1.0F + darkening * heaviest));
        };
        const auto worked = [&]() __attribute__((always_inline)) {
            struct Patch {
                Strand_guide path;
                Dual<2> edge MEANING("Meters inside the patch before it frays") = -INFINITY;
                float order = 0.0F;
                uint key = 0U;
                uint day = 0U;
            };

            struct Lane {
                Dual<2> load;
                Dual<2> ridge;
                Dual<2> firm MEANING("Pressure over that of the load, where the tool was pressed in or came back");
                bool back MEANING("Under the edge that came back");
                float way MEANING("1 where the tool ran along the path of its patch and -1 where it came back");
            };

            struct Cover {
                Patch dominant;
                Dual<2> imprint MEANING("Matter of the pass that shows most");
                Dual<2> shown MEANING("Matter of every pass where it shows");
                Dual<2> ridge;
                Dual<2> load MEANING("Matter of every pass, what lies under later ones too");
                Dual<2> second MEANING("Part of it in the second color");
                Dual<2> firm;
                Dual<2> cover;
                Dual<2> clear MEANING("Share of the next pass down that later ones left") = 1.0F;
                Dual<2> reached;
                float power;
                metal::float3x3 crossing = metal::float3x3(0.0F);
            };

            constexpr uint deepest = 12U;
            constexpr uint2 most(6U, 18U);
            constexpr float later = 256.0F;
            constexpr float bunching = 0.6F;
            const bool circling = path == material_application_path_circle;
            const bool bordering = path == material_application_path_border && area.field != 0U;
            const float straying = overlap / (1.0F - overlap);

            const Pattern_period tile = period.on(at);
            const Repeating_lattice lattice = repeating(spacings()[0], tile);
            const float2 fitted(metal::length(lattice.cell[0]), metal::length(lattice.cell[1]));
            const float2 size = fitted / (1.0F - overlap);
            const float2 half_size = 0.5F * size;
            const metal::float2x2 base = rotation(lattice.cell[0] / fitted.x);
            const metal::float2x2 sides(base[0] * size.x, base[1] * size.y);
            const Lattice_repeat days = Lattice_repeat::fitted(tile, float2(day));
            const auto day_at = [&](const float2 point) { return metal::floor(safe_div(point, days.pitch)); };
            const float2 today = day_at(at.point.xy);

            const float pixel = at.footprint();
            const float seen = frequency_clamp(pixel / metal::min(fitted.x, fitted.y));
            const float fade = metal::min(feather, 0.25F * size.y);
            const float border = 1.5F * fade + 0.5F * metal::min(pixel + metal::length(stray.slope), size.y);
            const float open = circling || bordering || turn.field != 0U || turn.response.knots.count != 0U ? M_PI_F : metal::min(swing, M_PI_F);
            const float widest = metal::min(open, M_PI_2_F);
            const float2 bowed = half_size + float2(0.0F, 0.5F * metal::abs(bow) * half_size.x * half_size.x);
            const auto spanned = [&](const float2 half_sides) __attribute__((always_inline)) {
                const float2 leaned = bearing(metal::min(widest, metal::precise::atan2(half_sides.y, half_sides.x)));
                return metal::dot(half_sides, leaned);
            };
            const float upright = 0.5F + 0.5F * metal::cos(open);
            const float2 aside = metal::abs(stray.value) * float2(metal::sin(widest), 1.0F - upright);
            const float2 reach = (circling ? half_size : float2(spanned(bowed), spanned(bowed.yx))) + border + aside;
            const float2 around = reach / fitted + 0.5F * straying;
            const float2 place = lattice.inverse * (at.point.xy + base[1] * (stray.value * upright)) - 0.5F;
            const float2 home = metal::floor(place);
            const float2 first = metal::ceil(place - around);
            const uint2 count = metal::min(uint2(metal::max(metal::floor(place + around) - first + 1.0F, 0.0F)), most);

            const auto patch_at = [&](const uint index) __attribute__((always_inline)) -> Patch {
                return by_reference([&]() __attribute__((always_inline)) -> Patch {
                    const float2 cell = first + float2(index % count.x, index / count.x);
                    const uint4 words = hashed(int4(lattice.wrapped(int2(cell)), 0, 0), seed);
                    const float4 draws = unit_draws(words);
                    const float own = unit_draws(uint2(words.x << 16U)).x;
                    const float2 center = lattice.cell * (cell + 0.5F + straying * (draws.xy - 0.5F));
                    const auto over = [&] {
                        return area(with<&Surface_location::point, &Surface_location::dx, &Surface_location::dy, &Surface_location::curvature>(
                            at, float3(center, at.point.z), float3(sides[0], 0.0F), float3(sides[1], 0.0F), metal::float3x3(0.0F)));
                    };
                    const Dual<2> inside = area.field != 0U ? over() : Dual<2>(1.0F);
                    const float2 inward = inside.slope / size;
                    const float beside = bordering && metal::any(inward != 0.0F) ? metal::precise::atan2(-inward.x, inward.y) : 0.0F;
                    const float turned = swing * (2.0F * draws.z - 1.0F) + turn.mean(float3(center, at.point.z), sides) + beside;
                    const metal::float2x2 frame = base * rotation(turned);
                    const Dual<2> along = plane_axis(at, frame[0]) - metal::dot(center, frame[0]);
                    const Dual<2> across = plane_axis(at, frame[1]) - metal::dot(center, frame[1]);
                    const auto lined = [&]() __attribute__((always_inline)) { return Strand_guide{along, across + squared(along) * (0.5F * bow) + stray, false}; };
                    const Strand_guide guide = circling ? round_guide(at, center).steered(stray) : lined();
                    const auto swept = [&] {
                        const Dual<2> end = abs(along) - half_size.x;
                        const Dual<2> side = abs(guide.across) - half_size.y;
                        const float corner = metal::min(half_size.x, half_size.y);
                        return fade > 0.0F ? corner - ::length(max(end + corner, 0.0F), max(side + corner, 0.0F)) : -max(end, side);
                    };
                    const Dual<2> edge = circling ? half_size.y - guide.across : swept();
                    const float2 after = cell - home;
                    const float row = (after.y * float(most.x) + after.x) * metal::sign(ordered);
                    const float2 worked_on = day_at(center);
                    const float2 days_after = worked_on - today;
                    const float order = metal::mix(draws.w, row, metal::abs(ordered)) + later * (3.0F * days_after.y + days_after.x);
                    return {guide, own < missed || inside.value <= 0.0F ? Dual<2>(-INFINITY) : edge, order, words.y, metal::any(days.pitch > 0.0F) ? days.key(worked_on, seed, 1U).x : 0U};
                });
            };
            const auto over = fold(Steps<most.x * most.y>(count.x * count.y), Ranking<deepest>{}, [&](const uint index, const auto held) {
                const Patch next = patch_at(index);
                return next.edge.value > -border ? held.met(-next.order, index) : held;
            });

            const float breadth = circling ? half_size.y : size.y;
            const float tool = pass[1] > 0.0F ? metal::min(pass[1], breadth) : breadth;
            const float lanes = metal::max(metal::rint((breadth / tool - lap) / (1.0F - lap)), 1.0F);
            const float width = breadth / ((lanes - 1.0F) * (1.0F - lap) + 1.0F);
            const float step = width * (1.0F - lap);
            const float soft = metal::min(fade, step - (width - step));
            const float beading = fade > 0.0F ? leveling_response(leveling, 2.0F * fade) : 0.0F;
            const float deep = (circling ? M_PI_4_F : 1.0F) * size.x * size.y / (fitted.x * fitted.y);
            const float heaped = build < 1.0F ? (1.0F - metal::powr(build, deep)) / (1.0F - build) : deep;
            const float thinned = push > 0.0F && !circling ? pressed * push / size.x * -expm1(-size.x / push) : 0.0F;
            const auto run_at = [&](const Patch& patch) __attribute__((always_inline)) -> Lane {
                const Dual<2> from = circling ? patch.path.across : patch.path.across * ((patch.key & 1U) == 0U ? 1.0F : -1.0F) + half_size.y;
                const float lane = metal::clamp(metal::floor(from.value / step), 0.0F, lanes - 1.0F);
                const auto drawn = [&](const float index) { return unit_draws(patch.key, 2U, uint(index)).xyz; };
                const auto way = [&](const float3 draws) { return circling ? 1.0F : metal::copysign(1.0F, draws.x - 0.5F); };
                const auto pressed_in = [&](const float3 draws) __attribute__((always_inline)) { return exp(max(half_size.x + patch.path.along * way(draws), 0.0F) * (-1.0F / push)) * pressed; };
                const auto starting = [&](const float3 draws) __attribute__((always_inline)) { return thinned > 0.0F ? pressed_in(draws) : Dual<2>(); };
                const auto carried = [&](const float3 draws) __attribute__((always_inline)) {
                    const Dual<2> travel = circling ? Dual<2>() : patch.path.along * (way(draws) / size.x);
                    return max(1.0F + (load * (2.0F * draws.y - 1.0F) - travel * spending) * seen, 0.0F) * (1.0F + thinned - starting(draws));
                };
                const float3 own = drawn(lane);
                const Dual<2> since = from - lane * step;
                const Dual<2> until = (lane < lanes - 1.0F ? step : width) - since;
                const auto lapped = [&]() __attribute__((always_inline)) {
                    const Dual<2> entered = shape_coverage(0.5F * soft - since, soft);
                    const Dual<2> remaining = shape_coverage(since - (width - step) - 0.5F * soft, soft);
                    return carried(own) * entered + (remaining.value > 0.0F ? carried(drawn(lane - 1.0F)) * remaining : Dual<2>());
                };
                const float strip = returned[0] * width;
                const Dual<2> back = returned[0] * returned[1] > 0.0F ? shape_coverage(since - strip, soft) : Dual<2>();
                const Dual<2> leveled = back * returned[1];
                const auto ridged = [&]() __attribute__((always_inline)) {
                    const Dual<2> beside = abs(circling && lane == 0.0F ? until : min(since, until));
                    const Dual<2> ahead = abs(half_size.x - patch.path.along * way(own));
                    const Dual<2> left = exp(beside * (-1.0F / fade)) * bead + (circling ? Dual<2>() : exp(ahead * (-1.0F / fade)) * lip);
                    return leveled.value > 0.0F ? left * (1.0F - leveled) + exp(abs(since - strip) * (-1.0F / fade)) * leveled * bead : left;
                };
                const Dual<2> once = (lane > 0.0F ? lapped() : carried(own)) * (breadth / (lanes * width));
                const Dual<2> evened = leveled.value > 0.0F ? mix(once, Dual<2>(1.0F), leveled) : once;
                const Dual<2> pushed = wiping > 0.0F ? max(1.0F + ground.climbed(patch.path, way(own)) * wiping, 0.0F) : Dual<2>(1.0F);
                return {
                    .load = evened * pushed * (1.0F + gathering * (1.0F - flat)),
                    .ridge = beading * (bead + lip) > 0.0F ? ridged() * beading : Dual<2>(),
                    .firm = starting(own) * 2.0F + leveled,
                    .back = back.value > 0.5F,
                    .way = way(own)
                };
            };

            const auto projection = [](const metal::float2x2 frame) {
                const auto square = [](const float2 v) { return float3(v * v, v.x * v.y); };
                return metal::float3x3(square(frame[0]), square(frame[1]), float3(2.0F * frame[0] * frame[1], metal::dot(frame[0], frame[1].yx)));
            };
            const auto painted = [&](const Cover below, const Patch patch) __attribute__((always_inline)) -> Cover {
                const Surface_location local = patch.path.location();
                const auto streaked = [&](const float spacing, const uint field) {
                    const float wave = spacing / patch_distance;
                    return rough(local, float3(circling ? wave : size.x, wave, wave), brownian, branch(patch.key, field));
                };
                const auto frayed = [&] { return patch.edge + rough(local, 5.7F * fade, brownian, branch(patch.key, 1U)) * (fade / farthest_deviation); };
                const Dual<2> edge = fade > 0.0F && metal::abs(patch.edge.value) < border ? frayed() : patch.edge;
                const Dual<2> lift = circling || fade <= 0.0F ? Dual<2>(1.0F) : smoothstep(-fade, metal::min(half_size.x, half_size.y), half_size.x - abs(patch.path.along));
                const Dual<2> inside = shape_coverage(-edge, fade) * lift;
                const Lane run = run_at(patch);
                const Dual<2> reaching = compliance > 0.0F ? run.load + (ground.height - ground.plane) * (1.0F / compliance) : run.load;
                const bool thirsty = dry * streak > 0.0F && reaching.value < dry;
                const Dual<2> held = thirsty ? max(run.load, dry) : run.load;
                const Dual<2> touched = thirsty ? inside * patches(streaked(streak, 2U), reaching * (1.0F / dry)) : compliance > 0.0F ? inside * positive_share(reaching) : inside;
                const Dual<2> visible = (1.0F - below.cover) * touched;
                const Dual<2> amount = visible.without_unresolved_variance() * held;
                const Dual<2> added = (below.clear * touched).without_unresolved_variance() * held;
                const auto colored = [&] {
                    const Dual<2> parted = parting > 0.0F ? patches(streaked(parting, 3U), second) : Dual<2>(second);
                    const Dual<2> travel = circling ? Dual<2>(0.5F) : saturate(0.5F + patch.path.along * (run.way / size.x));
                    return mix(parted, Dual<2>(second), travel * mixing);
                };
                const float power = amount.value * held.value;
                const bool foremost = amount.value > below.imprint.value;
                const Strand_guide taken = !circling && (run.way < 0.0F) != run.back ? Strand_guide{-patch.path.along, -patch.path.across, false} : patch.path;
                const Strand_guide crossed = foremost ? below.dominant.path : taken;
                return {
                    .dominant = foremost ? with<&Patch::path, &Patch::key>(patch, taken, run.back ? branch(patch.key, 4U) : patch.key) : below.dominant,
                    .imprint = max(below.imprint, amount),
                    .shown = below.shown + amount,
                    .ridge = below.ridge + run.ridge * added,
                    .load = below.load + added,
                    .second = second > 0.0F ? below.second + added * colored() : Dual<2>(),
                    .firm = below.firm + visible.without_unresolved_variance() * run.firm,
                    .cover = below.cover + visible,
                    .clear = below.clear * (1.0F - touched * (1.0F - build)),
                    .reached = below.reached + (1.0F - below.reached) * inside,
                    .power = foremost ? power : below.power,
                    .crossing = below.crossing + projection(crossed.metric()) * (foremost ? below.power : power)
                };
            };
            const Cover passes = fold(
                Steps<deepest>(),
                Cover{},
                [&](const uint rank, const Cover held) __attribute__((always_inline)) { return over.order(rank) < INFINITY ? painted(held, patch_at(over.visit(rank))) : held; },
                [](const Cover& held) { return held.clear.value > 0.0F; });

            const Dual<2> gaps = missed == 0.0F ? 1.0F - passes.reached : Dual<2>();
            const Dual<2> filled = gaps.value > 0.0F && area.field != 0U ? gaps * positive_share(area(at)) : gaps;
            const Dual<2> covered = passes.cover + filled;
            const Dual<2> whole = covered.value > 0.0F ? covered.without_unresolved_variance() : Dual<2>(1.0F);
            const Application_sample imprint = passes.power > 0.0F ? marked(passes.dominant.path, leveling, passes.dominant.key) : Application_sample{};
            const Dual<2> grooved = imprint.rise * flat;
            const Dual<2> resolved = max(2.0F * passes.imprint - passes.shown, 0.0F);
            const float unresolved = metal::max(passes.power - resolved.value * resolved.value / whole.value, 0.0F);
            const auto slopes = Dual<2>::outer(grooved.slope, grooved.slope) + grooved.slope_covariance;
            const float3 variance(slopes[0].x, slopes[1].y, slopes[0].y);
            const auto frame = passes.dominant.path.metric();
            const auto inverse = metal::float2x2(frame[1].y, -frame[0].y, -frame[1].x, frame[0].x) * safe_div(1.0F, metal::determinant(frame));
            const float3 crossed = passes.crossing * (projection(inverse) * variance);
            const float stacked = build * build * bunching * metal::max(deep - 1.0F, 0.0F) / (heaped * heaped);
            const float unseen = (load * load / 3.0F + spending * spending / 12.0F + stacked) * (1.0F - seen * seen);
            const Application_sample hand{
                .rise = (passes.ridge + grooved * resolved) / whole + unresolved_slopes((variance * unresolved + crossed) / whole.value),
                .load = (passes.load + filled.without_unresolved_variance()) / (whole * heaped) + Dual<2>(0.0F, 0.0F, metal::float2x2(0.0F), unseen),
                .cover = covered,
                .path = passes.dominant.path,
                .key = passes.dominant.key,
                .day = passes.dominant.day,
                .second = safe_div(passes.second, passes.load, Dual<2>(second))
            };
            return finished(hand, hand.load + passes.firm / whole);
        };
        const auto unpassed = [&]() __attribute__((always_inline)) {
            const auto bounded = [&] {
                const Dual<2> beyond = -area.edge(at);
                const auto sprayed = [&] {
                    constexpr float falloff = 1.8937F;
                    constexpr float middle = 1.5F;
                    const Dual<2> out = max(beyond * (2.0F / metal::max(feather, finest_relief)), -middle);
                    const Dual<2> layers = M_LN2_F * exp(falloff - out * (out + 2.0F * middle) * (falloff / (1.0F + 2.0F * middle)));
                    return patches(rough(at, drops, brownian, branch(seed, 1U)), -expm1(-layers));
                };
                return drops > 0.0F ? sprayed() : shape_coverage(beyond, feather);
            };
            const Application_sample hand = marked(straight_guide(at, direction, period).steered(stray), leveling, 0U);
            return finished(with<&Application_sample::second, &Application_sample::cover>(hand, Dual<2>(second), area.field != 0U ? bounded() : Dual<2>(1.0F)), hand.load);
        };
        return pass[0] > 0.0F ? worked() : unpassed();
    });
}

[[gnu::always_inline]] inline auto material_application::operator()(const Surface_state held) const -> Surface_state {
    const Application_sample hand = laid(held.site, 0.0F, 0.0F, held.period, Application_ground::under(held));
    const auto worked = recolored(held.surface, held.surface.base.rgb * hand.tone, hand.closed.value);
    return held.with<&Surface_state::surface, &Surface_state::pores>(worked, held.pores * (1.0F - hand.closed)).raised(hand.rise * hand.cover);
}

#endif
