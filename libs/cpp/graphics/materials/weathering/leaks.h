#pragma once

#include "fronts.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "growth.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leak_rows = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(age) material_spring {
    packed_float2 place PARAMETER(parameter_unit_meter, -1000.0F, 1000.0F, "Where water leaves, right and down from the origin of the material, as below a bolt, a pipe or the end of a sill");
    float size PARAMETER(parameter_unit_one, 0.0F, 10.0F, "Width and length of its run over those stated") USUAL(0.3F, 2.0F);
    float load PARAMETER(parameter_unit_one, 0.0F, 10.0F, "What it leaves over a full run") USUAL(0.2F, 1.0F);
} material_spring;

ROWS(material_spring);

typedef struct SUBJECT(age) material_run {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance a run fades over at the mean growth rate of the largest sources") USUAL(0.02F, 0.5F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Half width of that run at its source, beyond the source itself") USUAL(0.001F, 0.01F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width a run gains over the distance it fell") USUAL(0.0F, 0.05F);
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction water runs in, 1.5708 down the picture");
    float filling PARAMETER(parameter_unit_year, 0.001F, 500.0F, "Time in which a run builds up");
    float drip PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the hard lines water gathers into within a run") USUAL(0.0005F, 0.005F);
    float gathering PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the load that goes into them, the rest an even film") USUAL(0.0F, 0.8F);
#ifdef __METAL_VERSION__
    auto operator()(const struct Front_ground ground, const struct Surface_state held, const Dual<2> years, const float retention = 0.0F) const -> Dual<2>;

    auto operator()(const material_line_source line, const struct Surface_state held, const Dual<2> years) const -> Dual<2>;

    auto operator()(const material_spring_rows springs, const struct Surface_state held, const Dual<2> years) const -> Dual<2>;

    auto below(Dual<2> down, Dual<2> aside, float scale = 1.0F, float opening = 0.0F) const -> Dual<2>;

    auto filled(Dual<2> since) const -> Dual<2>;

    auto gathered(const struct Surface_state held, const uint seed) const -> Dual<2>;
#endif
} material_run;

typedef struct ROLE(wear, 0.3F) SUBJECT(age) material_leaks {
    material_deposit matter MEANING("What the water carries and leaves behind");
    material_fronts sources
        MEANING("Places it leaks from, the dose being years: drawn ones, and any line stated, as a fixing, a crack, a joint or a stroke. Coating failures supply additional sources as they open");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the sources have been open, 0 for none");
    material_run run MEANING("Shape the water draws below each");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness left at the source of a full run") USUAL(0.000001F, 0.0005F);
    float retention PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius a source must reach before water carries its residue away, 0 for immediate drainage");
    float film PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Depth of water still running down the middle of a full run, which soaks the wall and feeds what grows there. 0 for a leak that dried")
        USUAL(0.0F, 0.0005F);
    float hanging PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Height of the water that stays along an edge that looks down and leaves twice as much there, 0 for none") USUAL(0.0F, 0.006F);
    material_spring_rows springs MEANING("Places it leaks from that somebody chose one by one, beside the drawn ones");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const struct Surface_state source, const material_fronts opened, const Dual<2> years) const -> struct Surface_state;
#endif
} material_leaks;

static_assert(sizeof(material_spring) == 16U && sizeof(material_run) == 28U && sizeof(material_leaks) == 488U && __builtin_offsetof(material_leaks, springs) == 472U);

#ifdef __METAL_VERSION__

#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/iteration.h"

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNOFF]

[[gnu::always_inline]] inline auto material_run::below(const Dual<2> down, const Dual<2> aside, const float scale, const float opening) const -> Dual<2> {
    const float source = metal::length(float2(width * scale, opening));
    const Dual<2> start = sqrt(source * source + length_squared(gradient(aside.without_unresolved_variance())) / 6.0F);
    const Dual<2> fallen = max(down, 0.0F);
    const Dual<2> reach = fallen * spreading + start;
    return exp(-(squared(aside) + squared(min(down, 0.0F))) / squared(reach) - fallen * (1.0F / (length * scale))) * source / reach;
}

