#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <utility>
#include <vector>

#include "bench/deterministic_lcg.hpp"
#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "display_lists.hpp"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"

namespace rasm::bench::interactive {

namespace {

using rhino::scene::Evaluation;
using rhino::scene::Hit;
using rhino::scene::List;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t pointer_count = 256U;

constexpr std::array<std::pair<ON::view_projection, std::array<double, 6>>, 2> frustums{
    std::pair{ON::perspective_view, std::array{-1.6, 1.6, -0.9, 0.9, 1.0, 400.0}},
    std::pair{ON::parallel_view, std::array{-80.0, 80.0, -45.0, 45.0, 1.0, 400.0}},
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto screen_of(CRhinoViewport& viewport, Projection projection) -> std::optional<ON_Xform> {
    const auto& [kind, frustum] = frustums[std::to_underlying(projection)];
    const auto [left, right, bottom, top, near, far] = frustum;
    ON_Viewport projected;
    ON_Xform world_to_screen;
    const bool configured = projected.SetProjection(kind) && projected.SetCameraLocation(ON_3dPoint{45.0, -55.0, 38.0}) && projected.SetCameraDirection(ON_3dVector{-45.0, 55.0, -38.0})
                            && projected.SetCameraUp(ON_3dVector::ZAxis) && projected.SetFrustum(left, right, bottom, top, near, far) && projected.SetScreenPort(0, 1920, 1080, 0, 0, 1)
                            && viewport.SetVP(projected, false, false) && viewport.VP().GetXform(ON::world_cs, ON::screen_cs, world_to_screen);
    return configured ? std::optional{world_to_screen} : std::nullopt;
}

auto digest_of(std::ranges::input_range auto&& parts) -> std::uint64_t {
    return std::ranges::fold_left(parts, digest_seed, [](std::uint64_t digest, std::uint64_t part) { return mix_u64(digest, part); });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

template <Projection Kind>
[[gnu::noinline, gnu::aligned(128)]] auto pick(benchmark::State& state) -> void {
    const auto count = static_cast<std::uint32_t>(state.range(0));
    Deterministic_lcg lcg{interactive_seed ^ count};
    CRhinoViewport viewport;
    const auto world_to_screen = screen_of(viewport, Kind);
    const auto list = list_of(display_list_of(count, list_components, lcg, chained, marker_of));
    const auto targets = std::views::indices(pointer_count) | std::views::transform([&lcg, count](std::size_t) { return static_cast<std::uint32_t>(lcg.next_index(count)); }) | std::ranges::to<std::vector>();
    const std::uint64_t expected_digest = digest_of(targets | std::views::transform([](std::uint32_t part) { return std::uint64_t{part} + 1U; }));
    verify_oracle(state, world_to_screen && list, "the viewport or display list fixture was refused");
    std::ranges::for_each(world_to_screen && list ? std::optional{*list} : std::nullopt, [&](const std::shared_ptr<List>& held) {
        const Evaluation& evaluation = rhino::scene::prepare(*held, frame_view(viewport.RuntimeSerialNumber()), rhino::scene::Clock::time_point{});
        const auto pointers = targets | std::views::transform([&](std::uint32_t part) {
            const ON_3dPoint at = *world_to_screen * evaluation.placements[part].origin;
            return ON_2dPoint{at.x, at.y};
        }) | std::ranges::to<std::vector>();
        const std::uint64_t last = measure(state, [&] {
            return digest_of(pointers | std::views::transform([&](ON_2dPoint pointer) {
                return rhino::scene::pick(*held, viewport, pointer, rhino::scene::Selection{}).transform([](const Hit& hit) { return std::uint64_t{hit.part} + 1U; }).value_or(0U);
            }));
        });
        verify_oracle(state, last == expected_digest, "scene::pick missed or misattributed a projected part origin");
        state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(pointer_count));
        state.SetComplexityN(state.range(0));
    });
}

template auto pick<Projection::perspective>(benchmark::State& state) -> void;
template auto pick<Projection::parallel>(benchmark::State& state) -> void;

}
