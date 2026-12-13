#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/core/runtime.h"
#include "rhino/viewport/display.h"

namespace rasm::bench::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int ramp_cells = 256;
constexpr double ramp_extent = 40.0;
constexpr double ramp_slope = 0.25;
constexpr double marker_lift = 20.0;
constexpr double half_width = 36.0;
constexpr std::array marker_span{-0.6, -0.2, 0.2, 0.6};
constexpr std::uint32_t ramp_id = 1U;
constexpr std::uint32_t marker_id = 2U;

// --- [MODELS] --------------------------------------------------------------------------

struct Destroys_scene {
    static auto operator()(rasm_rhino_depth_scene* scene) noexcept -> void { rasm_rhino_depth_scene_destroy(scene); }
};

struct Frame {
    std::uint32_t width;
    std::uint32_t height;
    std::vector<double> depths;
    std::vector<std::uint32_t> ids;

    auto half_height() const noexcept -> double { return half_width * static_cast<double>(height) / static_cast<double>(width); }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grid_of(int cells, ON_2dPoint from, ON_2dPoint to, double slope, double lift) -> ON_Mesh {
    const int side = cells + 1;
    const auto at = [&](int step, double low, double high) { return low + ((high - low) * static_cast<double>(step) / cells); };
    ON_Mesh mesh{cells * cells, side * side, false, false};
    const bool placed = std::ranges::all_of(std::views::indices(side * side), [&](int index) {
        const double ordinate = at(index / side, from.y, to.y);
        return mesh.SetVertex(index, ON_3dPoint{at(index % side, from.x, to.x), ordinate, (slope * ordinate) + lift});
    });
    const bool faced = placed && std::ranges::all_of(std::views::indices(cells * cells), [&](int face) {
        const int corner = (face / cells * side) + (face % cells);
        return mesh.SetQuad(face, corner, corner + 1, corner + side + 1, corner + side);
    });
    return faced ? mesh : ON_Mesh{};
}

auto projection_of(const Frame& frame) -> ON_Viewport {
    ON_Viewport projection;
    const bool configured = projection.SetProjection(ON::parallel_view) && projection.SetCameraLocation(ON_3dPoint{0.0, 0.0, 100.0}) && projection.SetCameraDirection(-ON_3dVector::ZAxis)
                            && projection.SetCameraUp(ON_3dVector::YAxis) && projection.SetFrustum(-half_width, half_width, -frame.half_height(), frame.half_height(), 1.0, 400.0)
                            && projection.SetScreenPort(0, static_cast<int>(frame.width), static_cast<int>(frame.height), 0, 0, 1);
    return configured ? projection : ON_Viewport{};
}

auto expected_frame(const Frame& frame) -> bool {
    const auto width = static_cast<double>(frame.width);
    const auto height = static_cast<double>(frame.height);
    const auto column_at = [&](double fraction) { return (fraction + 1.0) * 0.5 * width; };
    const auto row_at = [&](double fraction) { return (1.0 - fraction) * 0.5 * height; };
    const std::array box{column_at(marker_span[0]), column_at(marker_span[1]), row_at(marker_span[3]), row_at(marker_span[2])};
    const auto inside = [&box](double column, double row, double margin) { return column > box[0] + margin && column < box[1] - margin && row > box[2] + margin && row < box[3] - margin; };
    const std::array corners{frame.depths.front(), frame.depths[frame.width - 1U], frame.depths[std::size_t{frame.height - 1U} * frame.width]};
    const double tolerance = 1.0e-4 * (std::fabs(corners[1] - corners[0]) + std::fabs(corners[2] - corners[0]) + 1.0e-6);
    return std::ranges::all_of(std::views::indices(std::size_t{frame.width} * frame.height), [&](std::size_t pixel) {
        const auto column = static_cast<double>(pixel % frame.width);
        const auto row_index = pixel / frame.width;
        const auto row = static_cast<double>(row_index);
        const double ramp = corners[0] + (column * (corners[1] - corners[0]) / (width - 1.0)) + (row * (corners[2] - corners[0]) / (height - 1.0));
        const std::uint32_t id = frame.ids[pixel];
        return std::isfinite(frame.depths[pixel])
               && (inside(column + 0.5, row + 0.5, 1.0) ? id == marker_id
                   : inside(column + 0.5, row + 0.5, -1.0) ? id == marker_id || id == ramp_id
                                                         : id == ramp_id && std::fabs(frame.depths[pixel] - ramp) <= tolerance);
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto depth_image_render(benchmark::State& state) -> void {
    Frame frame{.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1)), .depths = {}, .ids = {}};
    const std::size_t pixels = std::size_t{frame.width} * frame.height;
    frame.depths.resize(pixels);
    frame.ids.resize(pixels);
    const ON_Mesh ramp = grid_of(ramp_cells, ON_2dPoint{-ramp_extent, -ramp_extent}, ON_2dPoint{ramp_extent, ramp_extent}, ramp_slope, 0.0);
    const double half_height = frame.half_height();
    const ON_Mesh marker = grid_of(1, ON_2dPoint{marker_span[0] * half_width, marker_span[2] * half_height}, ON_2dPoint{marker_span[1] * half_width, marker_span[3] * half_height}, 0.0, marker_lift);
    const ON_Viewport projection = projection_of(frame);
    const std::array objects{
        rasm_rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(&ramp), .id = ramp_id, .reserved = 0U},
        rasm_rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(&marker), .id = marker_id, .reserved = 0U},
    };
    std::unique_ptr<rasm_rhino_depth_scene, decltype(&rasm_rhino_depth_scene_destroy)> scene{nullptr, rasm_rhino_depth_scene_destroy};
    const auto created = rasm_rhino_depth_scene_create(&projection, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene));
    verify_oracle(state, created == rasm_rhino_status_done, "rasm_rhino_depth_scene_create refused the ramp scene");
    const auto last = measure(state, [&] { return rasm_rhino_depth_image_render(scene.get(), frame.width, frame.height, 0U, frame.height, frame.depths.data(), frame.ids.data(), pixels); });
    verify_oracle(state, last == rasm_rhino_status_done && expected_frame(frame), "rasm_rhino_depth_image_render rows differ from the projected ramp and marker");
    state.SetItemsProcessed(state.iterations() * static_cast<std::int64_t>(pixels));
    state.SetComplexityN(static_cast<benchmark::ComplexityN>(pixels));
}

}
