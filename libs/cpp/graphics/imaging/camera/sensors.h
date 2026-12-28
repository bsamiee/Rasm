#pragma once

#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/parameter.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "lens.h"

#ifdef __METAL_VERSION__
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/random/distributions.h"
#else
#include "graphics/scheduling/plan.h"

#ifdef __cplusplus
extern "C" {
#endif
#endif

// --- [TYPES] ---------------------------------------------------------------------------

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_role : uint32_t {
    imaging_sensor_role_scene MEANING("Linear light on the sensor, 0.18 where the exposure was metered. For a bolometer, kelvin in red"),
    imaging_sensor_role_infrared MEANING("Infrared light on the sensor, in red"),
    imaging_sensor_role_lamp MEANING("The part of the scene a flashing lamp lights, which alone flickers"),
    imaging_sensor_role_raw MEANING("Share of full scale each sensel reads, below 0 where noise falls under black"),
    imaging_sensor_role_developed MEANING("Linear light at the rows of the raw picture"),
    imaging_sensor_role_picture MEANING("The finished picture")
} imaging_sensor_role;

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_filter : uint32_t {
    imaging_sensor_filter_bayer,
    imaging_sensor_filter_quad_bayer MEANING("Bayer with four sensels to each color, as in telephones"),
    imaging_sensor_filter_x_trans MEANING("Six by six, with every color in each row and column"),
    imaging_sensor_filter_layered MEANING("Every sensel records all three, as behind a prism or in three layers of silicon"),
    imaging_sensor_filter_none MEANING("Every sensel records alike, by the green response")
} imaging_sensor_filter;

typedef enum __attribute__((enum_extensibility(closed))) imaging_sensor_quantity : uint32_t {
    imaging_sensor_quantity_light,
    imaging_sensor_quantity_heat MEANING("Glow of the scene between 8 and 14 um, as a bolometer takes it. Efficiency is then the share of the well filled at 300 K")
} imaging_sensor_quantity;

typedef struct imaging_sensor {
    packed_float4 response MEANING("What red, green and blue sensels record of linear Rec.709 red, green and blue and of infrared, white being 1 for the most sensitive")[3];
    packed_float3 infrared MEANING("Infrared light taken for a unit of red, green and blue where no picture states it");
    imaging_sensor_filter filter;
    imaging_sensor_quantity quantity;
    float pitch PARAMETER(parameter_unit_micrometer, 0.3F, 100.0F, "Distance between sensels") USUAL(0.8F, 12.0F);
    float efficiency PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Electrons the most sensitive sensel frees for each visible photon that reaches the sensor, filter included") USUAL(0.05F, 0.4F);
    float well PARAMETER(parameter_unit_one, 1.0F, 1.0e+10F, "Electrons a sensel holds") USUAL(2000.0F, 1.0e+5F);
    float speed PARAMETER(parameter_unit_one, 1.0F, 1.0e+6F, "ISO speed at which a full well reaches full scale") USUAL(50.0F, 800.0F);
    float read PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which a reading departs, from noise before the amplifier") USUAL(0.5F, 10.0F);
    float conversion PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which it departs at that speed from noise after the amplifier, which a higher one hides") USUAL(0.0F, 30.0F);
    float bits PARAMETER(parameter_unit_one, 1.0F, 24.0F, "Bits of a reading") USUAL(8.0F, 16.0F);
    float excess PARAMETER(parameter_unit_one, 1.0F, 10.0F, "Factor on the variance of photons where each is multiplied before it is read, 2 for a multiplying register") USUAL(1.0F, 3.0F);
    float dark PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+6F, "Electrons a sensel frees with no light at 293 K") USUAL(0.01F, 10.0F);
    float doubling PARAMETER(parameter_unit_kelvin, 1.0F, 100.0F, "Warmth that doubles them") USUAL(5.0F, 10.0F);
    float warm PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of sensels that leak far more, which show as colored points in a long exposure") USUAL(0.0F, 0.001F);
    float leak PARAMETER(parameter_unit_per_second, 0.0F, 1.0e+6F, "Mean of the electrons those free at 293 K") USUAL(1.0F, 1000.0F);
    float unequal PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share by which sensels differ in what they make of light") USUAL(0.0F, 0.02F);
    float offset PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which their readings of black differ, the same in every frame") USUAL(0.0F, 5.0F);
    float columns PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which whole columns differ, the same in every frame") USUAL(0.0F, 2.0F);
    float rows PARAMETER(parameter_unit_one, 0.0F, 1.0e+7F, "Electrons by which whole rows depart, new in every frame") USUAL(0.0F, 2.0F);
    float eclipse PARAMETER(parameter_unit_one, 0.0F, 1.0e+9F, "Light over that of a full well past which a sensel reads dark, as the middle of the sun does, 0 for never") USUAL(0.0F, 1.0e+4F);
    float smear PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the mean light of its column every sensel gains as a CCD shifts its charge") USUAL(0.0F, 0.01F);
    float line PARAMETER(parameter_unit_second, 0.0F, 1.0F, "Time from the reading of one row to that of the next, 0 where all are read at once") USUAL(0.0F, 3.0e-5F);
} imaging_sensor;

