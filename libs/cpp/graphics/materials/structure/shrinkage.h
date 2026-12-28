#pragma once

#include "fractures.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "constituents.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "roughness.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 1.0F) material_shrinkage {
    material_fractures pattern MEANING("Plan of the cracks, drawn at any size: how plates part, stray and settle, what lies in a crack and how its lips broke. The law below brings it to scale, opens "
                                       "it and gives its depth and curl");
    float depth PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Depth of the layer that dried, cooled or cured, which sets how far apart it cracks, 0 for a sound one") USUAL(0.0003F, 0.1F);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between its youngest cracks were the layer one centimeter deep") USUAL(0.03F, 0.3F);
    float growth PARAMETER(parameter_unit_one, 0.0F, 2.0F, "Exponent of that distance against the depth, 1 for a coat its ground grips and two thirds for a deep layer that dries from its face")
        USUAL(0.6F, 1.0F);
    float closest PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Distance between cracks that opened and shut many times, over the depth of the layer, and the least the first ones leave")
        USUAL(3.0F, 10.0F);
    float loss PARAMETER(parameter_unit_one, 0.0F, 0.5F, "Breadth the layer lost over its own once it had shrunk through") USUAL(0.0005F, 0.12F);
    float shrunk PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that loss reached so far, which can follow the age, the heat or any other field of the surface");
    float drying PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loss that waits for water to leave its pores, 1 for mud, clay and lime, 0 for lava, glaze, resin and paint");
    float curl PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the loss the top of a plate took beyond its foot, which lifts its edges");
    float loosened PARAMETER(parameter_unit_one, 0.0F, 100.0F, "Distance from its edge over which a plate came free of the ground and could lift, over the depth of the layer") USUAL(1.0F, 30.0F);
    float cycles PARAMETER(parameter_unit_one, 0.0F, 10000.0F, "Times it swelled and shrank again, which turns square corners into six-sided plates and closes the distance between cracks")
        USUAL(0.0F, 30.0F);
    float ripening PARAMETER(parameter_unit_one, 0.0F, 1000.0F, "Times after which half that turn is done") USUAL(3.0F, 10.0F);
    float seams PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the edges it meets that it drew back from, as the wall of a print, the side of a brick or a frame") USUAL(0.0F, 0.7F);
#ifdef __METAL_VERSION__
    auto active(const float layer) const -> bool { return layer * spacing * loss > 0.0F && pattern.network.active(); }

    auto active() const -> bool { return active(depth); }

    auto ripened() const -> float { return safe_div(cycles, cycles + ripening); }

    auto reached(const thread Surface_state& held) const -> Dual<2> { return saturate(shrunk * (1.0F - drying * held.moisture.field())); }

    auto breadth(const float layer) const -> float;

    auto cracks(const float layer, const uint piece = 0U) const -> material_fractures;

    auto cracks() const -> material_fractures { return cracks(depth); }

    auto split(const thread material_fractures& set, const thread Fracture_ground& ground, const Dual<2>& reached, const float beyond = 0.0F) const -> Fractured;

    template <typename Older>
    auto parted(const thread Surface_state& held, const Dual<2>& reached, const Older older, const float layer) const -> Surface_state;

    template <typename Older>
    auto parted(const thread Surface_state& held, const Dual<2>& reached, const Older older) const -> Surface_state {
        return parted(held, reached, older, depth);
    }

    template <typename Older>
    auto broken(const thread Surface_state& held, const Dual<2>& pressed, const Older older) const -> Surface_state;
#endif
    BREAK
} material_shrinkage;

#ifdef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_shrinkage::breadth(const float layer) const -> float {
    constexpr float stated = 0.01F;
    return metal::mix(metal::max(spacing * metal::powr(layer / stated, growth), closest * layer), closest * layer, ripened());
}

[[gnu::always_inline]] inline auto material_shrinkage::cracks(const float layer, const uint piece) const -> material_fractures {
    constexpr float bending = 0.75F;
    constexpr float middle = 0.25F;
    const float plate = breadth(layer);
    const float drawn = pattern.network.finest > 0.0F ? pattern.network.finest : metal::min(pattern.network.across, pattern.network.along);
    const material_fracture_network scaled = pattern.network.spaced(plate / drawn);
    const float lifted = metal::min(loosened * layer, middle * plate);
    const auto network = with<&material_fracture_network::down, &material_fracture_network::aperture, &material_fracture_network::maturity, &material_fracture_network::seed>(
        scaled, layer, loss * metal::min(scaled.across, scaled.along), metal::mix(scaled.maturity, 1.0F, ripened()), piece != 0U ? branch(scaled.seed, piece) : scaled.seed);
    const auto motion = with<&material_fracture_motion::curl, &material_fracture_motion::curl_reach>(pattern.motion, bending * loss * curl * lifted * lifted / layer, lifted);
    return with<&material_fractures::network, &material_fractures::motion>(pattern, network, motion);
}

