#pragma once

#include "graphics/materials/stage.h"
#include "graphics/materials/structure/constituents.h"
#include "graphics/materials/weathering/leaks.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/materials/coatings/dye.h"
#include "graphics/materials/layouts/units.h"
#include "graphics/shading/color/pigment.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_nail_rows = 8 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_nailing {
    material_constituent head MEANING("Metal or rust of a head");
    float pitch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the studs, battens or joists behind the boards, 0 for no nails") USUAL(0.3F, 0.7F);
    float inset PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance from the edge of a board to a head, one row down the middle of boards no wider than two of it") USUAL(0.015F, 0.05F);
    float radius PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Radius of a head") USUAL(0.001F, 0.006F);
    float rise PARAMETER(parameter_unit_meter, -0.02F, 0.02F, "Height a head stands above the board, below 0 where it was punched in") USUAL(-0.003F, 0.002F);
    float stray PARAMETER(parameter_unit_meter, 0.0F, 0.1F, "Farthest a head was driven beside its place") USUAL(0.0F, 0.01F);
    packed_float3 stain COLOR("Color of wood full of its iron: blue-black where tannin holds it, rust brown in wood without");
    float strength PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Iron the wood beside a head holds once the stain is full, 1 for as much as that color shows, 0 for a head that never rusts")
        USUAL(0.0F, 2.0F);
    float strength_spread PARAMETER(parameter_unit_one, 0.0F, 3.0F, "Halvings and doublings a stain reaches from one head to the next");
    float halo PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Distance iron soaks along the grain from a head") USUAL(0.0F, 0.03F);
    float narrowing PARAMETER(parameter_unit_one, 1.0F, 20.0F, "Times farther it soaks along the grain than across") USUAL(1.0F, 5.0F);
    float washed PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Iron rain carries down the face below a head, over that the wood beside it holds, 0 on a floor");
    material_run run MEANING("Shape of that streak and the years it takes to fill");
    float years PARAMETER(parameter_unit_year, 0.0F, 1000.0F, "Time the heads were wet, no longer than since the face was laid") USUAL(0.0F, 50.0F);
    uint32_t seed SEED("Draw of the heads");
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
    const float2 half_extent = float3(held.unit.half_extent).xy;
    const auto driven = [&]() -> Surface_state {
        const Surface_location within = held.unit.within;
        const metal::float3x3 into = surface_axes(within) * metal::transpose(surface_axes(held.site));
        const float2 fall = safe_normalize((into * float3(bearing(run.fall), 0.0F)).xy);
        const bool lengthwise = metal::abs(fall.x) > metal::abs(fall.y);

        const float2 along = float3(held.unit.along).xy;
        const Lattice_repeat studs = Lattice_repeat::fitted(Pattern_period(float2(held.unit.period)), float2(pitch));
        const float spacing = metal::length(along * studs.pitch);
        const float course = 2.0F * half_extent.y;
        const float edge = metal::max(half_extent.y - inset, 0.0F);
        const uint sides = edge > 0.0F ? 2U : 1U;
        const Dual<2> u = within.along(float3(1.0F, 0.0F, 0.0F)) + metal::dot(float3(held.unit.center).xy, along);
        const Dual<2> v = within.along(float3(0.0F, 1.0F, 0.0F));
        const float nearest = metal::rint(u.value / spacing);
        const Steps<material_nail_rows> rows(washed > 0.0F ? 1.0F + metal::ceil(faded * run.length / (lengthwise ? spacing : course)) : 1.0F);

        const Nail_marks marks = fold(Steps<2U * material_nail_rows>(sides * rows.count), Nail_marks{}, [&](const uint index, const Nail_marks before) -> Nail_marks {
            const float above = float(index / sides);
            const float side = sides > 1U ? 2.0F * float(index % sides) - 1.0F : 0.0F;
            const float stud = nearest - (lengthwise ? above * metal::sign(fall.x) : 0.0F);
            const float row = lengthwise ? 0.0F : -above * metal::sign(fall.y);
            const float2 wrapped = studs.wrapped(float2(stud));
            const float named = metal::abs(along.x) > metal::abs(along.y) ? wrapped.x : wrapped.y;
            const float4 draw = unit_draws(int4(int(named), held.unit.address.y + int(row), int(side), 0), seed);
            const Dual<2> x = u - stud * spacing - stray * (2.0F * draw.x - 1.0F);
            const Dual<2> y = v - row * course - side * edge - stray * (2.0F * draw.y - 1.0F);
            const bool beside = above == 0.0F;
            const bool standing = !beside || metal::abs(within.point.x - x.value) < half_extent.x;
            const auto bled = [&]() -> Nail_marks {
                const float size = metal::exp2(strength_spread * triangular_quantile(draw.z));
                const Dual<2> down = x * fall.x + y * fall.y;
                const Dual<2> aside = y * fall.x - x * fall.y;
                const Dual<2> fallen = max(down, 0.0F);
                const Dual<2> reach = fallen * run.spreading + run.width;
                const auto streaked = [&] { return exp(-(squared(aside) + squared(min(down, 0.0F))) / squared(reach) - fallen * (1.0F / (run.length * size))) * (washed * run.width) / reach; };
                const auto soaked = [&] { return exp((squared(x) + squared(y * narrowing)) * (-1.0F / (halo * halo))); };
                const Dual<2> iron = (beside && halo > 0.0F ? soaked() : Dual<2>()) + (washed > 0.0F ? streaked() : Dual<2>());
                return {beside ? max(before.cover, coverage(length(x, y) - radius)) : before.cover, before.iron + iron * size};
            };
            return standing ? bled() : before;
        });

        const float grown = -expm1(-metal::min(years, held.age) / run.filling);
        const Dual<2> iron = marks.iron * (strength * grown) * unit_coverage(held.edge);
        const Band_spectrum black = Pigment::from(float3(stain)).absorption;
        const Surface_state stained = redyed(held, [&](const Band_spectrum own) { return own + black * iron.value; });
        return stained.replaced(head.surface(stained.surface), marks.cover, held.constituent + 1U)
            .with<&Surface_state::hardness>(mix(held.hardness, head.hardness, marks.cover))
            .raised(marks.cover * rise);
    };
    return pitch > 0.0F && present(half_extent) ? driven() : held;
}

#endif
