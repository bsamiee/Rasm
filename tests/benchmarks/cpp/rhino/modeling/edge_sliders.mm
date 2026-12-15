#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/modeling/modeling.h"
#include "rhino/runtime.hpp"

namespace rasm::bench::modeling {

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto edge_slider_track(benchmark::State& state, bool absolute) -> void {
    constexpr std::array levels{0.0, 2.0, 6.0};
    constexpr std::array heights{1.0, 3.0};
    const auto sides = static_cast<int>(state.range(0));
    ON_Mesh mesh{2 * sides, 3 * sides, false, false};
    const auto vertices = std::ranges::all_of(std::views::indices(3 * sides), [&](int index) {
        const double angle = ON_2PI * (index % sides) / sides;
        return mesh.SetVertex(index, ON_3dPoint{4.0 * std::cos(angle), 4.0 * std::sin(angle), levels[static_cast<std::size_t>(index / sides)]});
    });
    const auto rings = vertices && std::ranges::all_of(std::views::indices(2 * sides), [&](int index) {
        const int next = (index / sides) * sides + (index + 1) % sides;
        return mesh.SetQuad(index, index, next, next + sides, index + sides);
    });
    const std::unique_ptr<ON_SubD> surface{rings ? ON_SubD::CreateFromMesh(&mesh, nullptr, nullptr) : nullptr};
    const auto sleeve = surface ? std::optional<ON_SubD&>{*surface} : std::nullopt;
    verify_oracle(state, sleeve.has_value(), "could not construct the SubD sleeve");
    std::ranges::for_each(sleeve, [&](const ON_SubD& subd) {
        const auto edges = subd.EdgeArray();
        const auto selected = std::views::indices(edges.EdgeCount()) | std::views::filter([&](auto index) {
            const auto on_ring = [&](auto end) { return std::abs(edges[index]->Vertex(end)->ControlNetPoint().z - levels[1]) < ON_ZERO_TOLERANCE; };
            return on_ring(0U) && on_ring(1U);
        }) | std::views::transform([&](auto index) {
            return static_cast<int>(edges[index]->m_id);
        }) | std::ranges::to<std::vector>();
        std::unique_ptr<rasm_rhino_edge_slider, Releases<rasm_rhino_modeling_edge_slider_destroy>> slider;
        const auto created = rasm_rhino_modeling_edge_slider_create(&subd, selected.data(), selected.size(), nullptr, 0U, ON_ZERO_TOLERANCE, std::out_ptr(slider));
        verify_oracle(state, created == rasm_rhino_status_done && std::ssize(selected) == sides, "could not bind the middle edge ring");
        const rasm_rhino_edge_slide slide{.amount = 0.0, .smoothness = 0.0, .across = true, .absolute = absolute, .reserved = {}};
        const auto moved = measure_batch(state, std::ssize(heights), [&] {
            return std::ranges::all_of(heights, [&](double height) {
                rasm_rhino_edge_slider_track_result result{};
                const auto status = rasm_rhino_modeling_edge_slider_track(slider.get(), {.x = 4.0, .y = 0.0, .z = height}, slide, &result);
                const std::unique_ptr<ON_Geometry> geometry{static_cast<ON_Geometry*>(result.geometry)};
                const double expected = absolute ? 1.0 : height < levels[1] ? 0.5 : 0.25;
                return status == rasm_rhino_status_done && geometry && std::abs(std::abs(result.slide.amount) - expected) < ON_SQRT_EPSILON;
            });
        });
        verify_oracle(state, moved, "edge tracking disagreed with the signed ring displacement");
        processed(state, sides, static_cast<std::size_t>(sides) * sizeof(ON_3dPoint));
    });
}

}
