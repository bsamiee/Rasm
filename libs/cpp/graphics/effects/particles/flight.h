#pragma once

#ifdef __METAL_VERSION__
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/primitives.h"

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Vector>
struct Particle_motion {
    Vector position;
    Vector velocity;

    auto after(const float interval, const Vector acceleration, const float drag, const Vector air = Vector(0.0F)) const -> Particle_motion {
        constexpr float shallowest = 0.05F;
        const float depth = interval > 0.0F ? drag * interval : 0.0F;
        const float decay = metal::exp(-depth);
        const float mean = exprel(-depth, decay);
        const float series = metal::fma(depth, metal::fma(depth, metal::fma(depth, -1.0F / 120.0F, 1.0F / 24.0F), -1.0F / 6.0F), 0.5F);
        const float carried = depth < shallowest ? depth * series : 1.0F - mean;
        const float fallen = depth < shallowest ? series : carried / depth;
        const Vector impulse = acceleration * interval;
        return {metal::fma(velocity * mean + air * carried + impulse * fallen, interval, position), velocity * decay + air * -expm1(-depth, decay) + impulse * mean};
    }
};

#endif
