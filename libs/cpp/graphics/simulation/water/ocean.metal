#include "graphics/effects/environment/water.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "ocean.h"

// --- [VALUES] --------------------------------------------------------------------------

constant uint ocean_side [[function_constant(ocean_constant_side)]];
constant uint sea_side [[function_constant(simulation_ocean_constant_side)]];
constant bool sea_moving [[function_constant(simulation_ocean_constant_moving)]];
constexpr constant float gravity = 9.80665F;

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Dispersion {
    float omega;
    float shallow;

    static auto of(const float wave, const float depth) -> Dispersion {
        const float shallow = metal::precise::tanh(wave * depth);
        return {metal::sqrt(gravity * wave * shallow), shallow};
    }
};

struct Sea {
    ocean_sea record;

    auto jonswap(const float omega) const -> float {
        constexpr float peak_scale = 22.0F;
        constexpr float level_scale = 0.076F;
        constexpr float level_power = -0.22F;
        constexpr float cutoff = -1.25F;
        constexpr float width_below = 0.07F;
        constexpr float width_above = 0.09F;
        const float speed = metal::max(record.minimum_wind_speed, metal::length(float2(record.wind)));
        const float peak = peak_scale * metal::powr(gravity * gravity / (speed * record.fetch), 1.0F / 3.0F);
        const float level = level_scale * metal::powr(gravity * record.fetch / (speed * speed), level_power);
        const float ratio = peak / omega;
        const float offset = (omega / peak - 1.0F) / (omega < peak ? width_below : width_above);
        const float gathered = metal::powr(record.peak_enhancement, metal::exp(-0.5F * offset * offset));
        return level * gravity * gravity * metal::powr(omega, -5.0F) * metal::exp(cutoff * ratio * ratio * ratio * ratio) * gathered;
    }

    auto density(const float wave) const -> float {
        const Dispersion held = Dispersion::of(wave, record.depth);
        return jonswap(held.omega) * gravity * held.shallow * held.shallow * held.shallow / (2.0F * held.omega * wave);
    }

    auto directed(const float2 heading) const -> float {
        const float spread = record.directional_spread;
        const float half_power = 0.5F * spread;
        const float gamma_ratio = 1.0F / metal::sqrt(half_power + 0.25F + 1.0F / (32.0F * half_power + 14.64F));
        const float even = spread > 0.0F ? 0.5F * M_2_SQRTPI_F * 0.5F * gamma_ratio : 1.0F;
        const float aligned = spread > 0.0F ? metal::powr(metal::saturate(metal::dot(heading, safe_normalize(float2(record.wind)))), spread) : 1.0F;
        return metal::mix(record.isotropic_share, 1.0F, aligned) / metal::mix(record.isotropic_share, 1.0F, even);
    }

    auto window(const uint band, const float wave, const float side) const -> float {
        const float reach = wave / (M_PI_F * side);
        const auto resolved = [&](const uint at) { return 1.0F - metal::smoothstep(0.64F, 1.0F, reach * record.sizes[at]); };
        return resolved(band) - (band + 1U < ocean_bands ? resolved(band + 1U) : 0.0F);
    }

    auto steepness(const uint band, const float side) const -> float {
        constexpr Steps<128U> steps{};
        const float longest = math_tau / record.sizes[band];
        const float octaves = metal::log(0.5F * side);
        return fold(steps,
                   0.0F,
                   [&](const uint at, const float held) {
                       const float wave = longest * metal::exp(octaves * (float(at) + 0.5F) / float(steps.count));
                       return held + density(wave) * window(band, wave, side) * wave * wave * wave * wave;
                   })
               * octaves / float(steps.count);
    }
};

struct Transform {
    Fourier_line line;
    threadgroup float4* scratch;

