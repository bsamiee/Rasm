#include <limits>

#include "graphics/effects/simulation/simulation.hpp"

using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Pass;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::simulation::furnished;
using graphics::simulation::reported;
using graphics::simulation::textures;
using graphics::simulation::valid;

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_ocean {
    simulation_library library;
    ocean_sea sea;
    id<MTLTexture> spectrum;
    id<MTLTexture> waves;
    id<MTLTexture> draft;
    std::array<id<MTLTexture> _Nullable, 2> foam{};
    std::optional<double> foamed{};
    bool drawn{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto texture_array(MTLPixelFormat format, std::size_t side, std::size_t slices) -> Shape {
    return {.format = format, .extent = {.width = side, .height = side, .depth = 1U}, .slices = slices, .type = MTLTextureType2DArray};
}

auto array_extent(id<MTLTexture> target) -> MTLSize { return {.width = target.width, .height = target.height, .depth = target.arrayLength}; }

auto fft_pass(std::string kernel, std::vector<id<MTLTexture> _Nullable> maps, std::vector<Argument> arguments = {}) -> Pass {
    constexpr auto lanes_in_group = 32UZ;
    const auto side = maps.front().width;
    const auto lanes = side / ocean_radix;
    const auto lines = std::clamp(lanes_in_group / lanes, 1UZ, side);
    return {
        .kernel = {.name = std::move(kernel), .constants = {{.index = ocean_constant_side, .value = static_cast<std::uint32_t>(side)}}},
        .grid = {.width = lanes, .height = side, .depth = maps.front().arrayLength},
        .textures = std::move(maps),
        .arguments = std::move(arguments),
        .group = MTLSize{.width = lanes, .height = lines, .depth = 1U},
        .scratch = 2U * side * lines * sizeof(simd_float4),
        .partition = graphics::scheduling::Axes::yz
    };
}

}

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_ocean_create(simulation_library* library, const ocean_sea* sea, uint32_t side, simulation_ocean** ocean, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const std::array sizes{sea->sizes.x, sea->sizes.y, sea->sizes.z};
        const std::array positive{sizes[0], sea->fetch, sea->depth, sea->minimum_wind_speed, sea->peak_enhancement};
        const bool sound =
            std::ranges::all_of(positive, [](float value) static { return value > 0.0F && std::isfinite(value); }) && std::isfinite(sizes[2]) && std::isfinite(sea->wind.x + sea->wind.y);
        const auto maps = texture_array(MTLPixelFormatRGBA16Float, side, ocean_maps);
        return valid({
                         {.holds = std::has_single_bit(side) && side >= ocean_radix && side <= ocean_longest_side,
                             .reason = std::format("an ocean has a power of 2 from {} to {} waves along a side", +ocean_radix, +ocean_longest_side)},
                         {.holds = sound && sizes[0] < sizes[1] && sizes[1] < sizes[2], .reason = "a sea has bands of growing size, and a fetch, depth and least wind above zero"},
                     })
            .and_then([&] { return textures(library->device(), std::array{texture_array(MTLPixelFormatRGBA32Float, side, ocean_bands), maps, maps}); })
            .transform([&](const auto& made) {
                *ocean = std::make_unique<simulation_ocean>(simulation_ocean{.library = *library, .sea = *sea, .spectrum = made[0], .waves = made[1], .draft = made[2]}).release();
            });
    });
}

auto simulation_ocean_advance(simulation_ocean* ocean, double time, float choppiness, const simulation_foam* _Nullable foam, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto crests = texture_array(MTLPixelFormatR16Float, ocean->waves.width, ocean_bands);
        const auto advanced = [&] {
            const auto whole = static_cast<float>(time);
            const ocean_motion motion{.sizes = ocean->sea.sizes, .time = {whole, static_cast<float>(time - static_cast<double>(whole))}, .choppiness = choppiness};
            std::vector passes{
                Pass{
                    .kernel = {.name = "ocean_spectrum"},
                    .grid = ocean->drawn ? MTLSize{} : array_extent(ocean->spectrum),
                    .textures = {ocean->spectrum},
                    .arguments = {{.slot = 0U, .value = bytes(ocean->sea)}}
                },
                fft_pass("ocean_rows", {ocean->draft, ocean->spectrum}, {{.slot = 0U, .value = bytes(motion)}}),
                fft_pass("ocean_columns", {ocean->draft})
            };
            const auto foaming = [&](const simulation_foam& whitening) {
                const auto elapsed = ocean->foamed.transform([&](double before) { return time - before; });
                const bool kept = elapsed && *elapsed >= 0.0 && whitening.half_life > 0.0F;
                const auto passed = kept ? *elapsed : 0.0;
                const auto drift = [&](float speed) { return static_cast<float>(static_cast<double>(speed) * passed); };
                const ocean_crests spread{
                    .sizes = ocean->sea.sizes,
                    .displacement = {drift(whitening.drift.x), drift(whitening.drift.y)},
                    .breaking = whitening.breaking,
                    .retention = kept ? static_cast<float>(std::exp2(-passed / static_cast<double>(whitening.half_life))) : 0.0F
                };
                return Pass{
                    .kernel = {.name = "ocean_foam"},
                    .grid = array_extent(ocean->foam[1]),
                    .textures = {ocean->foam[1], ocean->draft, kept ? ocean->foam[0] : nil},
                    .arguments = {{.slot = 0U, .value = bytes(spread)}}
                };
            };
            passes.append_range(target_of(foam).transform(foaming));
            auto schedule = ocean->library.schedule();
            return schedule.run(passes).and_then([&] { return schedule.finish(); }).transform([&] {
                ocean->drawn = true;
                std::ranges::swap(ocean->waves, ocean->draft);
                ocean->foam = foam != nullptr ? std::array{ocean->foam[1], ocean->foam[0]} : decltype(ocean->foam){};
                ocean->foamed = foam != nullptr ? std::optional{time} : std::nullopt;
            });
        };
        return valid({
                         {.holds = std::abs(time) <= static_cast<double>(std::numeric_limits<float>::max()) && choppiness >= 0.0F && std::isfinite(choppiness),
                             .reason = "time must fit in a float, and choppiness must be finite and nonnegative"},
                         {.holds = foam == nullptr || (foam->breaking.x < foam->breaking.y && foam->half_life >= 0.0F),
                             .reason = "foam starts below the squeeze at which it is full, and has a half life from zero up"},
                     })
            .and_then([&] { return furnished(ocean->library.device(), ocean->foam[1], foam != nullptr, crests); })
            .and_then(advanced);
    });
}

auto simulation_ocean_waves_read(const simulation_ocean* ocean) noexcept -> void* _Nullable { return ocean->drawn ? (__bridge void*)ocean->waves : nullptr; }

auto simulation_ocean_spectrum_read(const simulation_ocean* ocean) noexcept -> void* _Nullable { return ocean->drawn ? (__bridge void*)ocean->spectrum : nullptr; }

auto simulation_ocean_foam_read(const simulation_ocean* ocean) noexcept -> void* _Nullable { return ocean->foamed ? (__bridge void*)ocean->foam[0] : nullptr; }

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }
