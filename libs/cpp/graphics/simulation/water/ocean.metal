#include "graphics/effects/water/surface.h"
#include "graphics/shading/fields/noise.h"
#include "graphics/shading/kernel.h"
#include "graphics/shading/numerics/fourier.h"
#include "graphics/shading/numerics/iteration.h"
#include "graphics/shading/numerics/reduction.h"
#include "graphics/shading/primitives.h"
#include "graphics/shading/random/hash.h"
#include "ocean.h"
#include "ocean.hpp"

// --- [VALUES] --------------------------------------------------------------------------

constant uint sea_side [[function_constant(simulation_ocean_constant_side)]];
constant bool sea_moving [[function_constant(simulation_ocean_constant_moving)]];

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Transform {
    Fourier_line line;
    threadgroup float4* scratch;

    template <typename Load, typename Store>
    auto operator()(const uint row, const Load load, const Store store) const -> void {
        const Fourier_waves waves = line(Fourier_line::storage(scratch, line.size, row), -1.0F, load);
        each_share<simulation_ocean_longest_side>(line.size, line.worker, [&](const uint at) { store(at, waves(at)); });
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

static inline auto sea_wave(const uint2 index, const uint side, const float size) -> float2 {
    return float2(int2(index) - metal::select(int2(0), int2(int(side)), index >= side / 2U)) * (math_tau / size);
}

static inline auto sea_gain() -> float { return float(sea_side) / float(simulation_ocean_radix); }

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
        const float2 wave = sea_wave(at, sea_side, size);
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
    const float2 wave = sea_wave(index.xy, output.get_width(), size);
    const float length = metal::length(wave);
    const auto drawn = [&] {
        const simulation_ocean_pulse pulse = simulation_ocean_pulse_of(length, sea.depth, sea.tension);
        const float share = simulation_ocean_shared(size, index.z > 0U ? sea.sizes[index.z - 1U] : 0.0F, side, length);
        const float gain = gain_at(sea, math_tau / length);
        const float density = fold(Steps<1U + simulation_ocean_most_swells>(sea.count), 0.0F, [&](const uint at, const float held) {
            const simulation_ocean_system system = sea.systems[at];
            const float2 heading(system.heading);
            const float angle = metal::precise::atan2(wedge(heading, wave), metal::dot(heading, wave));
            return held + simulation_ocean_density(system, length, pulse) * simulation_ocean_directed(simulation_ocean_narrowing(system, pulse.omega), system.opposing, angle);
        });
        const float deviation = gain * M_PI_F / size * metal::sqrt(share * density);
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
    const auto load = [&](const uint column) {
        return Sea_waves::read(spectrum, uint2(column, index.y), band, moment.sizes[band]).planes(float2(moment.time), moment.choppiness, index.z % effect_water_band_planes != 0U);
    };
    Transform{{sea_side, {local.x, lanes.x}}, scratch}(local.y, load, [&](const uint column, const float4 value) { output.write(sea_gain() * value, uint2(column, index.y), index.z); });
}

[[kernel]] void simulation_ocean_columns(metal::texture2d_array<float, metal::access::read_write> maps [[texture(0)]],
    threadgroup float4* const scratch [[threadgroup(0)]],
    const uint3 local [[thread_position_in_threadgroup]],
    const uint3 lanes [[threads_per_threadgroup]]) {
    const uint3 index = grid_index();
    Transform{{sea_side, {local.x, lanes.x}}, scratch}(
        local.y, [&](const uint row) { return maps.read(uint2(index.y, row), index.z); }, [&](const uint row, const float4 value) { maps.write(value / sea_gain(), uint2(index.y, row), index.z); });
}

[[kernel]] void simulation_foam_advance(metal::texture2d_array<uint, metal::access::write> output [[texture(0)]],
    const metal::texture2d_array<uint, metal::access::read> before [[texture(1)]],
    const metal::texture2d_array<float> waves [[texture(2)]],
    constant simulation_foam_step& step [[buffer(0)]]) {
    constexpr uint gone = effect_water_foam_gone;
    const uint3 index = grid_index();
    const uint side = output.get_width();
    const effect_water_bands bands = step.bands;
    const Water_window window{step.window, bands.tile};
    const float2 place = window.place(index.xy, index.z, side);
    const float squeeze = Water_surface{waves, bands}.relief(place, window.size(index.z) / float(side)).squeeze();
    const auto kept = [&] {
        const Water_window earlier{step.before, bands.tile};
        const float2 left = earlier.folded(place - float2(step.drifted));
        const uint ring = metal::max(index.z, earlier.ring(left));
        return ring < earlier.held.rings ? earlier.age(before, int2(metal::rint(earlier.cell(left, ring, before.get_width()))), ring) + step.aged : gone;
    };
    const uint old = metal::is_null_texture(before) ? gone : kept();
    output.write(uint4(metal::min3(effect_water_foam_age(metal::smoothstep(step.breaking.x, step.breaking.y, squeeze)), old, gone)), index.xy, index.z);
}
