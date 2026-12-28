#pragma once

#include "graphics/shading/camera.h"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/fields/paths.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#ifdef __METAL_VERSION__
#include "graphics/shading/fields/noise.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_aurora_curtain_limit = 16, effect_aurora_sample_limit = 512, effect_aurora_reading_limit = 8, effect_aurora_lowest = 80000, effect_aurora_highest = 600000 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct SUBJECT(light) effect_aurora_electrons {
    float flux PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, __FLT_MAX__, "Energy they bring down, which sets the light") USUAL(0.001F, 0.1F);
    float energy PARAMETER(
        parameter_unit_one, 0.1F, 100.0F, "Energy of one of them in keV, which sets how deep they reach. 1 ends the curtain at 137 km, 5 at 107 km and 20 at 94 km, where its hem turns violet")
        USUAL(0.1F, 20.0F);
} effect_aurora_electrons;

typedef struct SUBJECT(motion) effect_aurora_sway {
    float depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "How far the curtain sways, over the distance from one fold to the next") USUAL(0.0F, 0.5F);
    float length PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Distance from one fold to the next") USUAL(2000.0F, 300000.0F);
    float life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which the folds pass from one shape to another, 0 to hold them still") USUAL(1.0F, 300.0F);
} effect_aurora_sway;

typedef struct SUBJECT(form) effect_aurora_curtains {
    float thickness PARAMETER(parameter_unit_meter, 1.0F, 1.0e+6F, "Thickness of a curtain at half its light wherever its way states no width") USUAL(100.0F, 5000.0F);
    uint32_t count PARAMETER(parameter_unit_one, 1, effect_aurora_curtain_limit, "Curtains side by side along the way") USUAL(1, 5);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, __FLT_MAX__, "Distance from one of them to the next") USUAL(5000.0F, 50000.0F);
    effect_aurora_electrons fast MEANING("Electrons that reach deep and glow green");
    effect_aurora_electrons slow MEANING("Electrons that stop high up and glow red");
    effect_aurora_sway folds MEANING("Wide folds");
    effect_aurora_sway curls MEANING("Narrow curls along the folds");
    float ray_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the gaps between rays lose") USUAL(0.0F, 0.9F);
    float ray_length PARAMETER(parameter_unit_meter, 1.0F, __FLT_MAX__, "Distance from one ray to the next along the curtain") USUAL(300.0F, 5000.0F);
    float ray_speed PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Speed at which the rays run along it") USUAL(-10000.0F, 10000.0F);
} effect_aurora_curtains;

typedef struct effect_aurora_drawing {
    shading_camera_view view;
    effect_aurora_curtains curtains;
    packed_float4 light MEANING("Value of the picture at 0.45, 0.51, 0.57 and 0.63 um for each megarayleigh of green, of red and of nitrogen")[3];
    packed_float4 area;
    packed_float3 phases MEANING("Shapes the folds and the curls have passed through, and the distances the rays have run");
    packed_float2 lean MEANING("Meters the lines of the magnetic field move along x and z for each meter they rise");
    float radius;
    uint32_t samples;
    metal_seed_parameters seed;
    shading_color_encoding source;
    shading_color_encoding destination;
} effect_aurora_drawing;

static_assert(sizeof(effect_aurora_curtains) == 64U && alignof(effect_aurora_curtains) == 4U && __builtin_offsetof(effect_aurora_curtains, folds) == 28U);
static_assert(sizeof(effect_aurora_drawing) == 336U && alignof(effect_aurora_drawing) == 4U && __builtin_offsetof(effect_aurora_drawing, light) == 224U);

#ifndef __METAL_VERSION__

