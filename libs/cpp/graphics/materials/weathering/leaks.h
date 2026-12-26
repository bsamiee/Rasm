#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "fronts.h"
#include "growth.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leak_rows = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_run {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance a run fades over at the mean growth rate of the largest sources") USUAL(0.02F, 0.5F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Half width of that run at its source") USUAL(0.001F, 0.01F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width a run gains over the distance it fell") USUAL(0.0F, 0.05F);
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction water runs in, 1.5708 down the picture");
    float filling PARAMETER(parameter_unit_year, 0.001F, 500.0F, "Time in which a run builds up");
#ifdef __METAL_VERSION__
    auto operator()(const struct Front_ground ground, const struct Surface_state held, const Dual<2> years, const float retention = 0.0F) const -> Dual<2>;
#endif
} material_run;

typedef struct ROLE(wear, 0.3F) material_leaks {
    material_matter matter MEANING("What the water carries and leaves behind");
    material_fronts sources MEANING("Places it leaks from, the dose being years. Coating failures supply additional sources as they open");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the sources have been open, 0 for none");
    material_run run MEANING("Shape the water draws below each");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness left at the source of a full run") USUAL(0.000001F, 0.0005F);
    float retention PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Radius a source must reach before water carries its residue away, 0 for immediate drainage");
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const struct Surface_state source, const material_fronts opened, const Dual<2> years) const -> struct Surface_state;
#endif
} material_leaks;

static_assert(sizeof(material_leaks) == 232U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RUNOFF]

inline auto material_run::operator()(const Front_ground ground, const Surface_state held, const Dual<2> years, const float retention) const -> Dual<2> {
    constexpr float faded = 3.0F;
    constexpr int columns = 3;
    const Dual<2> exposure = (years * ground.rate).without_unresolved_variance();
    const float2 direction = bearing(fall);
    const float2 runoff = held.surroundings.runoff;
    const float2 course = runoff + direction * held.surroundings.water.value;
    const float2 heading = safe_div(course, float2(metal::length(course)), direction) * rotation(ground.axis);
    const float2 rate = heading / ground.cell;
    const int lane = int(metal::abs(rate.y) > metal::abs(rate.x));
    const float row_pitch = 1.0F / metal::abs(rate[lane]);
    const float2 step = rate * row_pitch;
    const float mean_speed = ground.sites.speed * ground.sites.speed_moment(1.0F);
    const float longest = length * metal::sqrt(safe_div(ground.sites.speed * metal::exp2(ground.sites.speed_spread), mean_speed, 1.0F));
    const Steps<material_leak_rows> rows(2.0F + metal::ceil(faded * longest / row_pitch));
    const float2 gradient = ground.across.slope * heading.x - ground.along.slope * heading.y;
    const float pixel = metal::max(metal::length(ground.along.slope) / ground.cell.x, metal::length(ground.across.slope) / ground.cell.y);
    const auto drainage_age = [&](const float pace) { return exposure - safe_div(retention, pace, retention > 0.0F ? INFINITY : 0.0F); };
    const auto average_load = [&](const float pace) {
        const Dual<2> elapsed = max(drainage_age(pace), 0.0F);
        const auto empty = [&](const float time) { return time > 0.0F ? exp(elapsed * (-1.0F / time)) : Dual<2>(); };
        const Dual<2> waiting = empty(ground.sites.delay);
        const float interval = ground.sites.delay - filling;
        const Dual<2> simultaneous = waiting * elapsed * safe_div(1.0F, ground.sites.delay);
        const Dual<2> delayed = metal::abs(interval) > 0.01F * ground.sites.delay ? (waiting - empty(filling)) * safe_div(filling, interval) : simultaneous;
        return elapsed.value > 0.0F ? saturate(1.0F - waiting - delayed) * (metal::sqrt(M_PI_F) * width * length / (ground.cell.x * ground.cell.y)) : Dual<2>();
    };
    return fold(Steps<material_front_generations>(metal::max(ground.sites.generations, 1U)), Dual<2>(), [&](const uint generation, const Dual<2> whole) {
        const float size = metal::ldexp(1.0F, -int(generation));
        const Dual<2> mean = average_load(size * mean_speed);
        const float visible = noise_visibility(pixel / size);
        const float2 place = ground.place(int(generation));
        const auto resolved = [&] {
            return fold(rows, mean * metal::exp(-(float(rows.count) - 2.0F) * row_pitch / length), [&](const uint row, const Dual<2> summed) {
                const int2 center = int2(metal::floor(place - (float(row) - 1.0F) * step));
                const auto beside = [&](const int column) -> Dual<2> {
                    const int across = column - columns / 2;
                    const Colony spring = ground.colony(int3(center + int2(lane == 1 ? across : 0, lane == 1 ? 0 : across), int(generation)));
                    const float scale = size * metal::sqrt(safe_div(spring.pace, size * mean_speed, 1.0F));
                    const float source = width * scale;
                    const float start = metal::sqrt(source * source + metal::length_squared(gradient) / 6.0F);
                    const float drain = metal::mix(spring.outlet, float(heading.x > 0.0F), metal::abs(heading.x));
                    const float outlet = spring.origin.x + metal::mix(-spring.cut.x, spring.cut.y, drain);
                    const Dual<2> x = ground.along - outlet;
                    const Dual<2> y = ground.across - spring.origin.y;
                    const Dual<2> grown = max(exposure - spring.wait, 0.0F) * (spring.pace * metal::max(1.0F + heading.x * ground.carry, 0.0F));
                    const Dual<2> down = x * heading.x + y * heading.y - saturating_growth(grown, row_pitch * size);
                    const Dual<2> aside = y * heading.x - x * heading.y;
                    const Dual<2> fallen = max(down, 0.0F);
                    const Dual<2> reach = fallen * spreading + start;
                    const Dual<2> above = min(down, 0.0F);
                    const Dual<2> since = drainage_age(spring.pace) - spring.wait;
                    const Dual<2> strength = filling > 0.0F ? saturating_growth(max(since, 0.0F), filling) / filling : coverage(-since);
                    return strength * exp(-(squared(aside) + squared(above)) / squared(reach) - fallen * (1.0F / (length * scale))) * source / reach;
                };
                return summed + beside(0) + beside(1) + beside(2);
            });
        };
        return whole + (visible > 0.0F ? mix(mean, resolved(), visible) : mean);
    });
}

