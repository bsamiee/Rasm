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

enum { effect_aurora_curtain_limit = 16, effect_aurora_sample_limit = 512, effect_aurora_lowest = 80000, effect_aurora_highest = 600000 };

// --- [TYPES] ---------------------------------------------------------------------------

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

typedef struct effect_aurora_drawing {
    shading_camera_view view;
    packed_float4 light MEANING("Value of the picture at 0.45, 0.51, 0.57 and 0.63 um for each kilorayleigh of green, of red and of nitrogen")[3];
    packed_float4 area;
    packed_float2 lean MEANING("Meters the lines of the magnetic field move along x and z for each meter they rise");
    packed_float2 flux MEANING("Energy the fast and the slow electrons bring, in mW/m2");
    packed_float2 energy MEANING("Energy of one of them, in keV");
    packed_float2 rings MEANING("Meters from the eye to the first and the last row of the footprint");
    float radius;
    uint32_t curtains;
    float spacing;
    float fold_depth;
    float fold_length;
    float fold_phase;
    float curl_depth;
    float curl_length;
    float curl_phase;
    float ray_depth;
    float ray_length;
    float ray_phase;
    uint32_t seed;
    uint32_t samples;
    uint32_t hung MEANING("1 where the field_tree of a way lies behind this record");
    shading_color_encoding source;
    shading_color_encoding destination;
} effect_aurora_drawing;

static_assert(sizeof(effect_aurora_drawing) == 324U && alignof(effect_aurora_drawing) == 4U && __builtin_offsetof(effect_aurora_drawing, radius) == 256U);

#ifndef __METAL_VERSION__

typedef struct effect_aurora {
    const field_waypoint* _Nullable way MEANING(
        "Places a curtain hangs over, in meters along x and z of the scene, as seen from above. The pressure is the share of the light there. Several ways hang "
        "several curtains, and none leaves it to the painted current");
    uint32_t way_count;
    float thickness PARAMETER(parameter_unit_meter, 1.0F, 1.0e+6F, "Thickness of a curtain at half its light wherever its way states no width") USUAL(100.0F, 5000.0F);
    uint32_t curtains PARAMETER(parameter_unit_one, 1, effect_aurora_curtain_limit, "Curtains side by side along the way") USUAL(1, 5);
    float spacing PARAMETER(parameter_unit_meter, 0.0F, 1.0e+6F, "Distance from one of them to the next") USUAL(5000.0F, 50000.0F);

    float flux PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, 10.0F, "Energy the fast electrons bring down, which sets the light") USUAL(0.001F, 0.1F);
    float energy PARAMETER(
        parameter_unit_one, 0.1F, 100.0F, "Energy of one of them in keV, which sets how deep they reach. 1 ends the curtain at 137 km, 5 at 107 km and 20 at 94 km, where its hem turns violet")
        USUAL(1.0F, 20.0F);
    float slow_flux PARAMETER(parameter_unit_watt_per_square_meter, 0.0F, 10.0F, "Energy the slow electrons bring, which stop high up and glow red") USUAL(0.0F, 0.02F);
    float slow_energy PARAMETER(parameter_unit_one, 0.1F, 100.0F, "Energy of one of those in keV") USUAL(0.1F, 1.0F);
    packed_float3 green TINT("Factor on the green light of oxygen, brightest from 100 to 150 km");
    packed_float3 red TINT("Factor on the red light of oxygen, above 200 km");
    packed_float3 nitrogen TINT("Factor on the violet and pink light of nitrogen");

    float fold_depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sway of the wide folds over their length") USUAL(0.0F, 0.5F);
    float fold_length PARAMETER(parameter_unit_meter, 1.0F, 1.0e+7F, "Distance from one wide fold to the next") USUAL(20000.0F, 300000.0F);
    float fold_life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which they pass from one shape to another, 0 to hold them still") USUAL(10.0F, 300.0F);
    float curl_depth PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Sway of the narrow curls over their length") USUAL(0.0F, 0.5F);
    float curl_length PARAMETER(parameter_unit_meter, 1.0F, 1.0e+7F, "Distance from one curl to the next") USUAL(2000.0F, 20000.0F);
    float curl_life PARAMETER(parameter_unit_second, 0.0F, INFINITY, "Time in which they pass from one shape to another, 0 to hold them still") USUAL(1.0F, 60.0F);
    float ray_depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light the gaps between rays lose") USUAL(0.0F, 0.9F);
    float ray_length PARAMETER(parameter_unit_meter, 1.0F, 1.0e+6F, "Distance from one ray to the next along the curtain") USUAL(300.0F, 5000.0F);
    float ray_speed PARAMETER(parameter_unit_meter_per_second, -INFINITY, INFINITY, "Speed at which the rays run along it") USUAL(-10000.0F, 10000.0F);
    double seconds MEANING("Time of the picture");
    metal_seed_parameters seed;

    packed_float3 axis MEANING("Direction up along the lines of the magnetic field, which the rays follow. All 0 for straight up. 12° off it where aurora is common");
    packed_float4 area MEANING("Middle of the painted current along x and z, then half its size along each, in meters");
    float radius PARAMETER(parameter_unit_meter, 1.0e+5F, 1.0e+9F, "Distance from the middle of the planet to its ground. 6.36e6 on Earth");
    float exposure PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Value of the picture that one candela a square meter takes. A bright curtain gives 0.02") USUAL(1.0F, 100.0F);
    uint32_t samples PARAMETER(parameter_unit_one, 8, effect_aurora_sample_limit, "Most steps along a ray. Clear sky takes few of them") USUAL(48, 192);
    uint32_t columns PARAMETER(parameter_unit_one, 256, 8192, "Directions around the eye the curtains are held in") USUAL(1024, 4096);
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
    effect_aurora_role_footprint MEANING("The curtains from above around the eye: share of the electrons, share of their energy, kilometers to the nearest one, and its breadth in kilometers"),
    effect_aurora_role_light MEANING("Light of the curtains at 0.45, 0.51, 0.57 and 0.63 um as the exposure states, before the air takes any"),
    effect_aurora_role_picture MEANING("The picture in that light")
} effect_aurora_role;

