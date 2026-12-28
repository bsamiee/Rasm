#pragma once

#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_shrinkage {
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of the layer that dried, cooled or cured, which sets how far apart it cracks, 0 for a sound one") USUAL(0.002F, 0.1F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between cracks were the layer one centimeter deep, growing with the two-thirds power of its depth") USUAL(0.03F, 0.2F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Breadth the layer lost over its own once it had shrunk through") USUAL(0.005F, 0.12F);
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that loss the top of a plate took beyond its foot, which lifts its edges");
    float cycles PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times it swelled and shrank again, square corners turning into six-sided plates") USUAL(0.0F, 30.0F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Variation in the breadth of the plates") USUAL(0.3F, 0.9F);
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Distance a crack strays from its line over the breadth of a plate") USUAL(0.02F, 0.1F);
    float settling PARAMETER(parameter_unit_meter, 0.0F, 0.05F, "Standard deviation of the height and lean a loosened plate came to rest with") USUAL(0.0F, 0.005F);
    float silting PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the depth of a crack that filled again");
    material_fracture_filling filling MEANING("What lies at the foot of a crack, and the rim its walls took");
    uint32_t seed MEANING("Draw of the cracks");
#ifdef __METAL_VERSION__
    auto active() const -> bool { return depth * spacing * loss > 0.0F; }

    auto breadth() const -> float;

    auto cracks() const -> material_fractures;

    auto settled(const Surface_state& plate, const uint piece, const Fractured& found, const Surface_location at, const Dual<2>& shrunk) const -> Surface_state;

    template <typename Older>
    auto parted(const Surface_state& held, const Dual<2>& shrunk, const Older older) const -> Surface_state;
#endif
    STAGE
} material_shrinkage;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_shrinkage::breadth() const -> float {
    constexpr float stated = 0.01F;
    constexpr float growth = 2.0F / 3.0F;
    constexpr float closest = 3.0F;
    return metal::max(spacing * metal::powr(depth / stated, growth), closest * depth);
}

inline auto material_shrinkage::cracks() const -> material_fractures {
    constexpr uint generations = 2U;
    constexpr float parting = 0.6F;
    constexpr float ripening = 4.0F;
    const float plate = breadth();
    const float oldest = plate * metal::sqrt(2.0F * (1.0F + parting));
    const float lifted = metal::min(2.0F * depth, 0.25F * plate);
    return {
        .network =
            {.walls = {.amplitude = raggedness * plate, .reach = 0.6F * plate, .hurst = 0.7F, .ductility = 0.4F},
                .across = oldest,
                .along = oldest,
                .turn = 0.9F,
                .spread = irregularity,
                .bend = 0.5F,
                .share = 1.0F,
                .aperture = loss * oldest,
                .aperture_spread = 0.3F,
                .scaling = 1.0F,
                .divisions = generations,
                .division = parting,
                .healing = cycles / (cycles + ripening),
                .rounding = 0.05F,
                .seed = seed},
        .motion = {.curl = loss * curl * lifted * lifted / depth, .curl_reach = lifted},
        .filling = with<&material_fracture_filling::body>(filling, with<&material_constituent::relief>(filling.body, depth * (silting - 1.0F)))
    };
}

inline auto material_shrinkage::settled(const Surface_state& plate, const uint piece, const Fractured& found, const Surface_location at, const Dual<2>& shrunk) const -> Surface_state {
    const float side = breadth();
    const auto rested = [&] {
        const float4 lean = signed_draws(pcg(uint4(piece, seed, 8U, 0U)));
        const float3 tilt = float3(lean.xy / side, 0.0F);
        const float seen = noise_visibility(at.footprint() / side);
        return plate.raised(Dual<2>(lean.z + metal::dot(at.point - found.center, tilt), at.differential(tilt)) * shrunk * (settling * seen));
    };
    return settling > 0.0F ? rested() : plate;
}

template <typename Older>
inline auto material_shrinkage::parted(const Surface_state& held, const Dual<2>& shrunk, const Older older) const -> Surface_state {
    const auto split = [&] {
        const material_fractures set = cracks();
        const Fractured found = fractures(set, held.stock, shrunk);
        return fractured(set, found, held, [&](const Surface_state plate) { return settled(older(plate, found), plate.element, found, held.stock, shrunk); }, shrunk);
    };
    return shrunk.value > 0.0F && active() ? split() : older(held, Fractured{.edge = INFINITY, .stock = held.stock});
}

inline auto material_shrinkage::operator()(const Surface_state held) const -> Surface_state {
    return parted(held, saturate(1.0F - held.moisture.field()), [](const Surface_state plate, const Fractured&) { return plate; });
}

#endif
