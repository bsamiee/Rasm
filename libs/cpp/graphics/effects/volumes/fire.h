#pragma once

#include "data/parameters/parameter.h"
#include "data/parameters/vectors.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/blending.h"
#include "graphics/shading/fields/field.h"
#include "graphics/shading/light/transport.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/special_functions.h"
#include "graphics/shading/textures.h"
#else
#include <stddef.h>

#include "graphics/scheduling/plan.h"
#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
extern "C" {
#endif

// --- [VALUES] --------------------------------------------------------------------------

enum { effect_fire_most_bands = 4, effect_fire_temperatures = 512, effect_flame_most_slices = 16 };

CONSTANT float effect_flame_root_swing = 0.3F;
CONSTANT float effect_flame_sheet_reach = 3.0F;
CONSTANT float effect_flame_sheet_spent = 16.0F;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FUEL]

typedef enum __attribute__((enum_extensibility(closed))) effect_fire_row : uint32_t {
    effect_fire_row_soot MEANING("Light of a kilogram of soot in a cubic meter at each temperature"),
    effect_fire_row_gathered MEANING("That light summed over every temperature below"),
    effect_fire_row_blackbody,
    effect_fire_row_reaction MEANING("Light of a kilogram of fuel burned in a second, in the first texel"),
    effect_fire_row_count
} effect_fire_row;

typedef struct SUBJECT(form) effect_fire_band {
    float center PARAMETER(parameter_unit_micrometer, 0.36F, 0.83F, "Wavelength an excited molecule or atom shines at");
    float spread PARAMETER(parameter_unit_micrometer, 0.0F, 0.1F, "Standard deviation of the band") USUAL(0.001F, 0.03F);
    float energy PARAMETER(parameter_unit_joule_per_kilogram, 0.0F, INFINITY, "Light the band gives for a kilogram of fuel burned") USUAL(0.0F, 1.0e5F);
} effect_fire_band;

typedef struct SUBJECT(form) effect_fire {
    effect_fire_band bands MEANING("Light of the burning gas itself, as CH at 0.431 um, C2 at 0.516, sodium at 0.589 and copper chloride at 0.44 give it")[effect_fire_most_bands];
    float hottest PARAMETER(parameter_unit_kelvin, 1.0F, 6000.0F, "Top of the temperatures its glow is prepared for") USUAL(1500.0F, 3500.0F);
    float brightness PARAMETER(parameter_unit_one, 0.0F, INFINITY, "Light it gives over that of a real fire") USUAL(0.0F, 4.0F);
} effect_fire;

static_assert(sizeof(effect_fire_row) == 4U && sizeof(effect_fire_band) == 12U);
static_assert(sizeof(effect_fire) == 56U && alignof(effect_fire) == 4U && __builtin_offsetof(effect_fire, hottest) == 48U);

// --- [FLAME]