[[gnu::always_inline]] inline auto material_shrinkage::split(const thread material_fractures& set, const thread Fracture_ground& ground, const Dual<2>& reached, const float beyond) const
    -> Fractured {
    enum Stream : uint { seam = 16U };

    constexpr float fraying = 0.5F;
    const Fractured found = fractures(set, ground, reached, beyond);
    const float plate = metal::min(set.network.across, set.network.along);
    const auto drawn_back = [&] {
        const uint own = branch(set.network.seed, seam);
        const auto weakness = [&] { return rough<2U>(ground.stock, float3(plate), brownian, own); };
        const Dual<2> open = seams < 1.0F ? Fractured::contact_share(saturate(0.5F + (weakness() + normal_quantile(seams)) * (1.0F / fraying))) : Dual<2>(1.0F);
        const Dual<2> opening = open * reached * (0.5F * set.network.aperture);
        const Dual<2> edge = abs(ground.edge) - opening;
        const float altered = open.value * metal::exp(-safe_div(metal::max(edge.value, 0.0F), set.filling.alteration_reach, INFINITY));
        const Fractured wall = with<&Fractured::edge, &Fractured::opening, &Fractured::presence, &Fractured::altered, &Fractured::name, &Fractured::side, &Fractured::deep>(
            found, edge, opening, open, altered, own, 1.0F, set.network.down);
        return wall.joined(found, set.network.rounding * plate);
    };
    return seams > 0.0F && metal::abs(ground.edge.value) < plate ? drawn_back() : found;
}

[[gnu::always_inline]] static inline auto bordered(const thread material_fractures& set, const thread Fractured& found, const Surface_state plates) -> Surface_state {
    return !set.filling.healed() && found.presence.value > 0.5F ? plates.with<&Surface_state::edge>(max(plates.edge, -found.edge)) : plates;
}

template <typename Older>
[[gnu::always_inline]] inline auto material_shrinkage::parted(const thread Surface_state& held, const Dual<2>& reached, const Older older, const float layer) const -> Surface_state {
    const auto plated = [&] {
        const material_fractures set = cracks(layer);
        const Fractured found = split(set, held, reached);
        return bordered(set, found, fractured(set, found, held, [&](const Surface_state plate) { return older(plate, found); }, reached));
    };
    return reached.value > 0.0F && active(layer) ? plated() : older(held, Fractured{.edge = INFINITY, .stock = held.stock});
}

template <typename Older>
[[gnu::always_inline]] inline auto material_shrinkage::broken(const thread Surface_state& held, const Dual<2>& pressed, const Older older) const -> Surface_state {
    const Surface_piece plate = held.pieces.finest();
    const Dual<2> brittle = saturate(pressed * (1.0F - drying * held.moisture.field()));
    return parted(held, brittle, older, plate.key != 0U && metal::isfinite(plate.depth) ? plate.depth : depth);
}

[[gnu::always_inline]] inline auto material_shrinkage::lost(const Surface_state held) const -> Surface_loss {
    const Dual<2> share = reached(held);
    const auto opened = [&] {
        const material_fractures set = cracks();
        const Fractured crack = split(set, Fracture_ground::on(held), share);
        return Surface_loss{filled(set, crack, share).taken, crack.stock};
    };
    return share.value > 0.0F && active() ? opened() : Surface_loss{Dual<2>(), held.site};
}

[[gnu::always_inline]] inline auto material_shrinkage::operator()(const Surface_state held, const Surface_state found) const -> Surface_state {
    const Dual<2> share = reached(found);
    const auto plated = [&] {
        const material_fractures set = cracks();
        const Fractured crack = split(set, with<&Fracture_ground::worn>(Fracture_ground::on(found), held.surroundings.worn.value), share);
        const Filled laid = filled(set, crack, share);
        const Surface_state plates =
            mineralized(held, laid, uint2(1U, 2U)).with<&Surface_state::site, &Surface_state::stock, &Surface_state::pieces>(found.site, found.stock, parted_by(set, held.pieces, crack));
        return bordered(set, crack, plates.raised(laid.taken));
    };
    return share.value > 0.0F && active() ? plated() : held;
}

#endif