    template <typename Load, typename Store>
    auto operator()(const uint row, const Load load, const Store store) const -> void {
        const Fourier_waves waves = line(Fourier_line::storage(scratch, line.size, row), -1.0F, load);
        each_share<ocean_longest_side>(line.size, line.worker, [&](const uint at) { store(at, waves(at)); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto ocean_wave(const uint2 index, const uint side, const float size) -> float2 {
    return float2(int2(index) - metal::select(int2(0), int2(int(side)), index >= side / 2U)) * (math_tau / size);
}

static inline auto ocean_gain() -> float { return float(ocean_side) / float(ocean_radix); }

static inline auto quarter_turn(const float2 value) -> float2 { return float2(-value.y, value.x); }

static inline auto gain_at(constant simulation_ocean_spectra& sea, const float wavelength) -> float {
    const uint next = partition_point(0U, sea.gain_count, [&](const uint row) { return sea.gains[row].wavelength <= wavelength; });
    return sea.gain_count > 0U ? simulation_ocean_gain_between(sea.gains[metal::max(next, 1U) - 1U], sea.gains[metal::min(next, sea.gain_count - 1U)], wavelength) : 1.0F;
}

struct Sea_waves {
    uint2 at;
    float4 ahead;
    float2 behind;
    float size;

    static auto read(const metal::texture2d_array<float, metal::access::read> spectrum, const uint2 at, const uint band, const float size) -> Sea_waves {
        return {at, spectrum.read(at, band), conjugate(spectrum.read((sea_side - at) % sea_side, band).xy), size};
    }

    auto planes(const float2 time, const float choppiness, const bool turned) const -> float4 {
        const float2 wave = ocean_wave(at, sea_side, size);
        const float turns = ahead.z / math_tau;
        const float half_turns = 2.0F * (period_product(turns, time.x) + period_product(turns, time.y));
        const float2 phase(metal::cospi(half_turns), metal::sinpi(half_turns));
        const float2 running = complex_product(conjugate(phase), ahead.xy);
        const float2 returning = complex_product(phase, behind);
        const float2 height = running + returning;
        const float2 pushed = wave * safe_div(choppiness * ahead.w, metal::length(wave));
        const auto raised = [&] { return float4((1.0F + pushed.x) * quarter_turn(height), (pushed.y - pushed.x * wave.y) * quarter_turn(height)); };
        const auto sloped = [&] { return float4(wave.x * quarter_turn(height) - wave.y * height, -pushed.x * wave.x * height - pushed.y * wave.y * quarter_turn(height)); };
        const auto moving = [&] {
            const float2 rate = ahead.z * quarter_turn(returning - running);
            return float4((1.0F + pushed.x) * quarter_turn(rate), quarter_turn(pushed.y * rate - ahead.z * ahead.z * height));
        };
        return sea_moving ? moving() : turned ? sloped() : raised();
    }
};

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[[kernel]] void simulation_ocean_spectrum(metal::texture2d_array<float, metal::access::write> output [[texture(0)]], constant simulation_ocean_spectra& sea [[buffer(0)]]) {
    constexpr float shallowest = 0.3F;
    const uint3 index = grid_index();
    const float side = float(output.get_width());
    const float size = sea.sizes[index.z];
    const float2 wave = ocean_wave(index.xy, output.get_width(), size);
    const float length = metal::length(wave);
    const auto drawn = [&] {
        const simulation_ocean_pulse pulse = simulation_ocean_pulse_of(length, sea.depth, sea.tension);
        const float share = simulation_ocean_resolved(size, side, length) - (index.z > 0U ? simulation_ocean_resolved(sea.sizes[index.z - 1U], side, length) : 0.0F);
        const float gain = gain_at(sea, math_tau / length);
        const float density = fold(Steps<1U + simulation_ocean_most_swells>(sea.count), 0.0F, [&](const uint at, const float held) {
            const simulation_ocean_system system = sea.systems[at];
            const float2 heading(system.heading);
            const float angle = metal::precise::atan2(wedge(heading, wave), metal::dot(heading, wave));
            return held + simulation_ocean_density(system, length, pulse) * simulation_ocean_directed(simulation_ocean_narrowing(system, pulse.omega), system.opposing, angle);
        });
        const float deviation = gain * M_PI_F / size * metal::sqrt(metal::max(share, 0.0F) * density);
        const float omega = sea.repeat > 0.0F ? metal::max(metal::rint(pulse.omega / sea.repeat), 1.0F) * sea.repeat : pulse.omega;
        return float4(normal_draws(int4(int2(index.xy), as_type<int>(size), 0), sea.seed).xy * deviation, omega, 1.0F / metal::max(pulse.shallow, shallowest));
    };
    output.write(length > 0.0F ? drawn() : float4(0.0F), index.xy, index.z);
}

[[kernel]] void simulation_ocean_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float, metal::access::read> spectrum [[texture(1)]],
    constant simulation_ocean_moment& moment [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint3 index = grid_index();
    const uint band = sea_moving ? index.z : index.z / effect_water_band_planes;
    const float gain = float(sea_side) / float(ocean_radix);
    const auto load = [&](const uint column) {
        return Sea_waves::read(spectrum, uint2(column, index.y), band, moment.sizes[band]).planes(float2(moment.time), moment.choppiness, index.z % effect_water_band_planes != 0U);
    };
    Transform{{sea_side, {local.x, lanes.x}}, scratch}(local.y, load, [&](const uint column, const float4 value) { output.write(gain * value, uint2(column, index.y), index.z); });
}

[[kernel]] void simulation_ocean_columns(metal::texture2d_array<float, metal::access::read_write> maps [[texture(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint3 index = grid_index();
    const float gain = float(sea_side) / float(ocean_radix);
    Transform{{sea_side, {local.x, lanes.x}}, scratch}(
        local.y, [&](const uint row) { return maps.read(uint2(index.y, row), index.z); }, [&](const uint row, const float4 value) { maps.write(value / gain, uint2(index.y, row), index.z); });
}

[[kernel]] void simulation_foam_advance(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float> before [[texture(1)]],
    const metal::texture2d_array<float> waves [[texture(2)]],
    constant simulation_foam_frame& frame [[buffer(0)]]) {
    const uint3 index = grid_index();
    const simulation_foam foam = frame.foam;
    const Water_window window{foam.window};
    const float2 place = window.place((float2(index.xy) + 0.5F) / float(frame.side), index.z);
    const Water_relief relief = Water_surface{waves, frame.bands}.relief(place, window.size(index.z) / float(frame.side));
    const float fresh = metal::smoothstep(foam.breaking.x, foam.breaking.y, relief.squeeze());
    const auto kept = [&] { return metal::exp2(-frame.interval / foam.half_life) * Water_window{frame.before}.read(before, place - frame.interval * float2(foam.drift)).r; };
    output.write(float4(metal::max(fresh, foam.half_life > 0.0F ? kept() : 0.0F)), index.xy, index.z);
}

[[kernel]] void ocean_spectrum(metal::texture2d_array<float, metal::access::write> output [[texture(0)]], constant ocean_sea& record [[buffer(0)]]) {
    const uint3 index = grid_index();
    const uint side = output.get_width();
    const Sea sea{record};
    const float size = record.sizes[index.z];
    const float2 wave = ocean_wave(index.xy, side, size);
    const float length = metal::length(wave);
    const auto drawn = [&] {
        const float variance = sea.density(length) * sea.directed(wave / length) * sea.window(index.z, length, float(side)) * M_PI_2_F / (size * size);
        return float4(normal_draws(int4(int3(index), 0), record.seed).xy * metal::sqrt(variance), Dispersion::of(length, record.depth).omega, 0.0F);
    };
    output.write(length > 0.0F ? drawn() : float4(0.0F, 0.0F, 0.0F, sea.steepness(index.z, float(side))), index.xy, index.z);
}

[[kernel]] void ocean_rows(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float, metal::access::read> spectrum [[texture(1)]],
    constant ocean_motion& motion [[buffer(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    struct Wave {
        float4 joined;
        float2 single;
    };

    const uint3 index = grid_index();
    const auto evolved = [&](const uint band, const uint column) {
        const uint2 at(column, index.y);
        const float4 ahead = spectrum.read(at, band);
        const float2 behind = spectrum.read((ocean_side - at) % ocean_side, band).xy * float2(1.0F, -1.0F);
        const float2 wave = ocean_wave(at, ocean_side, motion.sizes[band]);
        const float2 slope = metal::select(wave, float2(0.0F), at == ocean_side / 2U);
        const float2 chop = slope * safe_div(motion.choppiness, metal::length(wave));
        const float turns = ahead.z / math_tau;
        const float half_turns = 2.0F * (period_product(turns, motion.time.x) + period_product(turns, motion.time.y));
        const float2 phase(metal::cospi(half_turns), metal::sinpi(half_turns));
        const float2 height = phase.x * (ahead.xy + behind) + phase.y * float2(behind.y - ahead.y, ahead.x - behind.x);
        const float2 turned(-height.y, height.x);
        return Wave{float4(height * (1.0F - chop.x), chop.y * turned - slope.x * height), turned * (slope.y - metal::dot(slope, chop))};
    };
    const uint pair = 2U * metal::subsat(index.z, uint(ocean_bands));
    const auto load = [&](const uint column) {
        const auto paired = [&] { return float4(evolved(pair, column).single, pair + 1U < ocean_bands ? evolved(pair + 1U, column).single : float2(0.0F)); };
        return index.z < ocean_bands ? evolved(index.z, column).joined : paired();
    };
    Transform{{ocean_side, {local.x, lanes.x}}, scratch}(local.y, load, [&](const uint column, const float4 value) { output.write(ocean_gain() * value, uint2(column, index.y), index.z); });
}

[[kernel]] void ocean_columns(metal::texture2d_array<float, metal::access::read_write> maps [[texture(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint3 index = grid_index();
    Transform{{ocean_side, {local.x, lanes.x}}, scratch}(
        local.y, [&](const uint row) { return maps.read(uint2(index.y, row), index.z); }, [&](const uint row, const float4 value) { maps.write(value / ocean_gain(), uint2(index.y, row), index.z); });
}

[[kernel]] void ocean_foam(metal::texture2d_array<float, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<float, metal::access::read> waves [[texture(1)]],
    const metal::texture2d_array<float> history [[texture(2)]],
    constant ocean_crests& crests [[buffer(0)]]) {
    constexpr metal::sampler tiled(metal::coord::normalized, metal::address::repeat, metal::filter::linear);
    const uint3 at = grid_index();
    const float2 place = (float2(at.xy) + 0.5F) / float2(output.get_width(), output.get_height());
    const Ocean_relief relief = Ocean_relief::of(at.z, [&](const uint map) { return waves.read(at.xy, map); });
    const float live = metal::smoothstep(crests.breaking.x, crests.breaking.y, -relief.compression);
    const auto kept = [&] { return crests.retention * history.sample(tiled, place - float2(crests.displacement) / crests.sizes[at.z], at.z).r; };
    output.write(float4(metal::max(live, crests.retention > 0.0F && !metal::is_null_texture(history) ? kept() : 0.0F)), at.xy, at.z);
}