[[gnu::always_inline]] inline auto material_run::filled(const Dual<2> since) const -> Dual<2> {
    return filling > 0.0F ? saturating_growth(max(since, 0.0F), filling) / filling : shape_coverage(-since);
}

[[gnu::always_inline]] inline auto material_run::gathered(const Surface_state held, const uint seed) const -> Dual<2> {
    constexpr float parting = 1.2F;
    const float2 direction = metal::abs(bearing(fall));
    const auto lines = [&] {
        const Dual<2> drawn = ground_noise(held.site, held.period.length, drip * direction.yx + length * direction, growth_hurst, seed).without_unresolved_variance();
        return 1.0F + (exp(drawn * parting - 0.5F * parting * parting) - 1.0F) * (gathering * frequency_clamp(held.site.footprint() / drip));
    };
    return gathering * drip > 0.0F ? lines() : Dual<2>(1.0F);
}

[[gnu::always_inline]] inline auto material_run::operator()(const material_line_source line, const Surface_state held, const Dual<2> years) const -> Dual<2> {
    struct Climb {
        float up;
        Dual<2> load;
    };

    constexpr float faded = 3.0F;
    const Surface_location at = held.site;
    const float2 direction = bearing(fall);
    const Dual<2> strength = filled(years - (line.arrival.stated() ? line.arrival(at) : Dual<2>()));
    const auto traced = [&] {
        const float2 falling = plane_axis(at, direction).slope;
        const Climb climbed = fold(
            Steps<material_leak_rows>(),
            Climb{},
            [&](const uint, const Climb held_up) {
                const Dual<2> beside = max(line.distance(with<&Surface_location::point>(at, at.point - float3(held_up.up * direction, 0.0F))).without_unresolved_variance(), 0.0F);
                return Climb{held_up.up + metal::max(beside.value, 0.5F * (width + spreading * held_up.up)), max(held_up.load, below(Dual<2>(held_up.up, falling), beside))};
            },
            [&](const Climb held_up) { return held_up.up < faded * length; });
        return climbed.load * strength;
    };
    return strength.value > 0.0F ? traced() : Dual<2>();
}

[[gnu::always_inline]] inline auto material_run::operator()(const material_spring_rows springs, const Surface_state held, const Dual<2> years) const -> Dual<2> {
    constexpr float faded = 3.0F;
    const float2 direction = bearing(fall);
    const float2 period = held.period.length;
    const int lane = int(metal::abs(direction.y) > metal::abs(direction.x));
    const float way = metal::copysign(1.0F, direction[lane]);
    const auto poured = [&](const uint index, const Dual<2> sum) {
        const material_spring spring = springs.first[index];
        const auto offset = Dual_vector<2, 2>{{{plane_axis(held.site, float2(1.0F, 0.0F)) - spring.place.x, plane_axis(held.site, float2(0.0F, 1.0F)) - spring.place.y}}};
        const float before = way * metal::floor(safe_div(way * offset[lane].value + width * spring.size, period[lane]));
        const Dual<2> across = offset[1 - lane] - metal::rint(safe_div(offset[1 - lane].value, period[1 - lane])) * period[1 - lane];
        const Steps<material_leak_rows> copies(1.0F + metal::ceil(safe_div(faded * length * spring.size, period[lane])));
        const Dual<2> load = fold(copies, Dual<2>(), [&](const uint copy, const Dual<2> poured_so_far) {
            const Dual<2> onward = offset[lane] - (before - way * float(copy)) * period[lane];
            const Dual<2> x = lane == 0 ? onward : across;
            const Dual<2> y = lane == 0 ? across : onward;
            return poured_so_far + below(x * direction.x + y * direction.y, y * direction.x - x * direction.y, spring.size);
        });
        return spring.size > 0.0F ? sum + load * spring.load : sum;
    };
    return fold(Steps<field_rows_limit>(springs.count), Dual<2>(), poured) * filled(years);
}

