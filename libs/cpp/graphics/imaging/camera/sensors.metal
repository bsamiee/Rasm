#include <metal_stdlib>

#include "graphics/shading/color/spaces.h"
#include "graphics/shading/color/spectra.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/textures.h"
#include "sensors.h"

// --- [VALUES] --------------------------------------------------------------------------

constexpr constant uint window_side = 5U;
constexpr constant metal::array<float, window_side> window_weights{{1.0F, 4.0F, 6.0F, 4.0F, 1.0F}};

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

struct Neighbors {
    float3 light;
    float3 weight;
    float own;
    float beside;
};

inline auto extent_of(const metal_grid_origin whole) -> float2 { return float2(float(whole.x), float(whole.y)); }

struct Raw_place {
    float2 center;
    float2 side;

    static auto of(const uint2 position, const imaging_sensor_capture capture, constant metal_grid_origin (&pixels)[2]) -> Raw_place {
        const float2 side = extent_of(pixels[1]) / extent_of(capture.whole);
        return {shading::sample_position(position + uint2(capture.origin.x, capture.origin.y)) * side - extent_of(pixels[0]), side};
    }

    auto average(const metal::texture2d<float, metal::access::read> image) const -> float4 { return area_average(image, center, metal::max(side, 1.0F)); }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void imaging_sensor_expose(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> scene [[texture(1)]],
    metal::texture2d<float, metal::access::read> infrared [[texture(2)]],
    metal::texture2d<float, metal::access::read> lamp [[texture(3)]],
    metal::texture2d<float, metal::access::read> columns [[texture(4)]],
    constant imaging_sensor_capture& parameters [[buffer(0)]],
    constant metal_grid_origin (&pixels)[2] [[buffer(1)]]) {
    const uint2 position = grid_position();
    const imaging_sensor_capture capture = parameters;
    const Raw_place place = Raw_place::of(position, capture, pixels);
    const imaging_sensor sensor = capture.sensor;
    const Sensor_scale scale = sensor_scale(capture);
    const uint2 sensel = position + uint2(capture.origin.x, capture.origin.y);
    const float seconds = capture.exposure.shutter.seconds;

    const auto lit = [&] {
        const float4 stored = place.average(scene);
        const float opened = capture.flicker.start + imaging_shutter_delay(capture.exposure.shutter, shading::sample_position(sensel) / float2(capture.whole.x, capture.whole.y));
        const float3 change = float3(capture.flicker.depth) * (sensor_flicker_share(capture.flicker, opened, seconds) - 1.0F);
        const float3 steady = metal::is_null_texture(lamp) ? stored.rgb * (1.0F + change) : stored.rgb + change * place.average(lamp).rgb;
        const float3 smeared = metal::is_null_texture(columns) ? steady : steady + sensor.smear * columns.read(uint2(sensel.x * columns.get_width() / capture.whole.x, 0U)).rgb;
        const float3 rgb = gamut_conversion(capture.working, rec709_gamut) * smeared;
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
    constant metal_grid_origin (&pixels)[2] [[buffer(1)]]) {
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
    const auto colored = [&](const float3 camera) {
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
    const auto seen = [&] {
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
    output.write(float4(alpha > 0.0F ? gamut_conversion(rec709_gamut, capture.working) * rgb : float3(0.0F), alpha), position);
}

[[kernel]] void imaging_sensor_resolve(metal::texture2d<float, metal::access::write> output [[texture(0)]],
    metal::texture2d<float, metal::access::read> developed [[texture(1)]],
    constant imaging_sensor_capture& capture [[buffer(0)]],
    constant metal_grid_origin (&pixels)[2] [[buffer(1)]]) {
    const uint2 position = grid_position();
    const float2 scale = extent_of(capture.whole) / extent_of(pixels[1]);
    output.write(area_average(developed, (extent_of(pixels[0]) + shading::sample_position(position)) * scale - extent_of(capture.origin), metal::max(scale, 1.0F)), position);
}
