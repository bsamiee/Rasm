#pragma once

#include "creases.h"
#include "graphics/materials/structure/fractures.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct material_marking_pattern {
    material_fracture_network lines MEANING("Lines the marking follows");
    float band PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Total width the marking extends beyond both sides of a line opening, 0 for no lines");
    packed_float2 patch PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between patches along the body and across it, 0 for none") USUAL(0.01F, 0.6F);
    float irregularity PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of a patch from its place, over the distance to the next, rosettes of a cat below 0.5 and the coat of a cow at 1");
    float raggedness PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Departure of its outline, over its radius") USUAL(0.05F, 0.6F);
    float stripe PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance from stripe to stripe, 0 for none") USUAL(0.01F, 0.15F);
    float turn PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction of the stripes, from straight across the body");
    float share PARAMETER(parameter_unit_one, 0.0F, 0.95F, "Share of the skin patches or stripes take");
    float border PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the marking around another middle, along both sides of a line as well, 0 for one filled through") USUAL(0.0F, 0.02F);
    float breaking PARAMETER(parameter_unit_one, 0.0F, 1.0F, "How far a stripe or a ring breaks up, running on at 0 and in spots at 1");
    float rim_width PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Width of the rim beside the marking");
    float scatter PARAMETER(parameter_unit_meter, 0.0F, 1.0F, "Standard deviation of every border from one scale or hair to the next");
    uint32_t seed MEANING("Draw of the patches and stripes");
#ifdef __METAL_VERSION__
    auto drawn() const -> bool { return band > 0.0F || share * metal::max(stripe, metal::min(patch.x, patch.y)) > 0.0F; }

    auto shares(const Surface_location root, const float footprint, const float own) const -> struct Marking_shares;
#endif
} material_marking_pattern;

typedef struct material_marking {
    material_marking_pattern pattern;
    packed_float3 color COLOR("Color of the marked scales, linear Rec.709");
    float strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of the marking");
    packed_float3 rim COLOR("Color of the ones beside them, linear Rec.709");
    float rim_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that rim");
    packed_float3 middle COLOR("Color inside a ring, linear Rec.709");
    float middle_strength PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Strength of that color, 0 for the skin's own");
#ifdef __METAL_VERSION__
    auto over(const float3 bare, const Surface_location root, const float footprint, const float own) const -> float3;
#endif
} material_marking;

#ifdef __METAL_VERSION__

struct Marking_shares {
    float marked = 0.0F;
    float beside = 0.0F;
    float within = 0.0F;

    friend auto operator+(const Marking_shares a, const Marking_shares b) -> Marking_shares {
        const float marked = metal::max(a.marked, b.marked);
        const float within = metal::max(a.within, b.within) * (1.0F - marked);
        return {marked, metal::max(a.beside, b.beside) * (1.0F - marked - within), within};
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto material_marking_pattern::shares(const Surface_location root, const float footprint, const float own) const -> Marking_shares {
    const float2 pitch(patch);
    const float narrow = metal::min(pitch.x, pitch.y);
    const float2 radius = pitch * metal::sqrt(-metal::log(1.0F - share) * M_1_PI_F);
    const auto classed = [&](const float depth, const float softness, const float width) -> Marking_shares {
        const float inside = depth - scatter * normal_quantile(own);
        const auto beyond = [&](const float level) { return softness > 0.0F ? normal_survival((level - inside) / softness) : float(inside > level); };
        const float whole = beyond(0.0F);
        const float within = border > 0.0F ? beyond(width) : 0.0F;
        return {whole - within, rim_width > 0.0F ? beyond(-rim_width) - whole : 0.0F, within};
    };
    const auto lined = [&]() -> Marking_shares {
        const Fracture_frame frame = crease_frame(lines, root, 1.0F, footprint);
        const auto nearest = [&](const Fracture_approach near, const auto resolved, const float rounding, const Crease_boundary& edge) {
            const auto outlined = [&] {
                const Fracture found = resolved();
                return edge.joined(found, crease_reach(lines, frame, found) - frame.measured(found), rounding).boundary;
            };
            return near.open.value > 0.5F * frame.gathered.value ? outlined() : edge;
        };
        const Marking_shares found = classed(fractures(lines, frame, Crease_boundary{}, nearest).state.edge.value + 0.5F * band, 0.0F, border);
        return {found.marked * frame.gathered.value, found.beside * frame.gathered.value, found.within * frame.gathered.value};
    };
    const auto patched = [&]() -> Marking_shares {
        const float smallest = metal::min(radius.x, radius.y);
        const float seen = frequency_clamp(footprint / narrow);
        const float hollow = border > 0.0F ? metal::max(1.0F - border / smallest, 0.0F) : 0.0F;
        const auto near = [&]() -> Marking_shares {
            const auto lattice = lattice_at(root.point.xy / pitch);
            const float4 strayed = wander<4U>(root.point, narrow, brownian, 1.0F, footprint, branch(seed, 1U)).standard();
            const float depth = neighborhood<2>(-FLT_MAX, [&](const float deepest, const int2 corner) {
                const float4 draw = unit_draws(lattice.neighbor(corner), branch(seed, 2U));
                const float2 away = (lattice.local - float2(corner) - 0.5F - irregularity * (draw.xy - 0.5F)) * pitch;
                const float size = 0.75F + 0.5F * draw.z;
                return metal::max(deepest, (size * (1.0F + 0.5F * raggedness * strayed.x) - metal::length(away / radius)) * smallest);
            });
            return classed(depth, 0.0F, border * metal::max(1.0F + breaking * strayed.y, 0.0F));
        };
        const Marking_shares held = seen > 0.0F ? near() : Marking_shares{};
        const float inner = share * hollow * hollow;
        return {metal::mix(share - inner, held.marked, seen), held.beside * seen, metal::mix(inner, held.within, seen)};
    };
    const auto striped = [&]() -> Marking_shares {
        constexpr float repeats = 2.0F;
        const float scale = 1.0F / (repeats * stripe);
        const Wavelets<Steady_heading, 3U> waves{.frequency = repeats, .spread = breaking, .impulses = 3U, .heading = {turn}};
        const Dual<2> level = gabor_noise(waves, branch(seed, 3U))(root.point.xy * scale, footprint * scale) * (1.0F / noise_deviation);
        const float wave = math_tau * repeats;
        const float run = repeats * stripe * metal::rsqrt(metal::length_squared(level.slope) + wave * wave * (level.value * level.value + level.variance) + FLT_MIN);
        return classed((level.value + normal_quantile(share)) * run, metal::sqrt(level.variance) * run, border);
    };
    return (band > 0.0F ? lined() : Marking_shares{}) + (share * narrow > 0.0F ? patched() : Marking_shares{}) + (share * stripe > 0.0F ? striped() : Marking_shares{});
}

inline auto material_marking::over(const float3 bare, const Surface_location root, const float footprint, const float own) const -> float3 {
    const auto painted = [&] {
        const Marking_shares held = pattern.shares(root, footprint, own);
        const float3 hollowed = metal::mix(bare, float3(middle), held.within * middle_strength);
        return metal::mix(metal::mix(hollowed, float3(rim), held.beside * rim_strength), float3(color), held.marked * strength);
    };
    return pattern.drawn() ? painted() : bare;
}

#endif
