#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

struct Blade_shape {
    Dual<2> along;
    Dual<2> beside;
    Dual<2> run;
    Dual<2> fullness;
    float length;

    auto margin(const Dual<2> half_width) const -> Dual<2> {
        const Dual<2> from_side = abs(beside) - half_width * fullness;
        const Dual<2> beyond = max(-along, along - length);
        return metal::min(from_side.value, beyond.value) > 0.0F ? ::length(from_side, beyond) : max(from_side, beyond);
    }
};

struct Blade_profile {
    float widest;
    float slimness;

    auto ends() const -> float2 { return slimness * float2(1.0F, (1.0F - widest) / widest); }

    auto mean_width() const -> float {
        const float2 taper = ends();
        const float integral = log_gamma(1.0F + taper.x) + log_gamma(1.0F + taper.y) - log_gamma(2.0F + taper.x + taper.y);
        return metal::exp(integral - metal::dot(taper, metal::log(float2(widest, 1.0F - widest))));
    }

    MEANING("Width at a place from 0 to 1 over the greatest, and the mean of it for the share a pixel hides") [[gnu::always_inline]] auto filled(const Dual<2> place, const float seen) const
        -> Dual<2> {
        return seen > 0.0F ? (*this)(place, Dual<2>(), 1.0F, 0.0F).fullness * seen + mean_width() * (1.0F - seen) : Dual<2>(mean_width());
    }

    [[gnu::always_inline]] auto operator()(const Dual<2> along, const Dual<2> across, const float extent, const float bow) const -> Blade_shape {
        constexpr float end = 0x1p-10F;
        const float position = along.value / extent;
        const float t = metal::clamp(position, end, 1.0F - end);
        const Dual<2> run(t, along.slope * (float(t == position) / extent));
        const auto turning = Dual<2>::outer(run.slope, run.slope);
        const Dual<2> beside(across.value - 4.0F * bow * t * (1.0F - t), across.slope - 4.0F * bow * (1.0F - 2.0F * t) * run.slope, 8.0F * bow * turning);
        const float2 taper = ends();
        const float2 spans(t, 1.0F - t);
        const float2 sides = metal::powr(spans / float2(widest, 1.0F - widest), taper);
        const float level = sides.x * sides.y;
        const float2 rates = taper / spans;
        const float bend = metal::dot(rates, (taper - 1.0F) / spans) - 2.0F * rates.x * rates.y;
        const Dual<2> fullness(level, run.slope * (level * (rates.x - rates.y)), turning * (level * bend));
        return {along, beside, run, fullness, extent};
    }
};

#endif