typedef struct SUBJECT(form) effect_flame {
    shading_random_seed seed;
    float width PARAMETER(parameter_unit_meter, 1.0e-6F, INFINITY, "Width of the fuel at the root") USUAL(0.004F, 2.0F) SUBJECT(form);
    float height PARAMETER(parameter_unit_meter, 1.0e-6F, INFINITY, "Height at which still air has burned it") USUAL(0.02F, 6.0F) SUBJECT(form);
    float root PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height over which the flame rounds in under itself") USUAL(0.05F, 0.3F) SUBJECT(form);
    packed_float2 lean PARAMETER(parameter_unit_one, -10.0F, 10.0F, "Way to the side and toward the back for each unit of rise") USUAL(-1.0F, 1.0F) SUBJECT(form);
    float climb PARAMETER(parameter_unit_meter, -INFINITY, INFINITY, "Way the gas has risen since the start") SUBJECT(motion);
    float churn PARAMETER(parameter_unit_one, -INFINITY, INFINITY, "Turns its folds have made since the start") SUBJECT(motion);
    float fold PARAMETER(parameter_unit_meter, 1.0e-6F, INFINITY, "Width of a fold") USUAL(0.004F, 1.0F) SUBJECT(form);
    float stretch PARAMETER(parameter_unit_one, 0.1F, 10.0F, "Height of a fold over its width") USUAL(1.0F, 4.0F) SUBJECT(form);
    shading_octaves octaves SUBJECT(form);
    float turbulence PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Swing of the fuel around its mean, 0 for a still flame") USUAL(0.0F, 2.0F) SUBJECT(form);
    float sway PARAMETER(parameter_unit_one, 0.0F, 4.0F, "Widths the tip is carried to the side") USUAL(0.0F, 1.0F) SUBJECT(motion);
    float sheet PARAMETER(parameter_unit_one, 0.001F, 1.0F, "Share of the fuel burning at once, which is the thickness of the glowing sheet") USUAL(0.05F, 0.3F) SUBJECT(form);
    float soot PARAMETER(parameter_unit_kilogram_per_cubic_meter, 0.0F, INFINITY, "Soot where the sheet is densest. 0 burns blue") USUAL(0.0F, 0.02F) SUBJECT(light);
    float clear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the height over which the root burns blue before soot forms") USUAL(0.0F, 0.4F) SUBJECT(light);
    float burning PARAMETER(parameter_unit_kilogram_per_cubic_meter_second, 0.0F, INFINITY, "Fuel burned where the sheet is densest, which its bands turn to light") USUAL(0.0F, 10.0F) SUBJECT(light);
    float temperature PARAMETER(parameter_unit_kelvin, 1.0F, 6000.0F, "Heat inside the sheet") USUAL(1400.0F, 2400.0F) SUBJECT(light);
    float cooling PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of that heat the gas loses on its way to the tip") USUAL(0.0F, 0.5F) SUBJECT(light);
} effect_flame;

typedef struct SUBJECT(form) effect_flame_picture {
    shading_texture_table glow MEANING("Color of the sheet from its coolest to its hottest, which stands for the light of soot");
    packed_float3x2 frame MEANING("Pixels to meters from the root, up along the second axis");
    float extinction PARAMETER(parameter_unit_square_meter_per_kilogram, 0.0F, INFINITY, "Light one kilogram of its soot takes away") USUAL(1000.0F, 10000.0F);
    uint32_t slices PARAMETER(parameter_unit_one, 1, effect_flame_most_slices, "Slices through its depth, which the sheet crosses in between") USUAL(4, 8);
    effect_flame flame MEANING("Its heat counts from 0 to 1 along the colors, so its temperature has no part here");
    packed_float3 turn MEANING("Rotation about the root in the frame of the picture, as in field_placement");
} effect_flame_picture;

#ifndef __METAL_VERSION__

typedef enum __attribute__((enum_extensibility(closed))) effect_flame_picture_role : uint32_t {
    effect_flame_picture_role_picture MEANING("The flame over nothing, premultiplied. Its frame places a part of a larger picture"),
    effect_flame_picture_role_glow MEANING("Colors along a row, for effect_flame_picture.glow")
} effect_flame_picture_role;

#endif

static_assert(sizeof(effect_flame_picture) == 160U && alignof(effect_flame_picture) == 8U && __builtin_offsetof(effect_flame_picture, flame) == 40U);
static_assert(sizeof(effect_flame) == 104U && alignof(effect_flame) == 4U && __builtin_offsetof(effect_flame, octaves) == 48U && __builtin_offsetof(effect_flame, soot) == 84U);

static inline packed_float3 effect_flame_room(const effect_flame flame) {
    const float farthest = 1.0F + (1.0F + effect_flame_root_swing) * flame.turbulence + effect_flame_sheet_reach * flame.sheet;
    const float risen = flame.height * farthest;
    const float spread = flame.width * (PRECISE(sqrt)(farthest) + 2.0F * flame.sway * farthest);
    const packed_float3 size = {spread + 2.0F * __builtin_fabsf(flame.lean.x) * risen, risen, spread + 2.0F * __builtin_fabsf(flame.lean.y) * risen};
    return size;
}

#ifndef __METAL_VERSION__

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::nothrow]] MEANING("Pass that paints a flame. The table of its record stays empty, as its role binds it") size_t effect_flame_picture_plan(
    const effect_flame_picture* _Nonnull flame, SCHEDULING_OUTPUT);

#endif