typedef struct imaging_sensor_flicker {
    packed_float3 depth PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the red, green and blue light that rises and falls, as phosphors of each color fade at their own rate");
    float frequency PARAMETER(parameter_unit_hertz, 0.0F, 1.0e+6F, "Cycles of the light, twice the frequency of the mains for a lamp that hangs on it") USUAL(50.0F, 2000.0F);
    float duty PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of a cycle a dimmed lamp or a flash is on, 0 for a smooth rise and fall") USUAL(0.0F, 1.0F);
    float start PARAMETER(parameter_unit_second, -1.0e+6F, 1.0e+6F, "Time from the start of a cycle to the opening of the first row");
} imaging_sensor_flicker;

typedef struct imaging_sensor_development {
    float detail PARAMETER(
        parameter_unit_one, 0.0F, 1.0F, "Share of what a sensel records beyond its neighbors that its two other colors take. 1 is sharp and leaves noise gray, 0 is soft and leaves it colored");
    float highlights PARAMETER(parameter_unit_one, 0.0F, 1.0F, "Share of the light kept past the level at which the first color clips, which tints a clipped lamp");
    packed_float3 screen TINT("Color that shows a single response, white for a camera and green for the phosphor of an intensifier");
    packed_float2 span PARAMETER(parameter_unit_kelvin, 0.0F, 1.0e+4F, "Temperatures shown as black and as white") USUAL(253.0F, 423.0F);
} imaging_sensor_development;

typedef struct imaging_sensor_capture {
    imaging_sensor sensor;
    imaging_sensor_flicker flicker;
    imaging_sensor_development development;
    Lens_exposure exposure;
    float height PARAMETER(parameter_unit_meter, 1.0e-5F, 1.0F, "Height of the picture on the sensor") USUAL(0.005F, 0.056F);
    float bias PARAMETER(parameter_unit_stop, -16.0F, 16.0F, "Light given over the metered") USUAL(-3.0F, 3.0F);
    float temperature PARAMETER(parameter_unit_kelvin, 77.0F, 400.0F, "Warmth of the sensor") USUAL(253.0F, 323.0F);
    uint32_t rows MEANING("Rows of the raw picture, 0 for those of the sensor or of the picture, whichever are fewer. Fewer than the sensor holds are read together");
    metal_seed_parameters seed MEANING("The sensor by its seed, whose flaws stay, and the frame by its draw");
    metal_grid_origin origin MEANING("First sensel of the picture on the sensor, for a part of a larger one");
    metal_working_gamut working MEANING("Primaries of the picture");
} imaging_sensor_capture;

static_assert(sizeof(imaging_sensor) == 144U && alignof(imaging_sensor) == 4U);
static_assert(sizeof(imaging_sensor_flicker) == 24U && alignof(imaging_sensor_flicker) == 4U && sizeof(imaging_sensor_development) == 28U && alignof(imaging_sensor_development) == 4U);
static_assert(sizeof(imaging_sensor_capture) == 316U && alignof(imaging_sensor_capture) == 4U);
static_assert(__builtin_offsetof(imaging_sensor, infrared) == 48U && __builtin_offsetof(imaging_sensor, pitch) == 68U && __builtin_offsetof(imaging_sensor, line) == 140U);
static_assert(__builtin_offsetof(imaging_sensor_capture, flicker) == 144U && __builtin_offsetof(imaging_sensor_capture, exposure) == 196U && __builtin_offsetof(imaging_sensor_capture, seed) == 224U);

// --- [SENSORS]

PRESET imaging_sensor imaging_sensor_full_frame = {
    .response = {{0.2388F, 0.0844F, 0.0575F, 0.0F}, {0.0523F, 0.7338F, 0.2139F, 0.0F}, {0.0108F, 0.1294F, 0.5805F, 0.0F}},
    .infrared = {0.0F, 0.0F, 0.0F},
    .filter = imaging_sensor_filter_bayer,
    .quantity = imaging_sensor_quantity_light,
    .pitch = 3.76F,
    .efficiency = 0.38F,
    .well = 50000.0F,
    .speed = 100.0F,
    .read = 1.2F,
    .conversion = 3.5F,
    .bits = 14.0F,
    .excess = 1.0F,
    .dark = 0.075F,
    .doubling = 9.5F,
    .warm = 0.00024F,
    .leak = 5.0F,
    .unequal = 0.0032F,
    .offset = 1.0F,
    .columns = 0.3F,
    .rows = 0.3F,
    .eclipse = 0.0F,
    .smear = 0.0F,
    .line = 1.0e-5F
};

