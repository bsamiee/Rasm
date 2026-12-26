#include "graphics/effects/simulation/simulation.hpp"

using graphics::scheduling::bytes;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::simulation::reported;
using graphics::simulation::valid;

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_ocean {
    simulation_library library;
    ocean_sea sea;
    id<MTLTexture> spectrum;
    id<MTLTexture> rows;
    id<MTLTexture> waves;
    std::array<id<MTLTexture> _Nullable, 2> foam{};
    std::optional<double> foamed{};
    bool drawn{};
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto layered(MTLPixelFormat format, std::size_t side, std::size_t slices) -> Shape {
    return {.format = format, .extent = {.width = side, .height = side, .depth = 1U}, .slices = slices, .type = MTLTextureType2DArray};
}

auto over(id<MTLTexture> target) -> MTLSize { return {.width = target.width, .height = target.height, .depth = target.arrayLength}; }

auto transform(std::string kernel, id<MTLTexture> output, id<MTLTexture> input) -> Pass {
    constexpr auto lanes_in_group = 32UZ;
    const auto side = output.width;
    const auto lanes = side / ocean_radix;
    const auto lines = std::clamp(lanes_in_group / lanes, 1UZ, side);
    return {
        .kernel = {.name = std::move(kernel), .constants = {{.index = ocean_constant_side, .value = static_cast<std::uint32_t>(side)}}},
        .grid = {.width = lanes, .height = side, .depth = output.arrayLength},
        .textures = {output, input},
        .group = MTLSize{.width = lanes, .height = lines, .depth = 1U},
        .scratch = 2U * side * lines * sizeof(simd_float4)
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
        const auto made = [&](MTLPixelFormat format, std::size_t slices) { return texture(library->device(), layered(format, side, slices)); };
        return valid({
                         {.holds = std::has_single_bit(side) && side >= ocean_radix && side <= ocean_longest_side,
                             .reason = std::format("an ocean has a power of 2 from {} to {} waves along a side", +ocean_radix, +ocean_longest_side)},
                         {.holds = sound && sizes[0] < sizes[1] && sizes[1] < sizes[2], .reason = "a sea has bands of growing size, and a fetch, depth and least wind above zero"},
                     })
            .and_then([&] { return made(MTLPixelFormatRGBA32Float, ocean_bands); })
            .and_then([&](id<MTLTexture> spectrum) {
                return made(MTLPixelFormatRGBA16Float, ocean_maps).and_then([&](id<MTLTexture> rows) {
                    return made(MTLPixelFormatRGBA16Float, ocean_maps).transform([&](id<MTLTexture> waves) {
                        *ocean = std::make_unique<simulation_ocean>(simulation_ocean{.library = *library, .sea = *sea, .spectrum = spectrum, .rows = rows, .waves = waves}).release();
                    });
                });
            });
    });
}

auto simulation_ocean_advance(simulation_ocean* ocean, double time, float choppiness, const simulation_foam* _Nullable foam, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        const auto grown = [&](id<MTLTexture> _Nullable __strong& held) {
            return foam != nullptr && held == nil
                       ? texture(ocean->library.device(), layered(MTLPixelFormatR16Float, ocean->waves.width, ocean_bands)).transform([&](id<MTLTexture> made) { held = made; })
                       : std::expected<void, Failure>{};
        };
        const auto advanced = [&] {
            const auto whole = static_cast<float>(time);
            const ocean_motion motion{.sizes = ocean->sea.sizes, .time = {whole, static_cast<float>(time - static_cast<double>(whole))}, .choppiness = choppiness};
            auto rows = transform("ocean_rows", ocean->rows, ocean->spectrum);
            rows.arguments = {{.slot = 0U, .value = bytes(motion)}};
            std::vector<Pass> passes{};
            passes.insert(passes.end(),
                ocean->drawn ? 0U : 1U,
                Pass{.kernel = {.name = "ocean_spectrum"}, .grid = over(ocean->spectrum), .textures = {ocean->spectrum}, .arguments = {{.slot = 0U, .value = bytes(ocean->sea)}}});
            passes.append_range(std::array{rows, transform("ocean_columns", ocean->waves, ocean->rows)});
            const auto foaming = [&](const simulation_foam& whitening) {
                const auto elapsed = ocean->foamed.transform([&](double before) { return time - before; });
                const bool kept = elapsed && *elapsed >= 0.0 && whitening.half_life > 0.0F;
                const auto passed = kept ? static_cast<float>(*elapsed) : 0.0F;
                const ocean_crests crests{
                    .sizes = ocean->sea.sizes,
                    .displacement = {whitening.drift.x * passed, whitening.drift.y * passed},
                    .breaking = whitening.breaking,
                    .retention = kept ? std::exp2(-passed / whitening.half_life) : 0.0F
                };
                return Pass{
                    .kernel = {.name = "ocean_foam"}, .grid = over(ocean->foam[1]), .textures = {ocean->foam[1], ocean->waves, ocean->foam[0]}, .arguments = {{.slot = 0U, .value = bytes(crests)}}
                };
            };
            passes.append_range(target_of(foam).transform(foaming));
            auto schedule = ocean->library.schedule();
            return schedule.run(passes).and_then([&] { return schedule.finish(); }).transform([&] {
                ocean->drawn = true;
                std::ranges::swap(ocean->foam[0], ocean->foam[foam != nullptr ? 1U : 0U]);
                ocean->foamed = foam != nullptr ? std::optional{time} : std::nullopt;
            });
        };
        return valid({
                         {.holds = std::isfinite(time) && choppiness >= 0.0F && std::isfinite(choppiness), .reason = "a time is finite, and choppiness a number from zero up"},
                         {.holds = foam == nullptr || (foam->breaking.x < foam->breaking.y && foam->half_life >= 0.0F),
                             .reason = "foam starts below the squeeze at which it is full, and has a half life from zero up"},
                     })
            .and_then([&] { return grown(ocean->foam[0]); })
            .and_then([&] { return grown(ocean->foam[1]); })
            .and_then(advanced);
    });
}

auto simulation_ocean_waves_read(const simulation_ocean* ocean) noexcept -> void* { return (__bridge void*)ocean->waves; }

auto simulation_ocean_spectrum_read(const simulation_ocean* ocean) noexcept -> void* { return (__bridge void*)ocean->spectrum; }

auto simulation_ocean_foam_read(const simulation_ocean* ocean) noexcept -> void* _Nullable { return ocean->foamed ? (__bridge void*)ocean->foam[0] : nullptr; }

auto simulation_ocean_destroy(simulation_ocean* _Nullable ocean) noexcept -> void { std::default_delete<simulation_ocean>{}(ocean); }
