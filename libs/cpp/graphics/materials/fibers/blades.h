#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/shapes.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <int N>
struct Stem_section {
    Dual<N> beside;
    Dual<N> diameter;
    Dual<N> beyond = -INFINITY;

    [[gnu::always_inline]] static auto between(const Dual<N>& along, const Dual<N>& across, const float extent, const Dual<N>& width) -> Stem_section {
        return {across, width, extent > 0.0F ? max(-along, along - extent) : Dual<N>(INFINITY)};
    }

    [[gnu::always_inline]] auto edge(const Dual<N>& rounding = 0.0F) const -> Dual<N> {
        const Dual<N> side = abs(beside) - 0.5F * diameter;
        return metal::isfinite(beyond.value) ? corner_distance(side + rounding, beyond + rounding) - rounding : max(side, beyond);
    }
};

struct Stem_bend {
    float slope;
    float curl;

    auto lean(const Dual<2> along) const -> Dual<2> { return slope + along * curl; }

    auto offset(const Dual<2> along) const -> Dual<2> { return along.mapped(along.value * (slope + 0.5F * curl * along.value), lean(along).value, curl); }
};

struct Blade_shape {
    Dual<2> along;
    Dual<2> beside;
    Dual<2> run;
    Dual<2> fullness;
    float length;

    auto margin(const Dual<2> half_width) const -> Dual<2> { return Stem_section<2>::between(along, beside, length, 2.0F * half_width * fullness).edge(); }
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

    MEANING("Width at a place from 0 to 1 over the greatest, and the mean of it for the share a pixel hides") auto filled(const Dual<2> place, const float seen) const -> Dual<2> {
        return seen > 0.0F ? (*this)(place, Dual<2>(), 1.0F, 0.0F).fullness * seen + mean_width() * (1.0F - seen) : Dual<2>(mean_width());
    }

    [[gnu::always_inline]] auto operator()(const Dual<2> along, const Dual<2> across, const float extent, const float bow) const -> Blade_shape {
        constexpr float end = 0x1p-10F;
        const float position = along.value / extent;
        const float t = metal::clamp(position, end, 1.0F - end);
        const Dual<2> run = along.mapped(t, float(t == position) / extent);
        const Dual<2> beside = across - Stem_bend{4.0F * bow, -8.0F * bow}.offset(saturate(along / extent));
        const float2 taper = ends();
        const float2 spans(t, 1.0F - t);
        const float2 sides = metal::powr(spans / float2(widest, 1.0F - widest), taper);
        const float level = sides.x * sides.y;
        const float2 rates = taper / spans;
        const float bend = metal::dot(rates, (taper - 1.0F) / spans) - 2.0F * rates.x * rates.y;
        const Dual<2> fullness = run.mapped(level, level * (rates.x - rates.y), level * bend);
        return {along, beside, run, fullness, extent};
    }
};

#endif
