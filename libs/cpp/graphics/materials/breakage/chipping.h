#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/materials/structure/roughness.h"
#include "graphics/shading/fields/boolean_model.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct ROLE(finish, 0.3F) SUBJECT(relief) material_chipping {
    float share PARAMETER(parameter_unit_one, 0.0F, 0.9F, "Share of a border that broke away") USUAL(0.0F, 0.5F);
    float size PARAMETER(parameter_unit_meter, 0.0F, 0.5F, "Diameter of the largest chip") USUAL(0.004F, 0.04F);
    float slope PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Depth of a chip over its radius") USUAL(0.2F, 0.6F);
    float jag PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Standard deviation of a broken face over the depth of its chip") USUAL(0.1F, 0.4F);
    float hurst PARAMETER(parameter_unit_one, 0.0F, 8.0F, "Hurst exponent of a broken face, 1 for smooth bays, 0.4 for ragged ones and 4 for one size alone") USUAL(0.7F, 1.0F);
    float gathering PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from the border over which chips thin out, 0 for chips on the border alone") USUAL(0.0F, 0.1F);
    uint32_t halvings PARAMETER(parameter_unit_one, 0, 6, "Halvings from the largest chip to the smallest, each size taking an equal share");
#ifdef __METAL_VERSION__

private:
    static constexpr constant float nearest MEANING("Least distance from the border to the middle of a chip, over its radius") = 0.5F;
    static constexpr constant float rarest MEANING("Draw past which none lies farther in") = 0x1p-8F;

public:
    auto active() const -> bool { return share * size * slope > 0.0F; }

    auto inside(const float radius, const float draw) const -> float { return metal::max(nearest * radius, -gathering * metal::log(metal::max(draw, rarest))); }

    auto stray() const -> float { return metal::sqrt(1.0F + farthest_deviation * jag) - 1.0F; }

    auto reach() const -> float { return active() ? inside(0.5F * size, rarest) + 0.5F * size * (1.0F + stray()) : 0.0F; }

    auto lost(const Dual<2> outline, const Dual<2> face, const Surface_location& stock, const uint key) const -> struct Chipped;
#endif
    MARKS
} material_chipping;

#ifdef __METAL_VERSION__

struct Chipped {
    Dual<2> loss MEANING("Meters broken off the face");
    Dual<2> share MEANING("Share of the area that shows a broken face");

    static auto bitten(const Boolean_element<2>& chip, const Surface_location& stock, const float jag, const float hurst, const float slope) -> Chipped {
        const Dual<2> split = jag > 0.0F ? min(rough<4U>(stock, chip.radius, hurst, chip.words.z), farthest_deviation) * jag : Dual<2>();
        const Dual<2> inside = 1.0F - length_squared(chip.local) + split;
        const Dual<2> across = dot(chip.local, bearing(math_tau * chip.draw.x));
        const Dual<2> section = max(inside, 0.0F) * max(1.0F - 0.5F * across, 0.0F);
        return {section * (slope * chip.radius), shape_coverage(-inside)};
    }

    auto marked(const Surface_state& held) const -> Surface_state;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto border_normal(const Surface_location& at, const Dual<2> outline) -> Dual_vector<2, 2> {
    const float2 transverse(-outline.slope.y, outline.slope.x);
    const float2 along = at.dx.xy * transverse.x + at.dy.xy * transverse.y;
    const float scale = safe_div(wedge(at.dx.xy, at.dy.xy), metal::length_squared(along));
    return varying_direction(planar_normal(at, outline), Dual<2>(0.0F, outline.curvature * (transverse * scale)));
}

inline auto material_chipping::lost(const Dual<2> outline, const Dual<2> face, const Surface_location& stock, const uint key) const -> Chipped {
    const auto broken = [&] {
        const auto bitten = [&](const Chipped held, const Boolean_element<2>& chip) {
            const float inward = inside(chip.radius, chip.draw.y);
            const Dual<2> attached = saturate(1.0F + (outline + inward) / chip.radius);
            const Chipped taken = Chipped::bitten(chip, stock, jag, hurst, slope);
            return Chipped{max(held.loss, taken.loss * attached), max(held.share, taken.share * attached)};
        };
        const auto joined = [&](const Chipped& held, const Chipped drawn, const Boolean_level& level) {
            constexpr float straddling = 2.36F;
            const Dual<2> beside = shape_coverage(-outline - nearest * level.radius, straddling * level.radius);
            const Dual<2> attached = gathering > 0.0F ? mix(exp(min(outline, 0.0F) * (1.0F / gathering)), 1.0F, beside) : beside;
            const Dual<2> bare = 1.0F - held.share;
            const Dual<2> dents = level.bowls(slope) * attached;
            const float scatter = dents.value * metal::fdim(2.0F / 3.0F * slope * level.radius, dents.value);
            const Dual<2> hidden = with<&Dual<2>::variance>(dents, scatter) * bare;
            return Chipped{max(held.loss, drawn.loss * level.seen) + hidden, held.share + bare * (drawn.share * level.seen + level.covered() * attached)};
        };
        const Boolean_model law{.share = share, .size = size, .least = nearest, .levels = halvings + 1U, .stray = stray()};
        const Chipped found = boolean_fold<2>(law, stock, branch(key, 2U), Chipped{}, bitten, joined);
        return Chipped{found.loss * face, found.share * face};
    };
    return active() && face.value > 0.0F && outline.value > -reach() - metal::length(outline.slope) ? broken() : Chipped{};
}

[[gnu::always_inline]] inline auto Chipped::marked(const Surface_state& held) const -> Surface_state {
    const Dual<2> broken = mix(held.unit.broken.field(), 1.0F, share);
    const auto unit = with<&Surface_unit::broken, &Surface_unit::break_depth>(held.unit, broken, max(held.unit.break_depth.field(), loss));
    return held.with<&Surface_state::unit, &Surface_state::wear>(unit, metal::max(held.wear, broken.value));
}

[[gnu::always_inline]] inline auto material_chipping::lost(const Surface_state held) const -> Surface_loss {
    const Chipped found = lost(max(held.edge, -held.pieces.wall().distance.field()), shape_coverage(held.edge), held.stock, held.element ^ held.pieces.finest().key);
    return {found.loss, found.share.value};
}

[[gnu::always_inline]] inline auto material_chipping::operator()(const Surface_state held, const Local_loss taken) const -> Surface_state {
    constexpr float lip = 0x1p-4F;
    const Dual<2> gone = taken.here();
    const float stray = metal::min(metal::max(gone.value, 0.0F), metal::sqrt(gone.variance));
    const float struck = safe_div(stray * stray, stray * stray + gone.variance);
    const auto bared = [&](const float beyond) __attribute__((always_inline)) { return saturate((gone + beyond) * safe_div(1.0F, lip * 0.5F * size * slope)); };
    return Chipped{gone, mix(bared(-stray), bared(safe_div(stray, struck) - stray), struck)}.marked(held);
}

#endif
