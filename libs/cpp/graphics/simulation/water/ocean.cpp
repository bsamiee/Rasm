#include "ocean.h"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <iterator>
#include <limits>
#include <numbers>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hpp"

namespace graphics::simulation {

namespace {

using scheduling::as_role;
using scheduling::each_row;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto gravity = 9.80665F;
constexpr auto water_density = 1000.0F;
constexpr auto full_turn = 2.0F * std::numbers::pi_v<float>;

// --- [TYPES] ---------------------------------------------------------------------------

struct Slopes {
    float along{};
    float across{};

    auto turned(const packed_float2& heading) const -> packed_float3 {
        return {along * heading.x * heading.x + across * heading.y * heading.y, along * heading.y * heading.y + across * heading.x * heading.x, (along - across) * heading.x * heading.y};
    }

    auto plus(const Slopes& other) const -> Slopes { return {.along = along + other.along, .across = across + other.across}; }

    auto scaled(float share) const -> Slopes { return {.along = share * along, .across = share * across}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEA]

auto sum(const packed_float3& first, const packed_float3& second) -> packed_float3 { return {first.x + second.x, first.y + second.y, first.z + second.z}; }

auto heading_of(float angle) -> packed_float2 { return {std::cos(angle), std::sin(angle)}; }

auto wind_sea(const simulation_ocean_sea& sea) -> simulation_ocean_system {
    constexpr auto grown = 18'000.0F;
    const auto speed = std::hypot(sea.wind.velocity.x, sea.wind.velocity.z);
    const auto fetch = std::min(gravity * sea.fetch / (speed * speed), grown);
    const auto young = std::min(std::log10(grown / fetch), 1.0F);
    return {
        .heading = {sea.wind.velocity.x / speed, sea.wind.velocity.z / speed},
        .peak = 22.0F * gravity / (speed * std::cbrt(fetch)),
        .level = 0.076F * std::pow(fetch, -0.22F),
        .gathering = std::pow(sea.peak_enhancement, young),
        .deviation = 0.0F,
        .narrowing = sea.narrowness,
        .opposing = sea.opposing
    };
}

auto arrived(const simulation_ocean_swell& swell) -> simulation_ocean_system {
    constexpr auto bell_deviation = 0.9068997F;
    const auto deviation = swell.height / 4.0F;
    const auto peak = full_turn / swell.period;
    return {
        .heading = heading_of(swell.heading),
        .peak = peak,
        .level = deviation * deviation,
        .gathering = 0.0F,
        .deviation = swell.irregularity * peak,
        .narrowing = bell_deviation / swell.spread,
        .opposing = 1.0F
    };
}

auto systems_of(const simulation_ocean_sea& sea) -> std::vector<simulation_ocean_system> {
    constexpr auto still = 0.1F;
    auto systems = std::hypot(sea.wind.velocity.x, sea.wind.velocity.z) > still ? std::vector{wind_sea(sea)} : std::vector<simulation_ocean_system>{};
    const auto rises = [](const simulation_ocean_swell& swell) static { return swell.height > 0.0F; };
    systems.append_range(std::span{sea.swells}.first(sea.swell_count) | std::views::filter(rises) | std::views::transform(arrived));
    return systems;
}

auto gain_at(const simulation_ocean_sea& sea, float wavelength) -> float {
    const auto gains = std::span{sea.gains}.first(sea.gain_count);
    const auto next = static_cast<std::size_t>(std::distance(gains.begin(), std::ranges::upper_bound(gains, wavelength, {}, &simulation_ocean_gain::wavelength)));
    return gains.empty() ? 1.0F : simulation_ocean_gain_between(gains[std::max(next, 1UZ) - 1U], gains[std::min(next, gains.size() - 1U)], wavelength);
}

// --- [BANDS]

auto wave_of(float omega, float depth) -> float {
    const auto deep = omega * omega / gravity;
    return deep * std::pow(-std::expm1(-std::pow(omega * std::sqrt(depth / gravity), 2.5F)), -0.4F);
}

auto laddered(std::span<const simulation_ocean_system> systems, const simulation_ocean_sea& sea, std::uint32_t side) -> effect_water_bands {
    constexpr auto waves_across = 6.0F;
    constexpr auto finest_share = 0.41F;
    const auto step = static_cast<float>(side) / 9.0F;
    const auto rung = [&](float size) { return std::ceil(std::log(size) / std::log(step) - 1.0e-4F); };
    const auto longest = std::ranges::fold_left(systems, sea.shortest, [&](float held, const simulation_ocean_system& system) { return std::max(held, full_turn / wave_of(system.peak, sea.depth)); });
    const auto first = rung(waves_across * longest);
    const auto last = std::floor(std::log(finest_share * static_cast<float>(side) * sea.shortest) / std::log(step));
    effect_water_bands bands{.count = static_cast<std::uint32_t>(std::clamp(first - last + 1.0F, 1.0F, float{effect_water_most_bands}))};
    std::ranges::copy(std::views::indices(bands.count) | std::views::transform([&](std::uint32_t band) { return std::pow(step, first - static_cast<float>(band)); }), std::ranges::begin(bands.sizes));
    return bands;
}

auto share_of(const effect_water_bands& bands, std::uint32_t band, float side, float wave) -> float {
    const std::span sizes{bands.sizes};
    return std::max(simulation_ocean_resolved(sizes[band], side, wave) - (band > 0U ? simulation_ocean_resolved(sizes[band - 1U], side, wave) : 0.0F), 0.0F);
}

auto turned_by(const simulation_ocean_system& system, float omega) -> Slopes {
    constexpr auto angles = 24U;
    const auto narrowing = simulation_ocean_narrowing(system, omega);
    const auto met = std::ranges::fold_left(std::views::indices(angles), Slopes{}, [&](const Slopes& held, std::uint32_t at) {
        const auto angle = std::numbers::pi_v<float> * (static_cast<float>(at) + 0.5F) / float{angles};
        const auto density = simulation_ocean_directed(narrowing, system.opposing, angle);
        return held.plus(Slopes{.along = std::cos(angle) * std::cos(angle), .across = std::sin(angle) * std::sin(angle)}.scaled(density));
    });
    return met.scaled(1.0F / (met.along + met.across));
}

auto sloped(effect_water_bands bands, std::span<const simulation_ocean_system> systems, const simulation_ocean_sea& sea, std::uint32_t side) -> effect_water_bands {
    constexpr auto steps = 160U;
    const auto width = static_cast<float>(side);
    const std::span sizes = std::span{bands.sizes}.first(bands.count);
    const auto longest = full_turn / sizes.front();
    const auto octaves = std::log(std::numbers::pi_v<float> * width / sizes.back() / longest) / float{steps};
    Slopes raised{};
    std::ranges::for_each(std::views::indices(steps), [&](std::uint32_t at) {
        const auto wave = longest * std::exp(octaves * (static_cast<float>(at) + 0.5F));
        const auto pulse = simulation_ocean_pulse_of(wave, sea.depth, sea.tension / water_density);
        const auto gain = gain_at(sea, full_turn / wave);
        std::ranges::for_each(systems, [&](const simulation_ocean_system& system) {
            const auto risen = simulation_ocean_density(system, wave, pulse) * wave * wave * octaves;
            const auto slopes = turned_by(system, pulse.omega).scaled(risen * wave * wave);
            std::ranges::for_each(std::views::indices(bands.count), [&](std::uint32_t band) {
                const auto share = gain * gain * share_of(bands, band, width, wave);
                auto& held = std::span{bands.slopes}[band];
                auto& height = std::span{bands.heights}[band];
                held = sum(held, slopes.scaled(share).turned(system.heading));
                height = std::hypot(height, std::sqrt(share * risen));
            });
            raised = raised.plus(slopes.scaled(system.gathering > 0.0F ? simulation_ocean_resolved(sizes.back(), width, wave) : 0.0F));
        });
    });
    const auto speed = std::hypot(sea.wind.velocity.x, sea.wind.velocity.z);
    const Slopes measured{.along = 0.00316F * speed, .across = 0.003F * std::min(speed, 1.0F) + 0.00192F * speed};
    const Slopes left{.along = std::max(measured.along - raised.along, 0.0F), .across = std::max(measured.across - raised.across, 0.0F)};
    const auto windward = std::ranges::find_if(systems, [](const simulation_ocean_system& system) static { return system.gathering > 0.0F; });
    bands.finer = windward != systems.end() ? left.turned(windward->heading) : packed_float3{};
    return bands;
}

// --- [REFUSALS]

auto checked_bands(const effect_water_bands& bands) -> std::expected<void, scheduling_refusal> {
    const std::span sizes{bands.sizes};
    return within("bands.count", bands.count, 0.0, effect_water_most_bands).and_then([&] {
        return each_row(sizes.first(bands.count), [&](float size, std::uint32_t row) { return within("bands.sizes", double{size}, least_normal, row > 1U ? double{sizes[row - 2U]} : 1.0e6, row); });
    });
}

auto checked_sea(const simulation_ocean_sea& sea) -> std::expected<void, scheduling_refusal> {
    const auto positive = [](const char* control, float value, std::uint32_t row = 0U) static { return within(control, double{value}, least_normal, greatest_finite, row); };
    const auto periodic = [&](const auto& swell, std::uint32_t row) {
        return positive("sea.swells.period", swell.period, row).and_then([&] { return positive("sea.swells.spread", swell.spread, row); }).and_then([&] {
            return positive("sea.swells.irregularity", swell.irregularity, row);
        });
    };
    const auto longer = [&](const auto& gain, std::uint32_t row) {
        return within("sea.gains.wavelength", double{gain.wavelength}, row > 1U ? double{std::span{sea.gains}[row - 2U].wavelength} : least_normal, greatest_finite, row);
    };
    return within("sea.wind.velocity", double{std::hypot(sea.wind.velocity.x, sea.wind.velocity.z)}, 0.0, greatest_finite)
        .and_then([&] { return positive("sea.fetch", sea.fetch); })
        .and_then([&] { return positive("sea.depth", sea.depth); })
        .and_then([&] { return positive("sea.shortest", sea.shortest); })
        .and_then([&] {
            return every(within("sea.peak_enhancement", double{sea.peak_enhancement}, 1.0, greatest_finite),
                within("sea.choppiness", double{sea.choppiness}, 0.0, greatest_finite),
                within("sea.repeat", double{sea.repeat}, 0.0, greatest_finite),
                within("sea.swell_count", sea.swell_count, 0.0, simulation_ocean_most_swells));
        })
        .and_then([&] { return each_row(std::span{sea.swells}.first(sea.swell_count), periodic); })
        .and_then([&] { return within("sea.gain_count", sea.gain_count, 0.0, simulation_ocean_most_gains); })
        .and_then([&] { return each_row(std::span{sea.gains}.first(sea.gain_count), longer); });
}

auto checked(const simulation_ocean_frame& frame) -> std::expected<void, scheduling_refusal> {
    const auto power = static_cast<double>(std::bit_floor(frame.side));
    return every(within("side", frame.side, simulation_ocean_radix, simulation_ocean_longest_side), within("side", frame.side, power, power), within("time", frame.time, -1.0e9, 1.0e9))
        .and_then([&] { return checked_sea(frame.sea); })
        .and_then([&] { return checked_bands(frame.bands); });
}

// --- [PASS_ORDER]

auto spectra_of(const simulation_ocean_sea& sea, const effect_water_bands& bands, std::span<const simulation_ocean_system> systems) -> simulation_ocean_spectra {
    simulation_ocean_spectra spectra{
        .depth = sea.depth,
        .tension = sea.tension / water_density,
        .repeat = sea.repeat > 0.0F ? full_turn / sea.repeat : 0.0F,
        .count = static_cast<std::uint32_t>(systems.size()),
        .gain_count = sea.gain_count,
        .seed = sea.seed
    };
    std::ranges::copy(systems, std::ranges::begin(spectra.systems));
    std::ranges::copy(std::span{sea.gains}.first(sea.gain_count), std::ranges::begin(spectra.gains));
    std::ranges::copy(std::span{bands.sizes}.first(bands.count), std::ranges::begin(spectra.sizes));
    return spectra;
}

auto moment_of(const simulation_ocean_frame& frame, const effect_water_bands& bands) -> simulation_ocean_moment {
    const auto whole = static_cast<float>(frame.time);
    simulation_ocean_moment moment{.time = {whole, static_cast<float>(frame.time - double{whole})}, .choppiness = frame.sea.choppiness};
    std::ranges::copy(std::span{bands.sizes}.first(bands.count), std::ranges::begin(moment.sizes));
    return moment;
}

auto raise(Plan& plan, simulation_ocean_role role, std::uint32_t side, std::uint32_t planes, Resource spectrum, const simulation_ocean_moment& moment) -> void {
    constexpr auto threads = 32U;
    const auto lanes = side / simulation_ocean_radix;
    const auto lines = std::clamp(threads / lanes, 1U, side);
    const auto maps = plan.result(role, {.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba16_float, .extent = {side, side, planes}});
    const std::array constants{
        scheduling_constant{.index = simulation_ocean_constant_side, .value = side, .type = scheduling_constant_type_uint},
        scheduling_constant{.index = simulation_ocean_constant_moving, .value = role == simulation_ocean_role_motion ? 1U : 0U, .type = scheduling_constant_type_bool}
    };
    const auto pass = [&](const char* function) {
        return scheduling_pass{
            .function = function,
            .constants = constants.data(),
            .constant_count = constants.size(),
            .grid = {lanes, side, planes},
            .group = {lanes, lines, 1U},
            .cut = static_cast<scheduling_axis_flags>(scheduling_axis_flags_y | scheduling_axis_flags_z)
        };
    };
    const auto bound = [](std::uint32_t slot, Resource resource, scheduling_access access) static {
        return scheduling_argument{.kind = scheduling_argument_kind_texture, .slot = slot, .resource = std::to_underlying(resource), .access = access};
    };
    const scheduling_argument scratch{.kind = scheduling_argument_kind_memory, .size = std::uint64_t{2} * side * lines * sizeof(packed_float4)};
    plan.add(pass("simulation_ocean_rows"), {bound(0U, maps, scheduling_access_written), bound(1U, spectrum, scheduling_access_read), scratch}, {.records = {Record{moment}}});
    plan.add(pass("simulation_ocean_columns"), {bound(0U, maps, scheduling_access_updated), scratch});
}

auto planned(const simulation_foam_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& foam = frame.foam;
    return every(within("side", frame.side, 1.0, 4096.0),
        within("foam.window.rings", foam.window.rings, 1.0, effect_water_most_rings),
        within("foam.window.size", double{foam.window.size}, least_normal, greatest_finite),
        within("foam.breaking.y", double{foam.breaking.y}, double{std::nextafter(foam.breaking.x, std::numeric_limits<float>::max())}, greatest_finite),
        within("foam.half_life", double{foam.half_life}, 0.0, greatest_finite))
        .and_then([&] { return checked_bands(frame.bands); })
        .transform([&] {
            Plan plan{request, simulation_foam_role_cover};
            const auto cover = plan.kept(
                0U, {.kind = scheduling_resource_kind_planes, .format = scheduling_format_r16_float, .role = simulation_foam_role_cover, .extent = {frame.side, frame.side, foam.window.rings}});
            const auto waves = plan.supplied(simulation_foam_role_waves, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, effect_water_band_planes * frame.bands.count}});
            plan.update({.function = "simulation_foam_advance", .grid = {frame.side, frame.side, foam.window.rings}, .cut = scheduling_axis_flags_all},
                cover.next,
                {.resources = {cover.previous, waves}, .records = {Record{frame}}},
                scheduling_access_written);
            return plan;
        });
}

auto planned(const simulation_ocean_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return checked(frame).transform([&] {
        const auto systems = systems_of(frame.sea);
        const auto bands = frame.bands.count > 0U ? frame.bands : laddered(systems, frame.sea, frame.side);
        Plan plan{request, simulation_ocean_role_waves};
        const scheduling_resource amplitudes{.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba32_float, .extent = {frame.side, frame.side, bands.count}};
        const auto spectrum = plan.prepared(simulation_ocean_role_spectrum, amplitudes, [&](Plan& apart) {
            return apart.run({.function = "simulation_ocean_spectrum", .grid = {0U, 0U, bands.count}},
                as_role(simulation_ocean_role_spectrum, amplitudes),
                {.records = {Record{spectra_of(frame.sea, bands, systems)}}});
        });
        const auto moment = moment_of(frame, bands);
        raise(plan, simulation_ocean_role_waves, frame.side, effect_water_band_planes * bands.count, spectrum, moment);
        raise(plan, simulation_ocean_role_motion, frame.side, bands.count, spectrum, moment);
        return plan;
    });
}

}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_ocean_bands(const simulation_ocean_sea* sea, std::uint32_t side) noexcept -> effect_water_bands {
    const auto systems = graphics::simulation::systems_of(*sea);
    return graphics::simulation::sloped(graphics::simulation::laddered(systems, *sea, side), systems, *sea, side);
}

auto simulation_ocean_plan(const simulation_ocean_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*frame, *request); }, storage, size, refusal);
}

auto simulation_foam_plan(const simulation_foam_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return graphics::scheduling::stated([&] { return graphics::simulation::planned(*frame, *request); }, storage, size, refusal);
}
