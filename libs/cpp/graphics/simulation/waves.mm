#include "waves.h"

#include "data/outcomes/traversal.hpp"
#include "domain.hpp"

using data::outcomes::each;
using graphics::scheduling::bytes;
using graphics::scheduling::Pass;
using graphics::scheduling::Storing;
using graphics::scheduling::target_of;
using graphics::scheduling::viewed;
using graphics::simulation::allocatable;
using graphics::simulation::along;
using graphics::simulation::borrowed;
using graphics::simulation::bounded;
using graphics::simulation::cleared;
using graphics::simulation::dimensions;
using graphics::simulation::extent;
using graphics::simulation::reported;
using graphics::simulation::resolved;
using graphics::simulation::Shapes;
using graphics::simulation::shapes;
using graphics::simulation::valid;
using graphics::simulation::volume;
using graphics::simulation::walled;

// --- [TYPES] ---------------------------------------------------------------------------

struct simulation_waves {
    simulation_library library;
    simulation_domain domain;
    bool blank{true};
    id<MTLTexture> state;
    std::array<id<MTLTexture> _Nullable, 2> drafts;
    id<MTLTexture> surface;
    id<MTLTexture> surface_draft;
    id<MTLTexture> _Nullable faces{};
};

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto simulation_waves_create(simulation_library* library, const simulation_domain* domain, float cell, simulation_waves** waves, const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        return valid({bounded(*domain), {.holds = cell > 0.0F, .reason = "a cell is above zero"}}).and_then([&] { return allocatable(resolved(*domain, cell)); }).and_then([&](MTLSize cells) {
            Storing storing{.device = library->device()};
            const auto made = [&](MTLPixelFormat format) { return storing.image(volume(format, cells)); };
            auto created = std::make_unique<simulation_waves>(simulation_waves{
                .library = *library,
                .domain = *domain,
                .state = made(MTLPixelFormatRG32Float),
                .drafts = {made(MTLPixelFormatRG32Float), nil},
                .surface = made(MTLPixelFormatRGBA16Float),
                .surface_draft = made(MTLPixelFormatRGBA16Float)
            });
            return std::move(storing.outcome).transform([&] { *waves = created.release(); });
        });
    });
}

auto simulation_waves_advance(simulation_waves* waves,
    const wave_step* step,
    void* _Nullable forcing,
    void* _Nullable depth,
    const fluid_obstacle* _Nullable obstacles,
    size_t obstacle_count,
    const simulation_error** error) noexcept -> simulation_status {
    return reported(target_of(error), [&] {
        constexpr auto stable = 0.8;
        constexpr auto most_steps = 4096U;
        auto& [library, domain, blank, state, drafts, surface, surface_draft, faces] = *waves;
        const auto cells = extent(surface);
        const auto steepness = std::ranges::fold_left(std::views::indices(3UZ), 0.0, [&](double held, std::size_t axis) {
            const auto count = static_cast<double>(along(cells, axis));
            return held + (count > 1.0 ? std::pow(count / static_cast<double>(dimensions(domain)[axis]), 2.0) : 0.0);
        });
        const auto crossed = std::ceil(static_cast<double>(step->interval) * static_cast<double>(step->speed) * std::sqrt(steepness) / stable);
        const auto advanced = [&](const Shapes& standing) {
            auto schedule = library.schedule();
            const auto steps = static_cast<std::size_t>(std::max(crossed, 1.0));
            auto divided = *step;
            divided.domain = domain;
            divided.interval /= static_cast<float>(steps);
            const id<MTLTexture> _Nullable open = standing.count > 0U ? faces : nil;
            const auto run = [&](const char* kernel, std::vector<id<MTLTexture> _Nullable> textures) {
                return schedule.run(Pass{.kernel = {.name = kernel}, .grid = cells, .textures = std::move(textures), .arguments = {{.slot = 0U, .value = bytes(divided)}}});
            };
            const auto after = [&](std::size_t taken) { return taken == 0U ? state : drafts[(taken - 1U) % drafts.size()]; };
            return schedule
                .finish([&] {
                    return schedule.run(std::array{cleared(blank ? state : nil), walled(domain, standing, open, nil)})
                        .and_then([&] {
                            return each(
                                std::views::indices(steps), [&](std::size_t taken) { return run("wave_equation", {after(taken + 1U), after(taken), open, borrowed<>(forcing), borrowed<>(depth)}); });
                        })
                        .and_then([&] { return run("wave_slopes", {surface_draft, after(steps), open, borrowed<>(depth)}); });
                })
                .transform([&] {
                    std::swap(state, drafts[(steps - 1U) % drafts.size()]);
                    std::swap(surface, surface_draft);
                    blank = false;
                });
        };
        const bool divisible = step->interval >= 0.0F && crossed >= 0.0 && crossed <= static_cast<double>(most_steps);
        return valid({{.holds = divisible, .reason = std::format("waves run forward in time, in at most {} steps of {} cells an interval", most_steps, stable)}})
            .and_then([&] { return shapes(viewed(obstacles, obstacle_count)); })
            .and_then([&](const Shapes& standing) {
                Storing storing{.device = library.device()};
                drafts[1] = drafts[1] == nil && crossed > 1.0 ? storing.image(volume(state.pixelFormat, cells)) : drafts[1];
                faces = faces == nil && standing.count > 0U ? storing.image(volume(surface.pixelFormat, cells)) : faces;
                return std::move(storing.outcome).and_then([&] { return advanced(standing); });
            });
    });
}

auto simulation_waves_surface_read(const simulation_waves* waves) noexcept -> void* _Nullable { return waves->blank ? nullptr : (__bridge void*)waves->surface; }

auto simulation_waves_state_read(const simulation_waves* waves) noexcept -> void* _Nullable { return waves->blank ? nullptr : (__bridge void*)waves->state; }

auto simulation_waves_destroy(simulation_waves* _Nullable waves) noexcept -> void { std::default_delete<simulation_waves>{}(waves); }
