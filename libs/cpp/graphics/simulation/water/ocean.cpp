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
#include <vector>

#include "data/parameters/vectors.h"
#include "graphics/effects/water/surface.h"
#include "graphics/scheduling/ordering.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/simulation/domain.hxx"
#include "ocean.hxx"

namespace graphics::simulation {

namespace {

using scheduling::as_role;
using scheduling::constant;
using scheduling::each_row;
using scheduling::entry_within_limits;
using scheduling::every;
using scheduling::greatest_finite;
using scheduling::least_normal;
using scheduling::Plan;
using scheduling::Record;
using scheduling::Resource;
using scheduling::within;
using scheduling::within_limits;

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto water_density = 1000.0F;
constexpr auto full_turn = 2.0F * std::numbers::pi_v<float>;

// --- [TYPES] ---------------------------------------------------------------------------

struct Slopes {
    float along{};
    float across{};

    auto turned(const packed_float2& heading) const -> packed_float3 {
        return {
            .x = along * heading.x * heading.x + across * heading.y * heading.y, .y = along * heading.y * heading.y + across * heading.x * heading.x, .z = (along - across) * heading.x * heading.y
        };
    }

    auto plus(const Slopes& other) const -> Slopes { return {.along = along + other.along, .across = across + other.across}; }

    auto scaled(float share) const -> Slopes { return {.along = share * along, .across = share * across}; }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SEA]

auto sum(const packed_float3& first, const packed_float3& second) -> packed_float3 { return {.x = first.x + second.x, .y = first.y + second.y, .z = first.z + second.z}; }

auto heading_of(float angle) -> packed_float2 { return {std::cos(angle), std::sin(angle)}; }

auto wind_sea(const simulation_ocean_sea& sea) -> simulation_ocean_system {
    constexpr auto grown = 18'000.0F;
    const auto speed = std::hypot(sea.wind.velocity.x, sea.wind.velocity.z);
    const auto fetch = std::min(shading_standard_gravity * sea.fetch / (speed * speed), grown);
    const auto young = std::min(std::log10(grown / fetch), 1.0F);
    return {
        .heading = {sea.wind.velocity.x / speed, sea.wind.velocity.z / speed},
        .peak = 22.0F * shading_standard_gravity / (speed * std::cbrt(fetch)),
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
    const auto deep = omega * omega / shading_standard_gravity;
    return deep * std::pow(-std::expm1(-std::pow(omega * std::sqrt(depth / shading_standard_gravity), 2.5F)), -0.4F);
}

auto laddered(std::span<const simulation_ocean_system> systems, const simulation_ocean_sea& sea, std::uint32_t side) -> effect_water_bands {
    constexpr auto waves_across = 6.0F;
    constexpr auto finest_share = 0.41F;
    const bool repeats = sea.tile > 0.0F;
    const auto ratio = static_cast<float>(side) / 9.0F;
    const auto step = repeats ? std::max(std::floor(ratio), 2.0F) : ratio;
    const auto rung = [&](float size) { return std::log(size) / std::log(step); };
    const auto longest = std::ranges::fold_left(systems, sea.shortest, [&](float held, const simulation_ocean_system& system) { return std::max(held, full_turn / wave_of(system.peak, sea.depth)); });
    const auto first = repeats ? rung(sea.tile) : std::ceil(rung(waves_across * longest) - 1.0e-4F);
    const auto wanted = std::ceil(first - rung(finest_share * static_cast<float>(side) * sea.shortest)) + 1.0F;
    const auto size = [&](std::uint32_t band) {
        const auto below = static_cast<float>(band);
        return repeats ? sea.tile / std::pow(step, below) : std::pow(step, first - below);
    };
    effect_water_bands bands{.count = static_cast<std::uint32_t>(std::clamp(wanted, 1.0F, float{effect_water_most_bands})), .tile = sea.tile};
    std::ranges::copy(std::views::indices(bands.count) | std::views::transform(size), std::ranges::begin(bands.sizes));
    return bands;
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
                const auto share = gain * gain * simulation_ocean_shared(sizes[band], band > 0U ? sizes[band - 1U] : 0.0F, width, wave);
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
    bands.whitecaps = std::min(1.0F, 3.84e-6F * std::pow(speed, 3.41F));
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

auto checked(const simulation_ocean_frame& frame) -> std::expected<void, scheduling_refusal> {
    const auto& sea = frame.sea;
    const auto power = static_cast<double>(std::bit_floor(frame.side));
    const auto longer = [&](const auto& gain, std::uint32_t row) {
        const auto before = row > 1U ? double{std::span{sea.gains}[row - 2U].wavelength} : least_normal;
        return every(entry_within_limits<&simulation_ocean_sea::gains>(gain, row), within("sea.gains.wavelength", double{gain.wavelength}, before, greatest_finite, row));
    };
    return every(
        within_limits(frame, frame.side, frame.time, sea.fetch, sea.depth, sea.peak_enhancement, sea.narrowness, sea.opposing, sea.tension, sea.choppiness, sea.shortest, sea.repeat, sea.tile),
        within("side", frame.side, power, power),
        within("sea.wind.velocity", double{std::hypot(sea.wind.velocity.x, sea.wind.velocity.z)}, 0.0, greatest_finite),
        within("sea.swell_count", sea.swell_count, 0U, +simulation_ocean_most_swells),
        within("sea.gain_count", sea.gain_count, 0U, +simulation_ocean_most_gains))
        .and_then([&] {
            return each_row(std::span{sea.swells}.first(sea.swell_count),
                [](const simulation_ocean_swell& swell, std::uint32_t row) static { return entry_within_limits<&simulation_ocean_sea::swells>(swell, row); });
        })
        .and_then([&] { return each_row(std::span{sea.gains}.first(sea.gain_count), longer); });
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
    const Fourier_grid grid{.length = side, .rows = side, .planes = planes, .radix = simulation_ocean_radix};
    const auto maps = plan.result(role, {.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba16_float, .extent = {side, side, planes}});
    const std::vector constants{constant(simulation_ocean_constant_side, side), constant(simulation_ocean_constant_moving, role == simulation_ocean_role_motion)};
    grid.transform(plan, "simulation_ocean_rows", maps, spectrum, {.records = {Record{moment}}, .constants = constants});
    grid.transform(plan, "simulation_ocean_columns", maps, maps, {.constants = constants});
}

auto advanced(const simulation_foam_frame& frame) -> simulation_foam_step {
    constexpr auto gone = double{effect_water_foam_gone};
    const auto& foam = frame.foam;
    const auto steps = [&](double moment) { return std::floor(moment * double{effect_water_foam_half_life} / double{foam.half_life}); };
    return {
        .window = simulation_foam_window(&foam, &frame.bands, frame.side, frame.time),
        .before = frame.before,
        .bands = frame.bands,
        .foam = foam,
        .domain = frame.domain,
        .interval = frame.interval,
        .turn = std::bit_cast<std::uint32_t>(static_cast<float>(frame.time)),
        .drifted = {frame.interval * foam.drift.x, frame.interval * foam.drift.y},
        .aged = static_cast<std::uint32_t>(foam.half_life > 0.0F ? std::min(steps(frame.time) - steps(frame.time - double{frame.interval}), gone) : gone)
    };
}

auto planned(const simulation_foam_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    const auto& foam = frame.foam;
    return every(within_limits(frame, frame.side, foam.half_life, frame.time, frame.interval),
        within("foam.window.rings", foam.window.rings, 1.0, effect_water_most_rings),
        within("foam.window.size", double{foam.window.size}, least_normal, greatest_finite),
        within_limits(frame, foam))
        .and_then([&] { return checked_bands(frame.bands); })
        .transform([&] {
            constexpr auto remembered = (double{effect_water_foam_gone} + 1.0) / double{effect_water_foam_half_life};
            const auto step = advanced(frame);
            Plan plan{request, simulation_foam_role_age};
            const scheduling_resource rings{
                .kind = scheduling_resource_kind_planes, .format = scheduling_format_r16_uint, .role = simulation_foam_role_age, .extent = {frame.side, frame.side, step.window.rings}
            };
            const auto history = frame.interval > 0.0F ? remembered * double{foam.half_life} / double{frame.interval} : 0.0;
            const auto kept = [&](simulation_foam_role role, const scheduling_resource& content) { return plan.kept(role, scheduling::forgetting(as_role(role, content), history)); };
            const auto age = kept(simulation_foam_role_age, rings);
            const auto bands = [&](simulation_foam_role role, std::uint32_t planes) {
                return plan.supplied(role, {.kind = scheduling_resource_kind_planes, .extent = {1U, 1U, planes * frame.bands.count}});
            };
            const std::array cells{frame.side, frame.side, 1U};
            const auto volume = grid_of(scheduling_format_rgba32_float, cells);
            const auto current = kept(simulation_foam_role_current, volume);
            const auto release = kept(simulation_foam_role_release, volume);
            const Record record{step};
            const auto contacts = [&] {
                const auto count = foam.capacity;
                const auto parcels = kept(simulation_foam_role_particles, scheduling::buffer(std::uint64_t{count} * sizeof(simulation_particle)));
                const auto pairs = plan.scratch(scheduling::pairs(count));
                const auto before = parcels.previous != Resource::none ? parcels.previous : plan.scratch(scheduling::buffer(std::uint64_t{count} * sizeof(simulation_particle), true));
                plan.update({.function = "simulation_foam_flight", .grid = {count, 1U, 1U}, .cut = scheduling_axis_flags_x},
                    std::array{parcels.next, pairs},
                    {.resources = {before, current.previous, release.previous}, .records = {record}},
                    scheduling_access_written);
                const auto ordered = scheduling::indexed(plan, pairs, {.capacity = count, .buckets = frame.side * frame.side});
                const auto contact = kept(simulation_foam_role_contacts, volume);
                run(plan, "simulation_foam_contacts", cells, {contact.next}, {.resources = {ordered.sorted, ordered.starts, parcels.next}, .records = {record}});
                return contact.next;
            };
            const auto landed = foam.capacity > 0U ? contacts() : Resource::none;
            const auto shallow = plan.supplied(simulation_foam_role_shallow, grid_of(scheduling_format_any, {1U, 1U, 1U}));
            const auto liquid = plan.supplied(simulation_foam_role_liquid, grid_of(scheduling_format_any, {1U, 1U, 1U}));
            const auto relief = plan.scratch({.kind = scheduling_resource_kind_planes, .format = scheduling_format_rgba32_float, .extent = {frame.side, frame.side, step.window.rings}});
            const auto marks = plan.scratch({.kind = scheduling_resource_kind_planes, .format = scheduling_format_rg32_float, .extent = {frame.side, frame.side, step.window.rings}});
            const std::array all{frame.side, frame.side, step.window.rings};
            run(plan,
                "simulation_foam_surface",
                all,
                {relief, marks},
                {.resources = {bands(simulation_foam_role_waves, effect_water_band_planes), bands(simulation_foam_role_motion, 1U), shallow, liquid}, .records = {record}});
            run(plan, "simulation_foam_advance", all, {age.next, current.next, release.next}, {.resources = {age.previous, relief, marks, landed, current.previous}, .records = {record}});
            return plan;
        });
}

auto planned(const simulation_ocean_frame& frame, const scheduling_request& request) -> std::expected<Plan, scheduling_refusal> {
    return checked(frame).transform([&] {
        const auto systems = systems_of(frame.sea);
        const auto bands = laddered(systems, frame.sea, frame.side);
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

// --- [INTERFACE]

extern "C" auto simulation_ocean_bands(const simulation_ocean_sea* sea, std::uint32_t side) noexcept -> effect_water_bands {
    const auto systems = systems_of(*sea);
    return sloped(laddered(systems, *sea, side), systems, *sea, side);
}

extern "C" auto simulation_ocean_plan(const simulation_ocean_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

extern "C" auto simulation_foam_window(const simulation_foam* foam, const effect_water_bands* bands, std::uint32_t side, double time) noexcept -> effect_water_window {
    const auto asked = bands->tile > 0.0F ? effect_water_window{.center = {}, .size = bands->tile, .rings = 1U} : foam->window;
    const auto cell = std::ldexp(double{asked.size}, static_cast<int>(asked.rings) - 1) / side;
    const auto placed = [&](float center, float drift) {
        const auto carried = std::fmod(double{drift} * time, cell);
        return static_cast<float>(carried + cell * std::round((double{center} - carried) / cell));
    };
    return {.center = {placed(asked.center.x, foam->drift.x), placed(asked.center.y, foam->drift.y)}, .size = asked.size, .rings = asked.rings};
}

extern "C" auto simulation_foam_plan(const simulation_foam_frame* frame, const scheduling_request* request, void* storage, std::size_t size, scheduling_refusal* refusal) noexcept -> std::size_t {
    return scheduling::stated([&] { return planned(*frame, *request); }, storage, size, refusal);
}

}