#if defined(__cplusplus) && !defined(__METAL_VERSION__)
}
#endif

#ifdef __METAL_VERSION__

// --- [TYPES] ---------------------------------------------------------------------------

struct Fire_glow {
    shading_texture_table table;
    uint first;
    float hottest;

    auto place(const float temperature) const -> float { return metal::saturate(temperature / hottest) * float(effect_fire_temperatures - 1); }

    auto read(const float at, const effect_fire_row row) const -> float3 {
        const uint below = metal::min(uint(at), uint(effect_fire_temperatures) - 2U);
        return metal::mix(table.read(uint2(below, first + row)).rgb, table.read(uint2(below + 1U, first + row)).rgb, at - float(below));
    }

    auto soot(const float2 temperatures) const -> float3 {
        constexpr float resolved = 2.0F;
        const float2 at(place(temperatures.x), place(temperatures.y));
        const float apart = at.y - at.x;
        const auto averaged = [&] {
            const float step = hottest / float(effect_fire_temperatures - 1);
            return (read(at.y, effect_fire_row_gathered) - read(at.x, effect_fire_row_gathered)) / (apart * step);
        };
        return metal::abs(apart) > resolved ? averaged() : read(0.5F * (at.x + at.y), effect_fire_row_soot);
    }

    auto blackbody(const float temperature) const -> float3 { return read(place(temperature), effect_fire_row_blackbody); }

    auto reaction() const -> float3 { return table.read(uint2(0U, first + effect_fire_row_reaction)).rgb; }
};

