#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/textures.h"
#include "sensors.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float daylight_photons = 10821.0F;
constexpr constant float heat_rate = 1438.777F;
constexpr constant float heat_reference = 300.0F;
constexpr constant uint window_side = 5U;
constexpr constant metal::array<float, window_side> window_weights{{1.0F, 4.0F, 6.0F, 4.0F, 1.0F}};

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sensor_scale {
    float joined;
    float unit;
    float well;
    float full;
};

struct Neighbors {
    float3 light;
    float3 weight;
    float own;
    float beside;
};

inline auto pixels_of(const shading_kernel_origin side) -> float2 { return float2(float(side.x), float(side.y)); }

struct Raw_place {
    float2 center;
    float2 side;

    static auto of(const uint2 position, const imaging_sensor_capture& capture, constant metal::array<shading_kernel_origin, 2>& pixels) -> Raw_place {
        const float2 side = pixels_of(pixels[1]) / pixels_of(capture.whole);
        return {graphics::shading::sample_position(position + uint2(capture.origin.x, capture.origin.y)) * side - pixels_of(pixels[0]), side};
    }

    auto average(const metal::texture2d<float, metal::access::read> image) const -> float4 { return area_average(image, center, metal::max(side, 1.0F)); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [FILTERS]

inline auto sensor_color(const imaging_sensor_filter filter, const uint2 sensel) -> uint {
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

inline auto sensor_whites(const thread imaging_sensor& sensor) -> float3 {
    const float4 white(1.0F, 1.0F, 1.0F, metal::dot(float3(sensor.assumed_infrared), float3(1.0F)));
    const auto seen = [&](const int color) { return metal::dot(float4(sensor.response[color]), white); };
    return sensor.quantity == imaging_sensor_quantity_heat ? float3(1.0F) : float3(seen(0), seen(1), seen(2));
}

// --- [ELECTRONS]

inline auto sensor_scale(const thread imaging_sensor_capture& capture) -> Sensor_scale {
    const float side = 1.0e+6F * capture.height / float(capture.rows);
    const float joined = side / capture.sensor.pitch;
    const float well = capture.sensor.well * joined * joined;
    const float exposed = metal::exp2(capture.bias) * imaging_white_exposure(capture.exposure.sensitivity);
    const float unit = capture.sensor.quantity == imaging_sensor_quantity_heat ? well : exposed * daylight_photons * side * side;
    return {joined, capture.sensor.efficiency * unit, well, well * metal::min(capture.sensor.speed / capture.exposure.sensitivity, 1.0F)};
}

inline auto sensor_arrivals(const float mean, const float rank) -> float {
    const auto many = [&] {
        const float deviate = normal_quantile(rank);
        return metal::max(mean + deviate * metal::sqrt(mean) + (deviate * deviate - 1.0F) / 6.0F, 0.0F);
    };
    return mean <= 0.0F ? 0.0F : mean < 24.0F ? poisson_quantile(mean, rank) : many();
}

// --- [LAMPS]

inline auto sensor_flicker_share(const imaging_sensor_flicker flicker, const float opened, const float seconds) -> float {
    const auto lit = [&](const float moment) {
        const float turns = moment * flicker.frequency;
        const float whole = metal::floor(turns);
        const float smooth = turns + metal::sinpi(2.0F * (turns - whole)) / math_tau;
        return flicker.duty > 0.0F ? whole + metal::min(turns - whole, flicker.duty) / flicker.duty : smooth;
    };
    const float cycles = seconds * flicker.frequency;
    return cycles > 0.0F ? (lit(opened + seconds) - lit(opened)) / cycles : 1.0F;
}

inline auto heat_glow(const float kelvin) -> float { return kelvin > 0.0F ? (metal::exp(heat_rate / heat_reference) - 1.0F) / (metal::exp(metal::min(heat_rate / kelvin, 80.0F)) - 1.0F) : 0.0F; }

inline auto heat_kelvin(const float glow) -> float { return heat_rate / metal::log(1.0F + (metal::exp(heat_rate / heat_reference) - 1.0F) / metal::max(glow, 1.0e-20F)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_sensor_expose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> infrared [[texture(2)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(3)]],
    metal::texture2d<float, metal::access::read> columns [[texture(4)]],
    constant imaging_sensor_capture& parameters [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_sensor_capture capture = parameters;
    const Raw_place place = Raw_place::of(position, capture, pixels);
    const imaging_sensor sensor = capture.sensor;
    const Sensor_scale scale = sensor_scale(capture);
    const uint2 sensel = position + uint2(capture.origin.x, capture.origin.y);
    const float seconds = capture.exposure.shutter.seconds;

    const auto lit = [&] {
        const float4 stored = place.average(scene);
        const float opened = capture.flicker.start + imaging_shutter_delay(capture.exposure.shutter, graphics::shading::sample_position(sensel) / float2(capture.whole.x, capture.whole.y));
        const float3 change = float3(capture.flicker.depth) * (sensor_flicker_share(capture.flicker, opened, seconds) - 1.0F);
        const float3 steady = metal::is_null_texture(lamp) ? stored.rgb * (1.0F + change) : stored.rgb + change * place.average(lamp).rgb;
        const float3 smeared = metal::is_null_texture(columns) ? steady : steady + sensor.smear * columns.read(uint2(sensel.x * columns.get_width() / capture.whole.x, 0U)).rgb;
        const float3 rgb = gamut_conversion(capture.working, shading_color_gamut_rec709) * smeared;
        const float4 light(rgb, metal::is_null_texture(infrared) ? metal::max(metal::dot(float3(sensor.assumed_infrared), rgb), 0.0F) : place.average(infrared).r);
        const auto seen = [&](const int color) { return metal::dot(float4(sensor.response[color]), light); };
        return sensor.quantity == imaging_sensor_quantity_heat ? float3(heat_glow(stored.r)) : float3(seen(0), seen(1), seen(2));
    };

    const uint flaws = seeded({capture.seed.seed, 0U, capture.seed.stream});
    const uint frame = branch(seeded(capture.seed), 1U);
    const float row = normal_draws(int2(int(sensel.y), 0), branch(frame, 1U)).x;
    const float column = normal_draws(int2(int(sensel.x), 0), branch(flaws, 1U)).x;
    const float area = scale.joined * scale.joined;
    const float warmed = seconds * metal::exp2((capture.temperature - 293.0F) / sensor.doubling);
    const float amplified = sensor.conversion * sensor.speed / capture.exposure.sensitivity;
    const float noise = metal::length(float2(sensor.read, amplified));
    const float steps = metal::exp2(sensor.bits) - 1.0F;
    const auto reading = [&](const float signal, const int lane) {
        const int3 cell(int2(sensel), lane);
        const float4 flaw = unit_draws(cell, flaws);
        const float4 drawn = unit_draws(cell, frame);
        const float freed = metal::max(signal, 0.0F) * scale.unit * metal::max(1.0F + sensor.unequal / scale.joined * normal_quantile(flaw.x), 0.0F);
        const float leaked = warmed * (area * sensor.dark - (flaw.z < area * sensor.warm ? sensor.leak * metal::log(flaw.w) : 0.0F));
        const float mean = freed + leaked;
        const float counted = mean + metal::sqrt(sensor.excess) * (sensor_arrivals(mean, drawn.x) - mean);
        const float eclipsed = sensor.eclipse > 0.0F ? metal::max(freed - sensor.eclipse * scale.well, 0.0F) : 0.0F;
        const float charge = metal::max(metal::min(counted, scale.well) - eclipsed, 0.0F);
        const float apart = scale.joined * (noise * normal_quantile(drawn.y) + sensor.offset * normal_quantile(flaw.y));
        const float along = scale.joined * metal::sqrt(scale.joined) * (sensor.rows * row + sensor.columns * column);
        const float share = (charge - warmed * area * sensor.dark + apart + along) / scale.full;
        return metal::min(metal::rint(share * steps) / steps, 1.0F);
    };
    const float3 signal = lit();
    const auto layered = [&] { return float3(reading(signal.r, 0), reading(signal.g, 1), reading(signal.b, 2)); };
    output.write(float4(sensor.filter == imaging_sensor_filter_layered ? layered() : float3(reading(signal[sensor_color(sensor.filter, sensel)], 0)), 1.0F), position);
}

[[kernel]] void imaging_sensor_develop(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> raw [[texture(1)]],
    metal::texture2d<float, metal::access::read> scene [[texture(2)]],
    constant imaging_sensor_capture& parameters [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(raw);
    const imaging_sensor_capture capture = parameters;
    const imaging_sensor sensor = capture.sensor;
    const Sensor_scale scale = sensor_scale(capture);
    const uint2 origin(capture.origin.x, capture.origin.y);
    const float3 whites = sensor_whites(sensor);
    const float3 balance = safe_div(float3(scale.full), scale.unit * whites);
    const float3 clipping = metal::select(balance, float3(INFINITY), balance <= 0.0F);
    const float clipped = metal::min3(clipping.r, clipping.g, clipping.b);
    const auto balanced = [&](const auto reading, const auto gain) {
        const auto light = reading * gain;
        return metal::mix(metal::min(light, clipped), light, capture.development.highlights);
    };

    const auto between = [&] {
        const uint center = sensor_color(sensor.filter, position + origin);
        const float itself = balanced(raw.read(position).r, balance[center]);
        const Neighbors found = fold(Steps<window_side * window_side>(), Neighbors{}, [&](const uint tap, const Neighbors held) {
            const uint2 place(tap % window_side, tap / window_side);
            const uint2 at = uint2(metal::clamp(int2(position + place) - int(window_side / 2U), int2(0), int2(extent) - 1));
            const uint color = sensor_color(sensor.filter, at + origin);
            const float weight = window_weights[place.x] * window_weights[place.y];
            const float light = balanced(raw.read(at).r, balance[color]);
            const float3 lane = weight * float3(uint3(0U, 1U, 2U) == color);
            const float beside = color == center && metal::any(at != position) ? weight : 0.0F;
            return Neighbors{held.light + lane * light, held.weight + lane, held.own + beside * light, held.beside + beside};
        });
        const float detail = capture.development.detail * (itself - safe_div(found.own, found.beside, itself));
        return metal::select(safe_div(found.light, found.weight, float3(itself)) + detail, float3(itself), uint3(0U, 1U, 2U) == center);
    };
    const auto colored = [&](const float3 camera) __attribute__((always_inline)) {
        const metal::float3x3 seen(float4(sensor.response[0]).rgb / whites.r, float4(sensor.response[1]).rgb / whites.g, float4(sensor.response[2]).rgb / whites.b);
        const metal::float3x3 facing(metal::cross(seen[1], seen[2]), metal::cross(seen[2], seen[0]), metal::cross(seen[0], seen[1]));
        return facing * camera / metal::dot(seen[0], facing[0]);
    };
    const auto toned = [&](const float light) {
        const float2 span(capture.development.span);
        return sensor.quantity == imaging_sensor_quantity_heat ? metal::saturate((heat_kelvin(light) - span.x) / (span.y - span.x)) : light;
    };
    const auto single = [&] { return float3(capture.development.screen) * toned(balanced(raw.read(position).r, balance.g)); };
    const auto layered = [&] { return colored(balanced(raw.read(position).rgb, balance)); };
    const auto seen = [&]() __attribute__((always_inline)) {
        switch (sensor.filter) {
        case imaging_sensor_filter_bayer:
        case imaging_sensor_filter_quad_bayer:
        case imaging_sensor_filter_x_trans:
            return colored(between());
        case imaging_sensor_filter_layered:
            return layered();
        case imaging_sensor_filter_none:
            return single();
        }
    };
    const float3 rgb = seen();
    const bool covered = metal::is_null_texture(scene) || sensor.quantity == imaging_sensor_quantity_heat;
    const float alpha = covered ? 1.0F : Raw_place::of(position, capture, pixels).average(scene).a;
    output.write(float4(alpha > 0.0F ? gamut_conversion(shading_color_gamut_rec709, capture.working) * rgb : float3(0.0F), alpha), position);
}

[[kernel]] void imaging_sensor_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> developed [[texture(1)]],
    constant imaging_sensor_capture& capture [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = pixels_of(capture.whole) / pixels_of(pixels[1]);
    output.write(area_average(developed, (pixels_of(pixels[0]) + graphics::shading::sample_position(position)) * scale - pixels_of(capture.origin), metal::max(scale, 1.0F)), position);
}
