#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/random/distributions.h"
#include "graphics/shading/textures.h"

#include "sensors.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant float daylight_photons = 10821.0F;
constexpr constant float heat_rate = 1438.777F;
constexpr constant float heat_reference = 300.0F;
constant bool local_columns [[function_constant(imaging_sensor_constant_local_columns)]];
constexpr constant uint window_side = 2U * uint(imaging_sensor_radius) + 1U;
constexpr constant metal::array<float, window_side> window_weights{{1.0F, 4.0F, 6.0F, 4.0F, 1.0F}};

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Sensor_scale {
    float joined;
    float unit;
    float well;
    float full;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline auto pixels_of(const shading_kernel_origin side) -> float2 { return float2(float(side.x), float(side.y)); }

inline auto sensor_sample(const float2 center, const shading_kernel_origin whole, const shading_kernel_origin origin, const shading_kernel_origin extent) {
    const float2 scale = pixels_of(extent) / pixels_of(whole);
    return [at = center * scale - pixels_of(origin), size = metal::max(scale, 1.0F)](const metal::texture2d<float, metal::access::read> image) { return area_average(image, at, size); };
}

// --- [FILTERS]

inline auto sensor_color(const imaging_sensor_filter filter, const uint2 sensel) -> uint {
    const auto bayer = [](const uint2 cell) { return (cell.x & 1U) + (cell.y & 1U); };
    switch (filter) {
    case imaging_sensor_filter_bayer:
        return bayer(sensel);
    case imaging_sensor_filter_quad_bayer:
        return bayer(sensel / 2U);
    case imaging_sensor_filter_x_trans: {
        const uint2 inside = (sensel % 3U) & 1U;
        const uint2 block = sensel / 3U;
        const uint turn = (block.x + block.y) & 1U;
        return 1U + inside[turn] - inside[1U - turn];
    }
    case imaging_sensor_filter_layered:
    case imaging_sensor_filter_none:
        return 1U;
    }
}

inline auto sensor_response(constant imaging_sensor& sensor) -> metal::float3x4 { return {float4(sensor.response[0]), float4(sensor.response[1]), float4(sensor.response[2])}; }

// --- [ELECTRONS]

inline auto sensor_scale(constant imaging_sensor_capture& capture) -> Sensor_scale {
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

// --- [HEAT]

inline auto heat_glow(const float kelvin) -> float { return kelvin > 0.0F ? (metal::exp(heat_rate / heat_reference) - 1.0F) / (metal::exp(metal::min(heat_rate / kelvin, 80.0F)) - 1.0F) : 0.0F; }

inline auto heat_kelvin(const float glow) -> float { return heat_rate / metal::log(1.0F + (metal::exp(heat_rate / heat_reference) - 1.0F) / metal::max(glow, 1.0e-20F)); }

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_sensor_expose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> infrared [[texture(2)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(3)]],
    metal::texture2d<float, metal::access::read> columns [[texture(4)]],
    constant imaging_sensor_capture& capture [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    constant imaging_sensor& sensor = capture.sensor;
    const Sensor_scale scale = sensor_scale(capture);
    const uint2 sensel = position + uint2(capture.origin.x, capture.origin.y);
    const float2 center = graphics::shading::sample_position(sensel);
    const auto average = sensor_sample(center, capture.whole, pixels[0], pixels[1]);
    const float4 stored = average(scene);
    const float seconds = capture.exposure.shutter.seconds;

    const auto lit = [&] {
        const float opened = capture.flicker.start + imaging_shutter_delay(capture.exposure.shutter, center / pixels_of(capture.whole));
        const float3 change = float3(capture.flicker.depth) * (sensor_flicker_share(capture.flicker, opened, seconds) - 1.0F);
        const float3 steady = metal::is_null_texture(lamp) ? stored.rgb * (1.0F + change) : stored.rgb + change * average(lamp).rgb;
        const auto smear = [&] {
            const bool window = is_function_constant_defined(local_columns) && local_columns;
            const uint width = window ? pixels[1].x : columns.get_width();
            const uint index = uint(ulong(sensel.x) * width / capture.whole.x);
            const uint local = window ? metal::subsat(index, pixels[0].x) : index;
            return sensor.smear * columns.read(uint2(metal::min(local, columns.get_width() - 1U), 0U)).rgb;
        };
        const float3 smeared = metal::is_null_texture(columns) ? steady : steady + smear();
        const float3 rgb = gamut_conversion(capture.working, shading_color_gamut_rec709) * smeared;
        const float4 light(rgb, metal::is_null_texture(infrared) ? metal::max(metal::dot(float3(sensor.assumed_infrared), rgb), 0.0F) : average(infrared).r);
        return light * sensor_response(sensor);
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
    const float3 signal = sensor.quantity == imaging_sensor_quantity_heat ? float3(heat_glow(stored.r)) : lit();
    const auto layered = [&] { return lanes_of<3, float>([&](const int lane) { return reading(signal[lane], lane); }); };
    output.write(float4(sensor.filter == imaging_sensor_filter_layered ? layered() : float3(reading(signal[sensor_color(sensor.filter, sensel)], 0)), 1.0F), position);
}

[[kernel]] void imaging_sensor_develop(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::write> developed [[texture(1)]],
    metal::texture2d<float, metal::access::read> raw [[texture(2)]],
    metal::texture2d<float, metal::access::read> scene [[texture(3)]],
    constant imaging_sensor_capture& capture [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    const uint2 extent = texture_extent(raw);
    constant imaging_sensor& sensor = capture.sensor;
    const Sensor_scale scale = sensor_scale(capture);
    const uint2 origin(capture.origin.x, capture.origin.y);
    const metal::float3x4 response = sensor_response(sensor);
    const float4 white(1.0F, 1.0F, 1.0F, metal::dot(float3(sensor.assumed_infrared), float3(1.0F)));
    const float3 whites = sensor.quantity == imaging_sensor_quantity_heat ? float3(1.0F) : white * response;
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
        const metal::float2x3 found = fold(Steps<window_side * window_side>(), metal::float2x3(0.0F), [&](const uint tap, const metal::float2x3 held) {
            const uint2 place(tap % window_side, tap / window_side);
            const uint2 at = uint2(metal::clamp(int2(position + place) - int(imaging_sensor_radius), int2(0), int2(extent) - 1));
            const uint color = sensor_color(sensor.filter, at + origin);
            const float weight = window_weights[place.x] * window_weights[place.y] * float(metal::any(at != position));
            const float light = balanced(raw.read(at).r, balance[color]);
            const float3 lane = weight * float3(uint3(0U, 1U, 2U) == color);
            return held + metal::float2x3(lane * light, lane);
        });
        const float3 mean = safe_div(found[0], found[1], float3(itself));
        const float detail = capture.development.detail * (itself - mean[center]);
        return metal::select(mean + detail, float3(itself), uint3(0U, 1U, 2U) == center);
    };
    const auto colored = [&](const float3 camera) __attribute__((always_inline)) {
        const metal::float3x3 seen(response[0].rgb / whites.r, response[1].rgb / whites.g, response[2].rgb / whites.b);
        const metal::float3x3 facing(metal::cross(seen[1], seen[2]), metal::cross(seen[2], seen[0]), metal::cross(seen[0], seen[1]));
        return facing * camera / metal::dot(seen[0], facing[0]);
    };
    const auto toned = [&](const float light) {
        const float2 span(capture.development.span);
        return sensor.quantity == imaging_sensor_quantity_heat ? metal::saturate((heat_kelvin(light) - span.x) / (span.y - span.x)) : light;
    };
    const auto single = [&] { return float3(capture.development.screen) * toned(balanced(raw.read(position).r, balance.g)); };
    const auto channels = [&] { return sensor.filter == imaging_sensor_filter_layered ? balanced(raw.read(position).rgb, balance) : between(); };
    const float3 rgb = sensor.filter == imaging_sensor_filter_none ? single() : colored(channels());
    const bool covered = metal::is_null_texture(scene) || sensor.quantity == imaging_sensor_quantity_heat;
    const float alpha = covered ? 1.0F : sensor_sample(graphics::shading::sample_position(position + origin), capture.whole, pixels[0], pixels[1])(scene).a;
    const float4 color(alpha > 0.0F ? gamut_conversion(shading_color_gamut_rec709, capture.working) * rgb : float3(0.0F), alpha);
    output.write(color, position);
    write_bound(developed, color, position);
}

[[kernel]] void imaging_sensor_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> developed [[texture(1)]],
    constant imaging_sensor_capture& capture [[buffer(0)]],
    constant metal::array<shading_kernel_origin, 2>& pixels [[buffer(1)]]) {
    const uint2 position = grid_position();
    const auto average = sensor_sample(pixels_of(pixels[0]) + graphics::shading::sample_position(position), pixels[1], capture.origin, capture.whole);
    output.write(average(developed), position);
}