typedef struct SUBJECT(light) effect_aurora {
    const field_waypoint* _Nullable way
        MEANING("Places a curtain hangs over, in meters along x and z of the scene, as seen from above. The pressure is the share of the light there. Several ways hang "
                "several curtains, and none leaves it to the painted current");
    uint32_t way_count;
    effect_aurora_curtains curtains;
    packed_float3 green TINT("Factor on the green light of oxygen, brightest from 100 to 150 km");
    packed_float3 red TINT("Factor on the red light of oxygen, above 200 km");
    packed_float3 nitrogen TINT("Factor on the violet and pink light of nitrogen");
    double seconds MEANING("Time of the picture");
    metal_seed_parameters seed;
    packed_float3 axis MEANING("Direction up along the lines of the magnetic field, which the rays follow. All 0 for straight up. 12° off it where aurora is common");
    packed_float4 area MEANING("Middle of the painted current along x and z, then half its size along each, in meters");
    float radius PARAMETER(parameter_unit_meter, 1.0e+5F, 1.0e+9F, "Distance from the middle of the planet to its ground. 6.36e6 on Earth");
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes. A bright curtain gives 0.02") USUAL(1.0F, 100.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 8, effect_aurora_sample_limit, "Most steps along a ray. Clear sky takes few of them") USUAL(48, 192);
    uint32_t resolution PARAMETER(parameter_unit_one, 256, 8192, "Texels along each side of the map of the sky the curtains are held in. 2048 holds 0.08° in every direction") USUAL(512, 4096);
    shading_camera_view view MEANING("Camera with y up");
    shading_color_encoding source MEANING("How the picture is stored");
    shading_color_encoding destination MEANING("How the result is stored");
} effect_aurora;

typedef enum __attribute__((enum_extensibility(closed))) effect_aurora_role : uint32_t {
    effect_aurora_role_scene MEANING("Picture the light is added to, none for the light alone"),
    effect_aurora_role_depth MEANING("Depth of the scene. Only what lies behind everything shows the curtains"),
    effect_aurora_role_current MEANING("Share of the electrons over the area, in red, which a brush or a field fills"),
    effect_aurora_role_energy MEANING("Share of their energy over the area, in red"),
    effect_aurora_role_heights MEANING("Light below a height for each energy: green, red and nitrogen in kilorayleighs for each mW/m2"),
    effect_aurora_role_footprint
    MEANING("The curtains 100 km up as the eye sees them there, every texel an equal part of the sky: share of the electrons, share of their energy, kilometers to the nearest one, and its breadth in "
            "kilometers"),
    effect_aurora_role_light MEANING("Light of the curtains at 0.45, 0.51, 0.57 and 0.63 um as the exposure states, before the air takes any"),
    effect_aurora_role_picture MEANING("The picture in that light")
} effect_aurora_role;

// --- [PRESETS]

PRESET effect_aurora effect_aurora_arc = {
    .curtains =
        {.thickness = 1500.0F,
            .count = 1U,
            .spacing = 20000.0F,
            .fast = {.flux = 0.008F, .energy = 4.0F},
            .slow = {.flux = 0.002F, .energy = 0.3F},
            .folds = {.depth = 0.08F, .length = 250000.0F, .life = 300.0F},
            .curls = {.depth = 0.04F, .length = 30000.0F, .life = 60.0F},
            .ray_depth = 0.15F,
            .ray_length = 4000.0F,
            .ray_speed = 500.0F},
    .green = {1.0F, 1.0F, 1.0F},
    .red = {1.0F, 1.0F, 1.0F},
    .nitrogen = {1.0F, 1.0F, 1.0F},
    .radius = 6.36e+6F,
    .exposure = 30.0F,
    .samples = 96U,
    .resolution = 1024U
};