struct Burning_sheet {
    float soot;
    float burning;
    float2 temperatures;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sheet_crossed(const float2 depths) -> float {
    constexpr float level = 1.0e-2F;
    const float2 passed = metal::precise::tanh(metal::clamp(depths, -effect_flame_sheet_spent, effect_flame_sheet_spent));
    const float middle = metal::precise::tanh(metal::clamp(0.5F * (depths.x + depths.y), -effect_flame_sheet_spent, effect_flame_sheet_spent));
    const float apart = depths.y - depths.x;
    return metal::abs(apart) > level ? (passed.y - passed.x) / apart : 1.0F - middle * middle;
}

[[gnu::always_inline]] static inline auto burning_sheet(const thread effect_flame& flame, const float3 from, const float3 to, const float span, const float air) -> Burning_sheet {
    const float radius = 0.5F * flame.width;
    const auto risen = [&](const float3 at) { return at.y / flame.height; };
    const auto swing = [&](const float rise) { return flame.turbulence * (effect_flame_root_swing + metal::saturate(rise)); };
    const auto carried = [&](const float rise) { return flame.sway * flame.width * metal::max(rise, 0.0F); };
    const auto aside = [&](const float3 at) { return at.xz - float2(flame.lean) * at.y; };
    const auto still = [&](const float rise) {
        const float under = flame.root > 0.0F ? metal::max(1.0F - rise / flame.root, 0.0F) : 0.0F;
        return 1.0F - rise - under * under;
    };
    const float middle = risen(0.5F * (from + to));
    const float sheet = metal::max(flame.sheet, span * (1.0F / radius + swing(middle) / flame.fold));
    const auto reaches = [&](const float3 at) {
        const float rise = risen(at);
        const float beside = metal::max(metal::length(aside(at)) - carried(rise), 0.0F) / radius;
        return still(rise) - beside * beside + swing(rise) > -effect_flame_sheet_reach * sheet;
    };
    const auto burned = [&]() __attribute__((always_inline)) {
        const uint field = seeded(flame.seed);
        const auto folds = perlin_noise(branch(field, 0U), flame.octaves);
        const uint wind = branch(field, 1U);
        const float turn = flame.churn * flame.fold;
        const auto fuel = [&](const float3 at) __attribute__((noinline)) {
            const float rise = risen(at);
            const float2 across = aside(at);
            const float height = (at.y - flame.climb) / flame.stretch;
            const float travel = carried(rise);
            const auto blown = [&] {
                const float4 point = float4(across.x, height, across.y, turn) / flame.width;
                const auto place = placed(point, span / flame.width);
                constexpr auto fitted = Lattice_kernel::over(decltype(place)::rank);
                const float retained = place.faded({0.0F, 1.0F, fitted.width, fitted.falloff}).retained.value;
                const auto lane = [&](const uint axis) { return gradient_noise(point, place.branched(axis).branched(wind).stream); };
                return retained > 0.0F ? retained * float2(lane(0U), lane(2U)) * (1.0F / noise_reach) * travel : float2(0.0F);
            };
            const float2 moved = travel != 0.0F ? across + blown() : across;
            const auto folded = [&] { return folds(float4(moved.x, height, moved.y, turn) / flame.fold, span / flame.fold).value; };
            return still(rise) - metal::length_squared(moved / radius) + (flame.turbulence != 0.0F ? swing(rise) * folded() : 0.0F);
        };
        const float2 fuels = float2(fuel(from), fuel(to)) / sheet;
        const auto level = [&](const float spread) { return 1.0F + metal::precise::tanh(metal::clamp((still(middle) + swing(middle)) / spread, -effect_flame_sheet_spent, effect_flame_sheet_spent)); };
        const float density = flame.sheet / sheet * safe_div(level(flame.sheet), level(sheet), 1.0F) * sheet_crossed(fuels);
        const float2 heat = (0.5F + 0.5F * metal::precise::tanh(fuels)) * (1.0F - flame.cooling * metal::saturate(float2(risen(from), risen(to))));
        const float sooted = flame.clear > 0.0F ? metal::smoothstep(0.0F, flame.clear, middle) : 1.0F;
        return Burning_sheet{flame.soot * sooted * density, flame.burning * density, metal::mix(float2(air), float2(flame.temperature), heat)};
    };
    return reaches(from) || reaches(to) ? burned() : Burning_sheet{0.0F, 0.0F, float2(air)};
}

template <typename Table>
[[gnu::always_inline]] inline auto flame_drawn(const float4 color, const float2 pixel, const effect_flame_picture picture, const Table glow) -> float4 {
    const metal::float3x2 frame = transform(picture.frame);
    const float2 local = frame * float3(pixel, 1.0F);
    const float span = footprint_width(frame);
    const effect_flame flame = with<&effect_flame::temperature>(picture.flame, 1.0F);
    const uint count = metal::clamp(picture.slices, 1U, uint(effect_flame_most_slices));
    const float rise = metal::saturate(local.y / flame.height);
    const float reach =
        flame.width * (0.5F * metal::sqrt(1.0F + (effect_flame_root_swing + rise) * flame.turbulence + effect_flame_sheet_reach * flame.sheet) + flame.sway * metal::max(local.y / flame.height, 0.0F));
    const float4 turn = attitude_of(float3(picture.turn));
    const float4 back(-turn.xyz, turn.w);
    const float3 direction = rotated(back, float3(0.0F, 0.0F, -1.0F));
    const float3 size(effect_flame_room(flame));
    const float3 start = rotated(back, float3(local, metal::length(size)));
    const float3 low = size * float3(-0.5F, 0.0F, -0.5F);
    const bool turned = metal::any(float3(picture.turn) != 0.0F);
    const auto hit = graphics::shading::box_interval(start, direction, low, low + size);
    const float3 front = turned ? start + direction * hit.first : float3(local, reach);
    const float thickness = (turned ? hit.length() : 2.0F * reach) / float(count);
    const Steps<effect_flame_most_slices> slices(thickness > 0.0F ? count : 0U);
    const float4 passed = fold(slices, float4(0.0F, 0.0F, 0.0F, 1.0F), [&](const uint slice, const float4 held) {
        const float3 from = front + direction * (thickness * float(slice));
        const Burning_sheet sheet = burning_sheet(flame, from, from + direction * thickness, span, 0.0F);
        const float kept = metal::exp(-picture.extinction * sheet.soot * thickness);
        const float heat = metal::saturate(0.5F * (sheet.temperatures.x + sheet.temperatures.y));
        return float4(held.rgb + held.a * (1.0F - kept) * ramp_sample(glow, 0U, glow.get_width(), 0.0F, heat).rgb, held.a * kept);
    });
    return source_over(color, float4(passed.rgb, 1.0F - passed.a));
}

#endif
