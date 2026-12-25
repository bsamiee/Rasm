#pragma once

#include "../../shading/primitives.h"
#include "../stage.h"
#include "fronts.h"
#include "growth.h"

// --- [VALUES] --------------------------------------------------------------------------

enum { material_leak_generations = 4, material_leak_rows = 12 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_run {
    float length PARAMETER(parameter_unit_meter, 0.0001F, 10.0F, "Distance over which a run of the largest source fades, smaller ones fading in proportion") USUAL(0.02F, 0.5F);
    float width PARAMETER(parameter_unit_meter, 0.0001F, 1.0F, "Half width of that run at its source") USUAL(0.001F, 0.01F);
    float spreading PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Half width a run gains over the distance it fell") USUAL(0.0F, 0.05F);
    float fall PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction water runs in, 1.5708 down the picture");
    float filling PARAMETER(parameter_unit_year, 0.001F, 500.0F, "Time in which a run builds up");
#ifdef __METAL_VERSION__
    auto operator()(const struct Front_ground ground, const float footprint, const Dual<2> years) const -> Dual<2>;
#endif
} material_run;

typedef struct ROLE(wear, 0.3F) material_leaks {
    material_matter matter MEANING("What the water carries and leaves behind");
    material_fronts sources MEANING("Places it leaks from, the dose being years. Handing on the fronts of a rust or a loss starts a run at each of them");
    float age PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the sources have been open, 0 for none");
    material_run run MEANING("Shape the water draws below each");
    float thickness PARAMETER(parameter_unit_meter, 0.0F, 0.01F, "Thickness left at the source of a full run") USUAL(0.000001F, 0.0005F);
    uint32_t reserved;
    STAGE
#ifdef __METAL_VERSION__
    auto over(const struct Surface_state held, const struct Surface_state source) const -> struct Surface_state;
#endif
} material_leaks;

static_assert(sizeof(material_leaks) == 232U);

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_run::operator()(const Front_ground ground, const float footprint, const Dual<2> years) const -> Dual<2> {
    constexpr float faded = 3.0F;
    constexpr int columns = 3;
    const Dual<2> exposure = with<&Dual<2>::variance, &Dual<2>::slope_variance>(years * ground.rate, 0.0F, 0.0F);
    const float2 heading = bearing(fall) * rotation(ground.axis);
    const int lane = int(metal::abs(heading.y) > metal::abs(heading.x));
    const Steps<material_leak_rows> rows(1.0F + metal::ceil(faded * length / ground.cell[lane]));
    return fold(Steps<material_leak_generations>(metal::max(ground.sites.generations, 1U)), Dual<2>(), [&](const uint generation, const Dual<2> whole) {
        const float size = metal::ldexp(1.0F, -int(generation));
        const float start = metal::length(float2(width * size, footprint));
        const float2 place = ground.place(int(generation));
        const float2 step = heading / (ground.cell * metal::abs(heading[lane]) / ground.cell[lane]);
        return fold(rows, whole, [&](const uint row, const Dual<2> summed) {
            const int2 center = int2(metal::floor(place - float(row) * step));
            const auto beside = [&](const int column) -> Dual<2> {
                const int across = column - columns / 2;
                const Colony spring = ground.colony(int3(center + int2(lane == 1 ? across : 0, lane == 1 ? 0 : across), int(generation)));
                const Dual<2> x = ground.along - spring.origin.x;
                const Dual<2> y = ground.across - spring.origin.y;
                const Dual<2> down = x * heading.x + y * heading.y;
                const Dual<2> aside = y * heading.x - x * heading.y;
                const Dual<2> fallen = max(down, 0.0F);
                const Dual<2> reach = fallen * spreading + start;
                const Dual<2> above = min(down, 0.0F);
                const Dual<2> strength = 1.0F - exp(-max(exposure - spring.wait, 0.0F) * (1.0F / filling));
                return strength * exp(-(aside * aside + above * above) / (reach * reach) - fallen * (1.0F / (length * size))) * (width * size) / reach;
            };
            return summed + beside(0) + beside(1) + beside(2);
        });
    });
}

inline auto material_leaks::over(const Surface_state held, const Surface_state source) const -> Surface_state {
    const auto left = [&] {
        const Dual<2> load = run(sources.drawn(source), held.site.footprint(), age);
        const Dual<2> depth = load * thickness;
        const Deposit layer{max(depth - held.surroundings.worn, 0.0F), age * load.value, {}, 0.0F};
        return held.replaced(laid(held.surface, matter, layer), 1.0F, held.constituent)
            .raised(depth)
            .with<&Surface_state::deposit>(metal::max(held.deposit, 1.0F - metal::exp(-layer.depth.value * matter.scattering)));
    };
    return metal::min(metal::min(age, sources.sites.spacing), metal::min(thickness, run.length)) > 0.0F ? left() : held;
}

inline auto material_leaks::operator()(const Surface_state held) const -> Surface_state { return over(held, held); }

#endif