PRESET imaging_sensor imaging_sensor_compact_ccd = {
    .response = {{0.3026F, 0.0684F, 0.0676F, 0.0F}, {0.0182F, 0.7497F, 0.2321F, 0.0F}, {-0.0008F, 0.122F, 0.6818F, 0.0F}},
    .infrared = {0.0F, 0.0F, 0.0F},
    .filter = imaging_sensor_filter_bayer,
    .quantity = imaging_sensor_quantity_light,
    .pitch = 2.3F,
    .efficiency = 0.12F,
    .well = 8200.0F,
    .speed = 50.0F,
    .read = 3.2F,
    .conversion = 2.6F,
    .bits = 10.0F,
    .excess = 1.0F,
    .dark = 49.0F,
    .doubling = 5.5F,
    .warm = 0.001F,
    .leak = 500.0F,
    .unequal = 0.01F,
    .offset = 1.0F,
    .columns = 0.5F,
    .rows = 0.5F,
    .eclipse = 0.0F,
    .smear = 0.001F,
    .line = 0.0F
};

PRESET imaging_sensor imaging_sensor_infrared = {
    .response = {{0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 1.0F}},
    .infrared = {-0.2F, 1.7F, -0.5F},
    .filter = imaging_sensor_filter_none,
    .quantity = imaging_sensor_quantity_light,
    .pitch = 3.76F,
    .efficiency = 0.1F,
    .well = 50000.0F,
    .speed = 100.0F,
    .read = 1.2F,
    .conversion = 3.5F,
    .bits = 14.0F,
    .excess = 1.0F,
    .dark = 0.075F,
    .doubling = 9.5F,
    .warm = 0.00024F,
    .leak = 5.0F,
    .unequal = 0.0032F,
    .offset = 1.0F,
    .columns = 0.3F,
    .rows = 0.3F,
    .eclipse = 0.0F,
    .smear = 0.0F,
    .line = 1.0e-5F
};

PRESET imaging_sensor imaging_sensor_intensifier = {
    .response = {{0.35F, 0.3F, 0.05F, 0.3F}, {0.35F, 0.3F, 0.05F, 0.3F}, {0.35F, 0.3F, 0.05F, 0.3F}},
    .infrared = {-0.2F, 1.7F, -0.5F},
    .filter = imaging_sensor_filter_none,
    .quantity = imaging_sensor_quantity_light,
    .pitch = 7.8F,
    .efficiency = 0.35F,
    .well = 5000.0F,
    .speed = 6400.0F,
    .read = 0.0F,
    .conversion = 0.0F,
    .bits = 12.0F,
    .excess = 4.0F,
    .dark = 0.5F,
    .doubling = 10.0F,
    .warm = 0.0F,
    .leak = 0.0F,
    .unequal = 0.03F,
    .offset = 0.0F,
    .columns = 0.0F,
    .rows = 0.0F,
    .eclipse = 0.0F,
    .smear = 0.0F,
    .line = 0.0F
};

PRESET imaging_sensor imaging_sensor_bolometer = {
    .response = {{0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 1.0F}, {0.0F, 0.0F, 0.0F, 1.0F}},
    .infrared = {0.0F, 0.0F, 0.0F},
    .filter = imaging_sensor_filter_none,
    .quantity = imaging_sensor_quantity_heat,
    .pitch = 17.0F,
    .efficiency = 0.2F,
    .well = 1.0e+9F,
    .speed = 1.0e+6F,
    .read = 1.32e+5F,
    .conversion = 0.0F,
    .bits = 14.0F,
    .excess = 1.0F,
    .dark = 0.0F,
    .doubling = 10.0F,
    .warm = 0.0F,
    .leak = 0.0F,
    .unequal = 0.0F,
    .offset = 4.0e+4F,
    .columns = 4.0e+4F,
    .rows = 3.0e+4F,
    .eclipse = 0.0F,
    .smear = 0.0F,
    .line = 3.5e-5F
};

PRESET imaging_sensor_development imaging_sensor_development_camera = {.detail = 0.65F, .highlights = 0.0F, .screen = {1.0F, 1.0F, 1.0F}, .span = {253.0F, 423.0F}};