[[gnu::always_inline]] inline auto material_run::operator()(const Front_ground ground, const Surface_state held, const Dual<2> years, const float retention) const -> Dual<2> {
    constexpr float faded = 3.0F;
    const Dual<2> exposure = (years * ground.rate).without_unresolved_variance();
    const float2 pulled = along_gravity(held.surroundings.facing.xy, bearing(fall));
    const float2 direction = safe_div(pulled, float2(metal::length(pulled)), bearing(fall));
    const auto& runoff = held.surroundings.runoff;
    const auto course = Dual_vector<2, 2>{{{runoff[0].field() + held.surroundings.water * direction.x, runoff[1].field() + held.surroundings.water * direction.y}}};
    const Dual<2> flow = ::length(course);
    const auto& field = ground.field;
    const metal::float3x3 raster = surface_axes(held.site);
    const metal::float2x2 toward((raster[0] * field.axes).xy, (raster[1] * field.axes).xy);
    const auto heading = toward * Dual_vector<2, 2>::made([&](const int axis) { return safe_div(course[axis], flow, direction[axis]); });
    const float3 forward = field.cells(field.axes[0]);
    const float3 sideways = field.cells(field.axes[1]);
    const float3 rate = forward * heading[0].value + sideways * heading[1].value;
    const int lane = highest_lane(metal::abs(rate));
    const int3 beside = lane == 0 ? int3(0, 1, 0) : int3(1, 0, 0);
    const int3 behind = lane == 2 ? int3(0, 1, 0) : int3(0, 0, 1);
    const Dual<2> row_pitch = 1.0F / abs(heading[0] * forward[lane] + heading[1] * sideways[lane]);
    const float3 step = rate * row_pitch.value;
    const float mean_speed = field.sites.speed * field.sites.speed_moment(1.0F);
    const float started = ground.started();
    const float longest = length * metal::sqrt(safe_div(field.sites.speed * metal::exp2(field.sites.speed_spread), mean_speed, 1.0F));
    const Steps<material_leak_rows> rows(2.0F + metal::ceil(faded * longest / row_pitch.value));
    const Dual<2> pixel = field.footprint();
    const auto drainage_age = [&](const float pace) { return exposure - safe_div(retention, pace); };
    const auto average_load = [&](const float pace) {
        const Dual<2> elapsed = max(drainage_age(pace), 0.0F);
        const auto empty = [&](const float time) { return time > 0.0F ? exp(elapsed * (-1.0F / time)) : Dual<2>(); };
        const Dual<2> waiting = empty(field.sites.delay);
        const float interval = field.sites.delay - filling;
        const Dual<2> simultaneous = waiting * elapsed * safe_div(1.0F, field.sites.delay);
        const Dual<2> delayed = metal::abs(interval) > 0.01F * field.sites.delay ? (waiting - empty(filling)) * safe_div(filling, interval) : simultaneous;
        const Dual<2> opened = saturating_growth(elapsed * (0.5F * pace), row_pitch);
        return elapsed.value > 0.0F ? saturate(1.0F - waiting - delayed) * sqrt(squared(opened) + width * width) * (started * metal::sqrt(M_PI_F) * length / (field.cell.x * field.cell.y)) : Dual<2>();
    };
    const uint generations = retention == 0.0F || field.sites.speed > 0.0F ? metal::max(field.sites.generations, 1U) : 0U;
    return fold(Steps<nucleation_generations>(generations), Dual<2>(), [&](const uint generation, const Dual<2> whole) {
        const float size = metal::ldexp(1.0F, -int(generation));
        const Dual<2> mean = average_load(size * mean_speed);
        const Dual<2> visible = frequency_clamp(pixel / size);
        const float3 place = field.place(int(generation));
        const auto resolved = [&] {
            const Dual<2> outline = ground.strayed(int(generation));
            return fold(rows, mean * exp(-(float(rows.count) - 2.0F) * row_pitch / length), [&](const uint row, const Dual<2> summed) {
                const int3 center = field.corner(place - (float(row) - 1.0F) * step);
                const auto joined = [&](const uint column, const Dual<2> sum) -> Dual<2> {
                    const Colony spring = ground.colony(int4(center + beside * (int(column % 3U) - 1) + (field.flat ? int3(0) : behind * (int(column / 3U) - 1)), int(generation)));
                    const float scale = size * metal::sqrt(safe_div(spring.pace, size * mean_speed, 1.0F));
                    const Dual<2> drain = spring.outlet + abs(heading[0]) * (float(heading[0].value > 0.0F) - spring.outlet);
                    const Dual<2> along = field.along - spring.origin.x;
                    const Dual<2> x = along + spring.cut.x - (spring.cut.x + spring.cut.y) * drain;
                    const Dual<2> y = field.across - spring.origin.y;
                    const Dual<2> grown = max(exposure - spring.wait, 0.0F) * (spring.pace * max(1.0F + heading[0] * field.carry, 0.0F));
                    const Dual<2> radius = field.sites.raggedness > 0.0F && grown.value > 0.0F ? Front_outline(field.away(along, y, int(generation)), outline).radius(grown) : grown;
                    const Dual<2> down = x * heading[0] + y * heading[1] - saturating_growth(radius, row_pitch * size);
                    const Dual<2> aside = y * heading[0] - x * heading[1];
                    const Dual<2> since = drainage_age(spring.pace) - spring.wait;
                    return sum + filled(since) * below(down, aside, scale, radius.value) * spring.near;
                };
                return fold(Steps<9U>(field.flat ? 3U : 9U), summed, joined);
            });
        };
        return whole + (visible.value > 0.0F ? mix(mean, resolved(), visible) : mean);
    });
}

