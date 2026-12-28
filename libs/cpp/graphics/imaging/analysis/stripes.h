#pragma once

#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/strokes.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/textures.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { stripes_constant_stage, stripes_rounds = 2 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum Stripes_stage : uint32_t {
    stripes_stage_waves MEANING("Rows and marks per texel, from directions and tone"),
    stripes_stage_descent MEANING("Phases of one level from the level above, or the first texel of all where none is bound"),
    stripes_stage_round MEANING("Each phase moved to what its neighbors expect of it"),
    stripes_stage_finish MEANING("Adds what each corner holds, 1 where a row begins, -1 where one ends and 0.5 where the directions make a half turn, and how far ink strays there")
} Stripes_stage;

typedef struct Stripes {
    float spacing PARAMETER(parameter_unit_one, 2.0F, 256.0F, "Distance between rows in texels of the solved picture") USUAL(4.0F, 6.0F);
    float pitch PARAMETER(parameter_unit_one, 0.05F, 256.0F, "Distance between marks along a row, in spacings");
    float stagger PARAMETER(parameter_unit_one, -1.0F, 1.0F, "Shift of each row along the last, in marks");
    float angle PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction of the rows from the form, 0 along it and a quarter turn around it");
    float hand PARAMETER(parameter_unit_radian, -3.1415927F, 3.1415927F, "Direction the form is taken to have where nothing shows it");
    float following PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share in which rows turn along the form");
    packed_float2 crowding MEANING("Share of the tone rows and marks take by moving closer, 0 for an even distance and 1 along a row for dots of one size that slide");
    float middle PARAMETER(parameter_unit_one, 0.01F, 1.0F, "Darkness at which rows and marks lie at their stated distance");
    float reach PARAMETER(parameter_unit_one, 1.0F, 16.0F, "Most times that distance shrinks or grows");
    packed_float4 tone MEANING("Weights of the four lanes of the tone picture whose sum with the ground is its darkness");
    float ground MEANING("Darkness where all four are 0");
    uint32_t level MEANING("Halvings of the picture this pass solves");
} Stripes;

static_assert(sizeof(Stripes) == 64U && alignof(Stripes) == 4U);

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifdef __METAL_VERSION__

struct Stripe_wave {
    float2 across;
    float2 along;

    static auto of(const float4 stored, const float stagger) -> Stripe_wave {
        const float2 across = stored.xy;
        return {across, safe_div(stored.z, metal::length(across)) * float2(across.y, -across.x) - stagger * across};
    }

    auto facing(const Stripe_wave other) const -> float { return metal::dot(across, other.across) < 0.0F ? -1.0F : 1.0F; }

    auto rise(const float2 offset) const -> float2 { return float2(metal::dot(across, offset), metal::dot(along, offset)); }

    auto turned(const float sign) const -> Stripe_wave { return {sign * across, sign * along}; }
};

struct Solved_rows {
    Ruled_place place;
    float strayed;

    auto evened(const float width) const -> float { return metal::saturate(width - 2.0F * M_1_PI_F * metal::sinpi(width) * strayed); }
};

static inline auto stripe_beside(const float2 own, const float2 other, const float sign, const float2 rise) -> float2 {
    const float2 away = sign * other - own - rise;
    return own + rise + away - metal::rint(away);
}

static inline auto solved_rows(
    const metal::texture2d<float, metal::access::read> stripes, const metal::texture2d<float, metal::access::read> waves, const float2 uv, const float2 pixel, const float stagger) -> Solved_rows {
    struct Corner {
        float2 phases;
        Stripe_wave wave;
        float strayed;
        float2 offset;
    };

    struct Blend {
        float4 turns;
        Stripe_wave wave;
        float strayed;
    };

    const float2 extent = float2(texture_extent(stripes));
    const float2 at = uv * extent - 0.5F;
    const float2 base = metal::floor(at);
    const auto corner = [&](const float2 step) {
        const int2 cell = int2(base + step);
        const float4 held = clamped(stripes, cell);
        return Corner{held.xy, Stripe_wave::of(clamped(waves, cell), stagger), held.w, at - base - step};
    };
    const Corner nearest = corner(metal::round(at - base));
    const float2 own = nearest.phases + nearest.wave.rise(nearest.offset);
    const Blend blend = fold(Steps<4U>(), Blend{float4(0.0F), {float2(0.0F), float2(0.0F)}, 0.0F}, [&](const uint index, const Blend held) {
        const Corner other = corner(float2(uint2(index, index >> 1U) & 1U));
        const float2 shares = 1.0F - metal::abs(other.offset);
        const float share = shares.x * shares.y;
        const float sign = nearest.wave.facing(other.wave);
        const Stripe_wave wave = other.wave.turned(sign);
        const float2 away = 2.0F * (sign * other.phases + wave.rise(other.offset) - own);
        return Blend{
            held.turns + share * float4(metal::cospi(away), metal::sinpi(away)), {held.wave.across + share * wave.across, held.wave.along + share * wave.along}, held.strayed + share * other.strayed
        };
    });
    const float2 phases = own + metal::precise::atan2(blend.turns.zw, blend.turns.xy) / math_tau;
    const float2 texels = pixel * extent;
    return {{phases.yx, blend.wave.along * texels, blend.wave.across * texels}, blend.strayed};
}

#endif