PRESET imaging_sensor_development imaging_sensor_development_phosphor = {.detail = 0.0F, .highlights = 0.0F, .screen = {0.3045F, 1.3037F, 0.0403F}, .span = {253.0F, 423.0F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

#ifndef __METAL_VERSION__
size_t imaging_sensor_plan(const imaging_sensor_capture* _Nonnull capture, const scheduling_request* _Nonnull request, void* _Nullable storage, size_t size, scheduling_refusal* _Nullable refusal);

#ifdef __cplusplus
}
#endif
#endif

#ifdef __METAL_VERSION__

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float metered_exposure = 10.0F / 0.18F;
constexpr constant float daylight_photons = 10821.0F;
constexpr constant float heat_rate = 1438.777F;
constexpr constant float heat_reference = 300.0F;

// --- [TYPES] ---------------------------------------------------------------------------

struct imaging_sensor_scale {
    float joined;
    float unit;
    float well;
    float full;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

static inline auto sensor_color(const imaging_sensor_filter filter, const uint2 sensel) -> uint {
    const auto bayer = [](const uint2 cell) { return (cell.x & 1U) + (cell.y & 1U); };
    const auto x_trans = [&] {
        const uint2 inside = sensel % 3U;
        const uint2 block = sensel / 3U;
        const bool turned = ((block.x + block.y) & 1U) != 0U;
        return ((inside.x + inside.y) & 1U) == 0U ? 1U : (inside.x == 1U) != turned ? 2U : 0U;
    };
    switch (filter) {
    case imaging_sensor_filter_bayer:
        return bayer(sensel);
    case imaging_sensor_filter_quad_bayer:
        return bayer(sensel / 2U);
    case imaging_sensor_filter_x_trans:
        return x_trans();
    case imaging_sensor_filter_layered:
    case imaging_sensor_filter_none:
        return 1U;
    }
}

static inline auto sensor_whites(const thread imaging_sensor& sensor) -> float3 {
    const float4 white(1.0F, 1.0F, 1.0F, metal::dot(float3(sensor.infrared), float3(1.0F)));
    const auto seen = [&](const int color) { return metal::dot(float4(sensor.response[color]), white); };
    return sensor.quantity == imaging_sensor_quantity_heat ? float3(1.0F) : float3(seen(0), seen(1), seen(2));
}

// --- [ELECTRONS]

static inline auto sensor_scale(const thread imaging_sensor_capture& capture) -> imaging_sensor_scale {
    const float side = 1.0e+6F * capture.height / float(capture.rows);
    const float joined = side / capture.sensor.pitch;
    const float well = capture.sensor.well * joined * joined;
    const float exposed = metered_exposure * metal::exp2(capture.bias) / capture.exposure.sensitivity;
    const float unit = capture.sensor.quantity == imaging_sensor_quantity_heat ? well : exposed * daylight_photons * side * side;
    return {joined, capture.sensor.efficiency * unit, well, well * metal::min(capture.sensor.speed / capture.exposure.sensitivity, 1.0F)};
}

static inline auto sensor_arrivals(const float mean, const float rank) -> float {
    const auto many = [&] {
        const float deviate = normal_quantile(rank);
        return metal::max(mean + deviate * metal::sqrt(mean) + (deviate * deviate - 1.0F) / 6.0F, 0.0F);
    };
    return mean <= 0.0F ? 0.0F : mean < 24.0F ? poisson_quantile(mean, rank) : many();
}

// --- [LAMPS]

static inline auto sensor_flicker_share(const imaging_sensor_flicker flicker, const float opened, const float seconds) -> float {
    const auto lit = [&](const float moment) {
        const float turns = moment * flicker.frequency;
        const float whole = metal::floor(turns);
        const float smooth = turns + metal::sinpi(2.0F * (turns - whole)) / math_tau;
        return flicker.duty > 0.0F ? whole + metal::min(turns - whole, flicker.duty) / flicker.duty : smooth;
    };
    const float cycles = seconds * flicker.frequency;
    return cycles > 0.0F ? (lit(opened + seconds) - lit(opened)) / cycles : 1.0F;
}

static inline auto heat_glow(const float kelvin) -> float {
    return kelvin > 0.0F ? (metal::exp(heat_rate / heat_reference) - 1.0F) / (metal::exp(metal::min(heat_rate / kelvin, 80.0F)) - 1.0F) : 0.0F;
}

static inline auto heat_kelvin(const float glow) -> float { return heat_rate / metal::log(1.0F + (metal::exp(heat_rate / heat_reference) - 1.0F) / metal::max(glow, 1.0e-20F)); }
#endif
