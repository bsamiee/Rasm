#pragma once

#include "data/parameters/parameter.h"
#include "graphics/materials/stage.h"
#include "graphics/shading/primitives.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/fields/field.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/fields/repeats.h"
#include "graphics/shading/numerics/dual.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/hash.h"
#include "graphics/shading/surfaces/location.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { material_track_lanes = 128 };

// --- [TYPES] ---------------------------------------------------------------------------

typedef struct SUBJECT(pattern) material_lanes {
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between ways a wheel or a walker could take, 0 for ground nobody crossed") USUAL(0.03F, 4.0F) PER_SURFACE;
    float share PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of those ways that were taken");
    float gauge PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Distance between the two wheels of an axle or the two feet of a walk, 0 for a single line") USUAL(0.0F, 1.9F);
    float wander PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Standard deviation of a way from a straight line, every pass taking its own where the ways do not bend") USUAL(0.0F, 0.3F);
    float reach PARAMETER(parameter_unit_meter, 0.0F, 100.0F, "Distance between its bends") USUAL(1.0F, 10.0F) PER_SURFACE;
    float direction PARAMETER(parameter_unit_radian, -3.1416F, 3.1416F, "Direction walked or driven in") PER_SURFACE;
    uint32_t seed SEED("Draw of the ways");
#ifdef __METAL_VERSION__
    auto visibility(const Dual<2>& pixel, const float feature, const float span) const -> Dual<2> {
        return frequency_clamp(max(pixel / feature, (1.0F + (span + pixel) / spacing) / float(material_track_lanes)));
    }

    auto placed(const Surface_location at, const float step, const Pattern_period period) const -> struct Lane_place;

    template <typename State, typename Step>
    auto followed(const struct Lane_place& place, const float margin, const State start, const Step step) const -> State;

    auto passing(const Surface_location& at, const float width, const Pattern_period period) const -> Dual<2>;
#endif
} material_lanes;

typedef struct ROLE(field, 1.0F) SUBJECT(pattern) material_wheel_paths {
    material_lanes lanes;
    float width PARAMETER(parameter_unit_meter, 0.0F, 10.0F, "Breadth of a wheel") USUAL(0.15F, 0.7F);
    uint32_t surface SURFACE("Surface they run over, whose tile they come round with");
#ifdef __METAL_VERSION__
    template <typename Read>
    auto operator()(const Field_site& at, const Read read) const -> Field_sample {
        return lanes.passing(at.location(), width, read.surface(surface).period);
    }
#endif
} material_wheel_paths;

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Lane_place {
    Dual<2> across MEANING("Meters to the right of the first way");
    Dual<2> along;
    Dual<2> pixel;
    Repeating_lattice lattice;
    float stray;
};

struct Track_lane {
    Dual<2> across MEANING("Meters to the right of the middle of the way");
    float4 draw;
    int index;
    uint name;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::always_inline]] inline auto material_lanes::placed(const Surface_location at, const float step, const Pattern_period period) const -> Lane_place {
    return by_reference([&]() __attribute__((always_inline)) -> Lane_place {
        const float2 ahead = bearing(direction);
        const Repeating_lattice lattice = repeating(metal::float2x2(ahead * step, float2(-ahead.y, ahead.x) * spacing), period);
        const metal::float2x2 rates = metal::transpose(lattice.inverse);
        const float stray = metal::min(metal::sqrt(reach > 0.0F ? 6.0F : 12.0F) * wander, spacing);
        const float sway = metal::sqrt(metal::max(wander * wander - stray * stray / 12.0F, 0.0F));
        const Dual<2> beside = plane_axis(at, rates[1] * spacing);
        const Dual<2> across = sway * reach > 0.0F ? beside + undulation(at, float3(reach), branch(seed, 2U)) * sway : beside;
        return {across, plane_axis(at, rates[0] * step), across.resolved_span(), lattice, stray};
    });
}

template <typename State, typename Step>
[[gnu::always_inline]] inline auto material_lanes::followed(const Lane_place& place, const float margin, const State start, const Step step) const -> State {
    return by_reference([&]() __attribute__((always_inline)) -> State {
        const float span = margin + 0.5F * (place.stray + gauge + place.pixel.value);
        const float first = metal::ceil((place.across.value - span) / spacing);
        const float count = metal::floor((place.across.value + span) / spacing) - first + 1.0F;
        const int rows = place.lattice.rows();
        return fold(Steps<material_track_lanes>(count), start, [&](const uint order, const State& held) __attribute__((always_inline)) {
            const float index = first + float(order);
            const uint4 words = hashed(int4(wrapped_index(int(index), rows), 0, 0, 0), seed);
            const float4 draw = unit_draws(words);
            return draw.z < share ? step(held, Track_lane{place.across - index * spacing - place.stray * (draw.x - 0.5F), draw, int(index), words.w}) : held;
        });
    });
}

inline auto material_lanes::passing(const Surface_location& at, const float width, const Pattern_period period) const -> Dual<2> {
    constexpr float farthest = 3.0F;
    const bool followed_on = reach > 0.0F;
    const float breadth = metal::sqrt(2.0F * ((followed_on ? 0.0F : wander * wander) + width * width / 12.0F));
    const auto trafficked = [&] {
        const Lane_place drawn = placed(at, spacing, period);
        const Lane_place place = followed_on ? drawn : with<&Lane_place::stray>(drawn, 0.0F);
        const float margin = farthest * breadth;
        const Dual<2> near = visibility(place.pixel, spacing, 2.0F * (margin + 0.5F * gauge) + place.stray);
        const auto crossed = [&](const Dual<2>& held, const Track_lane& way) {
            const Dual<2> beside = gauge > 0.0F ? abs(way.across) - 0.5F * gauge : way.across;
            return held + exp(-min(squared(beside / breadth), farthest * farthest));
        };
        const float mean = share * (gauge > 0.0F ? 2.0F : 1.0F) * breadth / (0.5F * M_2_SQRTPI_F * spacing);
        return min(followed(place, margin, Dual<2>(), crossed), 1.0F) * near + metal::min(mean, 1.0F) * (1.0F - near);
    };
    return spacing * share * breadth > 0.0F ? trafficked() : Dual<2>();
}

#endif