// --- [RESIDUE]

[[gnu::always_inline]] inline auto material_leaks::over(const Surface_state held, const Surface_state source, const material_fronts opened, const Dual<2> years) const -> Surface_state {
    const float exposure = metal::max(years.value, age);
    const auto left = [&] {
        const auto spilt = [&](const material_fronts from, const Dual<2> elapsed) {
            const bool runs = metal::min3(run.length, run.width, elapsed.value) > 0.0F;
            const Dual<2> scattered = runs && from.sites.spacing > 0.0F ? run(from.drawn(source), source, elapsed, retention) : Dual<2>();
            return runs && from.line.distance.stated() ? scattered + run(from.line, source, elapsed) : scattered;
        };
        const float transported = metal::max(source.surroundings.washed - source.deposit, 0.0F);
        const auto hung = [&] {
            const float2 lower = metric_relief(held.site, held.edge).slope;
            return exp(min(held.edge, 0.0F) * (1.0F / hanging)) * metal::saturate(metal::dot(safe_normalize(lower), bearing(run.fall))) + 1.0F;
        };
        const bool chosen = springs.count > 0U && metal::min3(run.length, run.width, age) > 0.0F;
        const Dual<2> shaped = run.gathered(source, branch(sources.seed, 3U)) * (hanging > 0.0F && metal::isfinite(held.edge.value) ? hung() : Dual<2>(1.0F));
        const Dual<2> prior = (spilt(sources, age) + (chosen ? run(springs, source, age) : Dual<2>())) * shaped;
        const Dual<2> fresh = spilt(opened, years) * (1.0F - held.oxide) * shaped;
        const Dual<2> load = prior + fresh + transported;
        const float elapsed = safe_div(age * prior.value + years.value * fresh.value + exposure * transported, load.value);
        const Dual<2> depth = max(load * thickness - held.surroundings.worn, 0.0F);
        const Deposit layer{depth, elapsed, {}, depth.value};
        const Surface_state coated = held.replaced(shade_deposit(held.surface, matter, layer), 1.0F, held.constituent, held.pores);
        const Surface_state dried = layer.laid(coated, matter, 1.0F);
        const auto wetting = [&] {
            const Dual<2> running = min((prior + fresh).without_unresolved_variance(), 1.0F);
            const float2 downward = bearing(run.fall) * film;
            const auto& runoff = held.surroundings.runoff;
            const auto around =
                with<&Surface_surroundings::runoff>(held.surroundings, metal::array<Differential, 2>{{runoff[0].field() + running * downward.x, runoff[1].field() + running * downward.y}});
            return dried.with<&Surface_state::surroundings, &Surface_state::moisture>(around, max(held.moisture.field(), running));
        };
        return film > 0.0F ? wetting() : dried;
    };
    return exposure > 0.0F && metal::max(thickness, film) > 0.0F ? left() : held;
}

[[gnu::always_inline]] inline auto material_leaks::operator()(const Surface_state held) const -> Surface_state { return over(held, held, {}, 0.0F); }

#endif
