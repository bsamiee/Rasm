#pragma once

#include "graphics/materials/layouts/fixings.h"
#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) SUBJECT(pattern) material_nailing {
    material_constituent head MEANING("Metal or rust of a head");
    material_fixings fixings MEANING("Where they were driven, over the studs, battens or joists behind the boards");
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a head") USUAL(0.001F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height a head stands above the board, below 0 where it was punched in") USUAL(-0.003F, 0.002F);
    packed_float3 stain COLOR("Color of wood full of its iron: blue-black where tannin holds it, rust brown in wood without");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Iron the wood beside a head holds once the stain is full, 1 for as much as that color shows, 0 for a head that never rusts")
        USUAL(0.0F, 2.0F);
    float strength_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings a stain reaches from one head to the next");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance iron soaks along the grain from a head") USUAL(0.0F, 0.03F);
    float narrowing PARAMETER(parameter_unit_one, 1.0F, 20.0F, "Times farther it soaks along the grain than across") USUAL(1.0F, 5.0F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Iron rain carries down the face below a head, over that the wood beside it holds, 0 on a floor");
    material_run run MEANING("Shape of that streak and the years it takes to fill");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the heads were wet, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    STAGE
} material_nailing;

#ifdef __METAL_VERSION__

struct Nail_marks {
    Dual<2> cover MEANING("Share of the texel under a head");
    Dual<2> iron MEANING("Iron in the wood, 1 beside a head of the mean strength");
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_nailing::operator()(const Surface_state held) const -> Surface_state {
    constexpr float faded = 3.0F;
    const auto driven = [&]() -> Surface_state {
        const metal::float3x3 into = surface_axes(held.unit.within) * metal::transpose(surface_axes(held.site));
        const float2 fall = safe_normalize((into * float3(bearing(run.fall), 0.0F)).xy);
        const Nail_marks marks = fixings.uphill(held, fall, washed > 0.0F ? faded * run.length : 0.0F, Nail_marks{}, [&](const Nail_marks before, const Fixing nail) -> Nail_marks {
            const float size = metal::exp2(strength_spread * triangular_quantile(unit_draws(nail.key).x));
            const Dual<2> down = nail.along * fall.x + nail.across * fall.y;
            const Dual<2> aside = nail.across * fall.x - nail.along * fall.y;
            const auto soaked = [&] { return exp((squared(nail.along) + squared(nail.across * narrowing)) * (-1.0F / (halo * halo))); };
            const Dual<2> iron = (nail.own && halo > 0.0F ? soaked() : Dual<2>()) + (washed > 0.0F ? run.below(down, aside, size) * washed : Dual<2>());
            return {nail.own ? max(before.cover, nail.covered(radius)) : before.cover, before.iron + iron * size};
        });

        const float grown = -expm1(-metal::min(years, held.age) / run.filling);
        const Dual<2> iron = marks.iron * (strength * grown) * unit_coverage(held.edge);
        const Band_spectrum black = Pigment::from(float3(stain)).absorption;
        const Surface_state stained = redyed(held, [&](const Band_spectrum own) { return own + black * iron.value; });
        return stained.replaced(head.surface(stained.surface), marks.cover, held.constituent + 1U)
            .with<&Surface_state::hardness>(mix(held.hardness, head.hardness, marks.cover))
            .raised(marks.cover * rise);
    };
    return present(float3(held.unit.half_extent).xy) && fixings.stated(held) ? driven() : held;
}

#endif