PRESET effect_aurora effect_aurora_curtain = {
    .curtains =
        {.thickness = 600.0F,
            .count = 2U,
            .spacing = 25000.0F,
            .fast = {.flux = 0.04F, .energy = 8.0F},
            .slow = {.flux = 0.006F, .energy = 0.25F},
            .folds = {.depth = 0.3F, .length = 90000.0F, .life = 60.0F},
            .curls = {.depth = 0.25F, .length = 12000.0F, .life = 8.0F},
            .ray_depth = 0.7F,
            .ray_length = 1200.0F,
            .ray_speed = 4000.0F},
    .green = {1.0F, 1.0F, 1.0F},
    .red = {1.0F, 1.0F, 1.0F},
    .nitrogen = {1.0F, 1.0F, 1.0F},
    .radius = 6.36e+6F,
    .exposure = 20.0F,
    .samples = 160U,
    .resolution = 2048U
};

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] size_t effect_aurora_plan(
    const effect_aurora* _Nonnull aurora, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

struct Aurora {
    static constexpr constant float reference = 1.0e+5F;
    static constexpr constant float2 energies = float2(0.1F, 100.0F);

    effect_aurora_drawing record;

    // --- [FOOTPRINT]

    struct Cell {
        float2 offset;
        float2 outward;
        float2 texel;

        auto across(const float2 direction) const -> float {
            const float leaning = metal::dot(direction, outward);
            return metal::length(texel * float2(metal::sqrt(metal::saturate(1.0F - leaning * leaning)), leaning));
        }
    };

    static auto footprint_uv(const float2 offset) -> float2 {
        const float away = metal::length(float3(offset, reference));
        return 0.5F + 0.5F * offset / metal::sqrt(away * (away + reference));
    }

    static auto cell_at(const float2 uv, const float side) -> Cell {
        const float2 place = 2.0F * uv - 1.0F;
        const float sunk = metal::min(metal::length_squared(place), 1.0F - 2.0F / side);
        const float level = 1.0F - sunk;
        const float root = metal::sqrt(2.0F - sunk);
        const float2 steps(root / level, root / level + sunk * (3.0F - sunk) / (root * level * level));
        return {reference * steps.x * place, safe_normalize(place), 2.0F * reference / side * steps};
    }

    auto swayed(const float2 point, const effect_aurora_sway sway, const float phase, const float texel, const uint field) const -> float2 {
        const float4 noise = perlin_noise<float4>(float3(point / sway.length, phase), field);
        return point + sway.depth * sway.length * frequency_clamp(2.0F * texel / sway.length) * float2(-noise.y, noise.x);
    }

    auto hung(const float2 point, const Cell cell, const Path_tree way) const -> float4 {
        constexpr float half_light = 1.17741F;
        constexpr float dark = 3.5F;
        const effect_aurora_curtains curtains = record.curtains;
        const float3 phases(record.phases);
        const uint field = seeded(record.seed);
        const float texel = metal::sqrt(cell.texel.x * cell.texel.y);
        const float2 folded = swayed(point, curtains.folds, phases.x, texel, branch(field, 0U));
        const float2 sheet = swayed(folded, curtains.curls, phases.y, texel, branch(field, 1U));
        const float3 asked(sheet.x, 0.0F, sheet.y);
        const field_nearest found = way.answer(asked, way.nearest(asked, Path_search{}, Path_place::beyond(INFINITY)));
        const float2 heading = float3(found.heading).xz;
        const float length = way.extents()[found.source].length;
        const bool ends = found.along <= 0.0F || found.along >= length * (1.0F - 0x1p-20F);
        const float past = ends ? found.distance * metal::dot(float3(found.direction).xz, heading) : 0.0F;
        const float beside = metal::copysign(metal::sqrt(metal::max(found.distance * found.distance - past * past, 0.0F)), found.distance);
        const float thin = found.width / half_light;
        const float breadth = metal::length(float2(thin, 0.5F * cell.across(float2(-heading.y, heading.x))));
        const float parted = frequency_clamp(2.0F * cell.across(heading) / curtains.ray_length);
        const float2 seen = fold(Steps<effect_aurora_curtain_limit>(curtains.count), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
            const float away = metal::length(float2(beside - curtains.spacing * (float(index) - 0.5F * float(curtains.count - 1U)), past));
            const float gap = 0.5F + parted * perlin_noise(float2(found.along / curtains.ray_length + phases.z, phases.y), branch(field, 2U + index));
            const float light = metal::exp(-0.5F * away * away / (breadth * breadth)) * (1.0F - curtains.ray_depth * metal::saturate(gap));
            return float2(held.x + light, metal::min(held.y, away));
        });
        const float stretched = 1.0F + 6.0F * (curtains.folds.depth + curtains.curls.depth);
        return float4(seen.x * found.pressure * thin / breadth, 1.0F, 1e-3F * metal::max(seen.y - dark * breadth, 0.0F) / stretched, 1e-3F * breadth);
    }

    // --- [HEIGHTS]

    static auto height_uv(const float energy, const float altitude) -> float2 {
        constexpr float lowest = effect_aurora_lowest;
        constexpr float highest = effect_aurora_highest;
        return metal::saturate(float2(metal::log(energy / energies.x) / metal::log(energies.y / energies.x), metal::sqrt(metal::saturate((altitude - lowest) / (highest - lowest)))));
    }

    // --- [RAY]

    struct Sight {
        float3 heading;
        float eye;
        float radius;
        float projection;

        auto passing(const float altitude) const -> float {
            const float rise = altitude - eye;
            const float outside = rise * (2.0F * radius + rise);
            const float root = metal::precise::sqrt(metal::max(projection * projection + outside, 0.0F));
            return projection >= 0.0F ? outside / (root + projection) : root - projection;
        }

        auto open() const -> bool { return projection >= 0.0F || projection * projection < eye * (2.0F * radius - eye); }

        auto altitude(const float along) const -> float {
            const float outside = along * (2.0F * projection + along);
            return eye + outside / (metal::precise::sqrt(radius * radius + outside) + radius);
        }

        auto over(const float along) const -> float2 {
            const float across = metal::length(heading.xz);
            return safe_div(heading.xz, float2(across)) * (radius * metal::precise::atan2(along * across, radius + along * heading.y));
        }
    };

    template <typename Footprint, typename Heights>
    auto light(const Ray ray, const Footprint footprint, const Heights heights) const -> float4 {
        struct Walk {
            float at;
            float3 light;
        };

        constexpr float finest = 250.0F;
        constexpr float slowest = 0x1p-20F;
        const float radius = record.radius + ray.origin.y;
        const Sight seen{ray.direction, ray.origin.y, radius, radius * ray.direction.y};
        const float2 lean(record.lean);
        const float first = metal::max(seen.passing(float(effect_aurora_lowest)), 0.0F);
        const float last = seen.passing(float(effect_aurora_highest));
        const float rate = metal::max(metal::length(ray.direction.xz) + metal::length(lean), slowest);
        const Steps<effect_aurora_sample_limit> steps(record.samples);
        const auto ground = [&](const float along) { return footprint(footprint_uv(seen.over(along) - lean * (seen.altitude(along) - reference))); };
        const auto step = [&](const uint index, const Walk held) {
            const float left = last - held.at;
            const float4 here = ground(held.at);
            const float clear = 1e+3F * here.z;
            const float even = 4U * index > 3U * steps.count ? left / float(steps.count - index) : 0.0F;
            const float half_breadth = 500.0F * here.w;
            const float run = metal::min(metal::max(metal::max(clear, half_breadth) / rate, even), left);
            const auto lit = [&] {
                const Steps<effect_aurora_reading_limit> readings(metal::max(metal::ceil(run * rate / half_breadth - 0.01F), 1.0F));
                const float4 middle = fold(readings, float4(0.0F), [&](const uint reading, const float4 sum) { return sum + ground(held.at + run * (float(reading) + 0.5F) / float(readings.count)); })
                                      / float(readings.count);
                const float2 ends(seen.altitude(held.at), seen.altitude(held.at + run));
                const float low = metal::min(ends.x, 0.5F * (ends.x + ends.y) - finest);
                const float high = metal::max(ends.y, low + 2.0F * finest);
                const auto sent = [&](const effect_aurora_electrons electrons) {
                    const float energy = metal::clamp(electrons.energy * middle.y, energies.x, energies.y);
                    return electrons.flux * (heights(height_uv(energy, high)) - heights(height_uv(energy, low)));
                };
                return (run * middle.x / (high - low)) * (sent(record.curtains.fast) + sent(record.curtains.slow));
            };
            return Walk{held.at + run, run * rate > clear ? held.light + lit() : held.light};
        };
        const auto traced = [&] {
            const float3 lines = fold(steps, Walk{first, float3(0.0F)}, step, [&](const Walk held) { return held.at < last; }).light;
            return lines.x * float4(record.light[0]) + lines.y * float4(record.light[1]) + lines.z * float4(record.light[2]);
        };
        return seen.open() ? traced() : float4(0.0F);
    }
};
#endif
