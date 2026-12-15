#include <benchmark/state.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <ranges>
#include <span>
#include <thread>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "cases.hpp"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/viewport/depth/scenes.h"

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
constexpr std::uint32_t bands_per_worker = 4U;

// --- [MODELS] --------------------------------------------------------------------------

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
    const double across = corners[1] - corners[0];
    const double down = corners[2] - corners[0];
    const double tolerance = 1.0e-4 * (std::fabs(across) + std::fabs(down));
    const bool sloped = std::fabs(across) <= tolerance && std::fabs(down) > 1.0e-6;
    return sloped && std::ranges::all_of(std::views::indices(std::size_t{frame.width} * frame.height), [&](std::size_t pixel) {
        const std::size_t scanline = pixel / frame.width;
        const auto column = static_cast<double>(pixel % frame.width);
        const auto row = static_cast<double>(scanline);
        const double ramp = corners[0] + (column * across / (width - 1.0)) + (row * down / (height - 1.0));
        const std::uint32_t id = frame.ids[pixel];
        return std::isfinite(frame.depths[pixel])
               && (inside(column + 0.5, row + 0.5, 1.0)    ? id == marker_id
                   : inside(column + 0.5, row + 0.5, -1.0) ? id == marker_id || id == ramp_id
                                                           : id == ramp_id && std::fabs(frame.depths[pixel] - ramp) <= tolerance);
    });
}

}

// --- [OPERATIONS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto depth_scene_render(benchmark::State& state) -> void {
    Frame frame{.width = static_cast<std::uint32_t>(state.range(0)), .height = static_cast<std::uint32_t>(state.range(1)), .depths = {}, .ids = {}};
    const std::size_t pixels = std::size_t{frame.width} * frame.height;
    frame.depths.resize(pixels);
    frame.ids.resize(pixels);
    const ON_Mesh ramp = grid_of(ramp_cells, ON_2dPoint{-ramp_extent, -ramp_extent}, ON_2dPoint{ramp_extent, ramp_extent}, ramp_slope, 0.0);
    const double half_height = frame.half_height();
    const ON_Mesh marker = grid_of(1, ON_2dPoint{marker_span[0] * half_width, marker_span[2] * half_height}, ON_2dPoint{marker_span[1] * half_width, marker_span[3] * half_height}, 0.0, marker_lift);
    const ON_Viewport projection = projection_of(frame);
    const std::array objects{
        rasm_rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(&ramp), .mesh_parameters = nullptr, .id = ramp_id, .reserved = 0U},
        rasm_rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(&marker), .mesh_parameters = nullptr, .id = marker_id, .reserved = 0U}
    };
    const std::uint32_t bands = std::min(std::max(std::thread::hardware_concurrency(), 1U) * bands_per_worker, frame.height);
    std::unique_ptr<rasm_rhino_depth_scene, Releases<rasm_rhino_depth_scene_destroy>> scene;
    const auto created = rasm_rhino_depth_scene_create(&projection, frame.width, frame.height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene));
    verify_oracle(state, created == rasm_rhino_status_done, "rasm_rhino_depth_scene_create refused the ramp scene");
    const auto rendered = measure(state, [&] {
        return std::ranges::all_of(std::views::indices(bands), [&](std::uint32_t band) {
            const auto top = static_cast<std::uint32_t>(std::uint64_t{frame.height} * band / bands);
            const auto rows = static_cast<std::uint32_t>(std::uint64_t{frame.height} * (band + 1U) / bands) - top;
            const auto start = std::size_t{frame.width} * top;
            const auto count = std::size_t{frame.width} * rows;
            return rasm_rhino_depth_scene_render(scene.get(), top, rows, std::span{frame.depths}.subspan(start, count).data(), std::span{frame.ids}.subspan(start, count).data(), count)
                   == rasm_rhino_status_done;
        });
    });
    verify_oracle(state, rendered && expected_frame(frame), "rasm_rhino_depth_scene_render bands differ from the projected ramp and marker");
    processed(state, static_cast<std::int64_t>(pixels), pixels * (sizeof(double) + sizeof(std::uint32_t)));
}

}