// --- [RESIDUE]

inline auto material_leaks::over(const Surface_state held, const Surface_state source, const material_fronts opened, const Dual<2> years) const -> Surface_state {
    const float exposure = metal::max(years.value, age);
    const auto left = [&] {
        const auto spilt = [&](const material_fronts from, const Dual<2> elapsed) {
            return metal::min3(from.sites.spacing, run.length, run.width) > 0.0F && elapsed.value > 0.0F ? run(from.drawn(source), source, elapsed, retention) : Dual<2>();
        };
        const float transported = metal::max(source.surroundings.washed - source.deposit, 0.0F);
        const Dual<2> prior = spilt(sources, age);
        const Dual<2> fresh = spilt(opened, years) * (1.0F - held.oxide);
        const Dual<2> load = prior + fresh + transported;
        const float elapsed = safe_div(age * prior.value + years.value * fresh.value + exposure * transported, load.value);
        const Deposit layer{max(load * thickness - held.surroundings.worn, 0.0F), elapsed, {}, 0.0F};
        const float hidden = layer.hiding(matter);
        return held.replaced(shade_deposit(held.surface, matter, layer), 1.0F, held.constituent)
            .raised(layer.depth)
            .with<&Surface_state::deposit, &Surface_state::glint_density>(held.deposit + (1.0F - held.deposit) * hidden, held.glint_density * (1.0F - hidden));
    };
    return metal::min(exposure, thickness) > 0.0F ? left() : held;
}

inline auto material_leaks::operator()(const Surface_state held) const -> Surface_state { return over(held, held, {}, 0.0F); }

#endif