// --- [PRESETS]

PRESET effect_aurora effect_aurora_arc = {
    .thickness = 1500.0F,
    .curtains = 1U,
    .spacing = 20000.0F,
    .flux = 0.008F,
    .energy = 4.0F,
    .slow_flux = 0.002F,
    .slow_energy = 0.3F,
    .green = {1.0F, 1.0F, 1.0F},
    .red = {1.0F, 1.0F, 1.0F},
    .nitrogen = {1.0F, 1.0F, 1.0F},
    .fold_depth = 0.08F,
    .fold_length = 250000.0F,
    .fold_life = 300.0F,
    .curl_depth = 0.04F,
    .curl_length = 30000.0F,
    .curl_life = 60.0F,
    .ray_depth = 0.15F,
    .ray_length = 4000.0F,
    .ray_speed = 500.0F,
    .radius = 6.36e+6F,
    .exposure = 30.0F,
    .samples = 96U,
    .columns = 2048U
};

PRESET effect_aurora effect_aurora_curtain = {
    .thickness = 600.0F,
    .curtains = 2U,
    .spacing = 25000.0F,
    .flux = 0.04F,
    .energy = 8.0F,
    .slow_flux = 0.006F,
    .slow_energy = 0.25F,
    .green = {1.0F, 1.0F, 1.0F},
    .red = {1.0F, 1.0F, 1.0F},
    .nitrogen = {1.0F, 1.0F, 1.0F},
    .fold_depth = 0.3F,
    .fold_length = 90000.0F,
    .fold_life = 60.0F,
    .curl_depth = 0.25F,
    .curl_length = 12000.0F,
    .curl_life = 8.0F,
    .ray_depth = 0.7F,
    .ray_length = 1200.0F,
    .ray_speed = 4000.0F,
    .radius = 6.36e+6F,
    .exposure = 20.0F,
    .samples = 160U,
    .columns = 4096U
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

    auto ring(const float2 uv) const -> float2 {
        const float2 rings(record.rings);
        const float turn = math_tau * uv.x;
        return rings.x * metal::exp(uv.y * metal::log(rings.y / rings.x)) * float2(metal::sin(turn), metal::cos(turn));
    }

    auto footprint_uv(const float2 offset) const -> float2 {
        const float2 rings(record.rings);
        return float2(metal::precise::atan2(offset.x, offset.y) / math_tau, metal::log(metal::max(metal::length(offset), rings.x) / rings.x) / metal::log(rings.y / rings.x));
    }

    auto bent(const float2 point, const float texel) const -> float2 {
        const auto swayed = [&](const float2 from, const float depth, const float length, const float phase, const uint stream) {
            const float4 noise = gradient_noise<float4>(float3(from / length, phase), branch(record.seed, stream));
            return from + depth * length * frequency_clamp(2.0F * texel / length) * float2(-noise.y, noise.x);
        };
        return swayed(swayed(point, record.fold_depth, record.fold_length, record.fold_phase, 0U), record.curl_depth, record.curl_length, record.curl_phase, 1U);
    }

    auto hung(const float2 point, const float texel, const Path_tree way) const -> float4 {
        constexpr float half_light = 1.17741F;
        constexpr float dark = 3.5F;
        const float2 sheet = bent(point, texel);
        const float3 asked(sheet.x, 0.0F, sheet.y);
        const field_nearest found = way.answer(asked, way.nearest(asked, Path_search{}, Path_place::beyond(INFINITY)));
        const float thin = found.width / half_light;
        const float breadth = metal::length(float2(thin, 0.5F * texel));
        const float rayed = record.ray_depth * frequency_clamp(2.0F * texel / record.ray_length);
        const float2 seen = fold(Steps<effect_aurora_curtain_limit>(record.curtains), float2(0.0F, INFINITY), [&](const uint index, const float2 held) {
            const float across = metal::abs(found.distance - record.spacing * (float(index) - 0.5F * float(record.curtains - 1U)));
            const float gap = 0.5F + gradient_noise(float2(found.along / record.ray_length + record.ray_phase, record.curl_phase), branch(record.seed, 2U + index));
            const float light = metal::exp(-0.5F * across * across / (breadth * breadth)) * (1.0F - rayed * metal::saturate(gap));
            return float2(held.x + light, metal::min(held.y, across));
        });
        const float stretched = 1.0F + 6.0F * (record.fold_depth + record.curl_depth);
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

    auto sight(const Ray ray) const -> Sight {
        const float radius = record.radius + ray.origin.y;
        return {ray.direction, ray.origin.y, radius, radius * ray.direction.y};
    }

    template <typename Footprint, typename Heights>
    auto light(const Ray ray, const Footprint footprint, const Heights heights) const -> float4 {
        struct Walk {
            float at;
            float3 light;
        };

        const Sight seen = sight(ray);
        const float2 lean(record.lean);
        const float first = seen.passing(float(effect_aurora_lowest));
        const float last = seen.passing(float(effect_aurora_highest));
        const float rate = metal::length(ray.direction.xz) + metal::length(lean);
        const Steps<effect_aurora_sample_limit> steps(record.samples);
        const auto ground = [&](const float along) { return footprint(footprint_uv(seen.over(along) - lean * (seen.altitude(along) - reference))); };
        const auto emitted = [&](const float energy, const float low, const float high) { return (heights(height_uv(energy, high)) - heights(height_uv(energy, low))) / (high - low); };
        const auto step = [&](const uint index, const Walk held) {
            constexpr float finest = 250.0F;
            const float left = last - held.at;
            const float4 here = ground(held.at);
            const float clear = 1e+3F * here.z;
            const float even = 4U * index > 3U * steps.count ? left / float(steps.count - index) : 0.0F;
            const float run = metal::min(metal::max(metal::max(clear, 500.0F * here.w) / rate, even), left);
            const auto lit = [&] {
                const float4 middle = ground(held.at + 0.5F * run);
                const float2 ends(seen.altitude(held.at), seen.altitude(held.at + run));
                const float low = metal::min(ends.x, 0.5F * (ends.x + ends.y) - finest);
                const float high = metal::max(ends.y, low + 2.0F * finest);
                const float2 energy = metal::clamp(float2(record.energy) * middle.y, energies.x, energies.y);
                return (run * middle.x) * (record.flux.x * emitted(energy.x, low, high) + record.flux.y * emitted(energy.y, low, high));
            };
            return Walk{held.at + run, run * rate > clear ? held.light + lit() : held.light};
        };
        const auto traced = [&] {
            const float3 lines = fold(steps, Walk{first, float3(0.0F)}, step, [&](const Walk held) { return held.at < last; }).light;
            return lines.x * float4(record.light[0]) + lines.y * float4(record.light[1]) + lines.z * float4(record.light[2]);
        };
        return seen.open() && rate > 0.0F ? traced() : float4(0.0F);
    }
};
#endif
