#include "fire.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/light/media.h"
#include "graphics/shading/numerics/special_functions.h"
#include "matter.hpp"

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void effect_fire_glow(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant Volume_fire* fires [[buffer(0)]]) {
    constexpr metal_spectral_quadrature visible{.shortest = 0.38F, .longest = 0.78F, .count = 200U, .offset = 0.5F, .averaging = 0.0F};
    constexpr float finest = (visible.longest - visible.shortest) / float(visible.count);
    constexpr float opaque = 100.0F;
    const uint2 index = grid_position();
    const Volume_fire held = fires[index.y / effect_fire_rows];
    const float step = held.fire.hottest / float(effect_fire_temperatures - 1);
    const auto absorbed = [&](const Wavelengths at) -> float4 {
        const metal_medium_smoke smoke = held.medium.smoke;
        const float taken = 1.0F - shading::channel_mean(float3(smoke.albedo));
        return held.medium.code == metal_medium_code_smoke ? taken * smoke.extinction * metal::powr(photopic_wavelength / at.length, float4(smoke.exponent))
                                                           : float4(shading::channel_mean(shading::medium_of(held.medium).absorption));
    };
    const auto reacting = [&](const Wavelengths at) {
        return shading::isotropic_phase * unrolled<0, int(effect_fire_most_bands)>(float4(0.0F), [&](const int band, const float4 sum) {
            const effect_fire_band own = held.fire.bands[band];
            const float width = metal::max(own.spread, finest);
            return sum + own.energy / width * normal_density((at.length - own.center) / width);
        });
    };
    const auto radiating = [&](const uint at) { return metal_thermal_emitter{.temperature = step * float(at), .optical_depth = opaque, .absorption_exponent = 0.0F}; };
    const auto sooty = [&](const uint at) { return observed(visible, radiating(at), absorbed).light(); };
    const auto lit = [&]() -> float3 {
        switch (effect_fire_row(index.y % effect_fire_rows)) {
        case effect_fire_row_soot:
            return held.fire.brightness * sooty(index.x);
        case effect_fire_row_gathered:
            return held.fire.brightness * step
                   * fold(Steps<effect_fire_temperatures>(index.x), float3(0.0F), [&](const uint below, const float3 sum) { return sum + (below + 1U == index.x ? 0.5F : 1.0F) * sooty(below + 1U); });
        case effect_fire_row_blackbody:
            return observed(visible, radiating(index.x)).light();
        case effect_fire_row_reaction:
        case effect_fire_rows:
            return held.fire.brightness * observed(visible, reacting).light();
        }
    };
    output.write(float4(lit(), 1.0F), index);
}

[[kernel]] void effect_flame_drawn(metal::texture2d<float, metal::access::write> output [[texture(0)]], constant effect_flame_picture& picture [[buffer(0)]]) {
    const uint2 position = grid_position();
    output.write(flame_drawn(float4(0.0F), shading::sample_position(position), picture, picture.glow), position);
}
