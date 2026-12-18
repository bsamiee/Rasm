#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <rhinoSdkMeshObject.h>

#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <memory>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "bench/oracle.hpp"
#include "bench/runner.hpp"
#include "rhino/runtime.hpp"
#include "rhino/values/errors.h"
#include "rhino/viewport/depth.h"

namespace bench::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr int ramp_cells = 128;
constexpr int marker_cells = 16;
constexpr int tile_grid = 4;
constexpr std::size_t marker_count = static_cast<std::size_t>(tile_grid) * static_cast<std::size_t>(tile_grid);
constexpr double ramp_extent = 40.0;
constexpr double ramp_slope = 0.25;
constexpr double camera_z = 100.0;
constexpr double marker_lift = 20.0;
constexpr double half_width = 36.0;
constexpr double tile_origin = -0.85;
constexpr double tile_stride = 0.45;
constexpr double tile_size = 0.25;
constexpr double depth_tolerance = 1.0e-3;
constexpr std::uint32_t ramp_id = 1U;
constexpr std::uint32_t first_marker_id = ramp_id + 1U;

// --- [MODELS] --------------------------------------------------------------------------

struct Frame {
    std::uint32_t width;
    std::uint32_t height;
    std::vector<double> depths;
    std::vector<std::uint32_t> ids;

    auto half_height() const noexcept -> double { return half_width * static_cast<double>(height) / static_cast<double>(width); }
};

struct Hit {
    std::uint32_t id;
    double depth;
    double spread{};
};

struct Pixel_truth {
    Hit marker;
    Hit ramp;
    bool inside{};
    bool edge{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grid_of(int cells, ON_2dPoint from, ON_2dPoint to, double slope, double lift) -> std::unique_ptr<ON_Mesh> {
    const ON_3dVector rise{0.0, 1.0, slope};
    const ON_Plane plane{ON_3dPoint{0.0, 0.0, lift}, ON_3dVector::XAxis, rise};
    return std::unique_ptr<ON_Mesh>{RhinoMeshPlane(plane, ON_Interval{from.x, to.x}, ON_Interval{from.y * rise.Length(), to.y * rise.Length()}, cells, cells)};
}

auto projection_of(const Frame& frame) -> ON_Viewport {
    ON_Viewport projection;
    const bool configured = projection.SetProjection(ON::parallel_view) && projection.SetCameraLocation(ON_3dPoint{0.0, 0.0, camera_z}) && projection.SetCameraDirection(-ON_3dVector::ZAxis)
                            && projection.SetCameraUp(ON_3dVector::YAxis) && projection.SetFrustum(-half_width, half_width, -frame.half_height(), frame.half_height(), 1.0, 400.0)
                            && projection.SetScreenPort(0, static_cast<int>(frame.width), static_cast<int>(frame.height), 0, 0, 1);
    return configured ? projection : ON_Viewport{};
}

auto expected_at(const Frame& frame, std::size_t pixel) -> Pixel_truth {
    const auto width = static_cast<double>(frame.width);
    const auto height = static_cast<double>(frame.height);
    const auto tile_of = [](double normalized) static {
        return std::clamp(static_cast<int>(std::floor((normalized - tile_origin + (tile_stride - tile_size) / 2.0) / tile_stride)), 0, tile_grid - 1);
    };
    const double column = static_cast<double>(pixel % frame.width) + 0.5;
    const double row = std::floor(static_cast<double>(pixel) / width) + 0.5;
    const double normalized_x = ((2.0 * column) / width) - 1.0;
    const double normalized_y = 1.0 - ((2.0 * row) / height);
    const int col_tile = tile_of(normalized_x);
    const int row_tile = tile_of(normalized_y);
    const double nx_low = tile_origin + (tile_stride * static_cast<double>(col_tile));
    const double ny_low = tile_origin + (tile_stride * static_cast<double>(row_tile));
    const double col_low = (nx_low + 1.0) * 0.5 * width;
    const double col_high = (nx_low + tile_size + 1.0) * 0.5 * width;
    const double row_low = (1.0 - (ny_low + tile_size)) * 0.5 * height;
    const double row_high = (1.0 - ny_low) * 0.5 * height;
    const auto tile_index = static_cast<std::uint32_t>((row_tile * tile_grid) + col_tile);
    return Pixel_truth{
        .marker = {.id = first_marker_id + tile_index, .depth = camera_z - (marker_lift + static_cast<double>(tile_index))},
        .ramp = {.id = ramp_id, .depth = camera_z - (ramp_slope * normalized_y * frame.half_height()), .spread = ramp_slope * frame.half_height() / height},
        .inside = column > col_low + 1.0 && column < col_high - 1.0 && row > row_low + 1.0 && row < row_high - 1.0,
        .edge = column >= col_low - 1.0 && column <= col_high + 1.0 && row >= row_low - 1.0 && row <= row_high + 1.0
    };
}

[[gnu::aligned(128)]] auto depth_scene_render(benchmark::State& state) -> void {
    with_geometry_kernel(state, [&] {
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        const auto bands = static_cast<std::uint32_t>(state.range(2));
        const std::size_t pixels = std::size_t{width} * height;
        Frame frame{.width = width, .height = height, .depths = std::vector<double>(pixels), .ids = std::vector<std::uint32_t>(pixels)};
        const auto ramp = grid_of(ramp_cells, ON_2dPoint{-ramp_extent, -ramp_extent}, ON_2dPoint{ramp_extent, ramp_extent}, ramp_slope, 0.0);
        const double half_height = frame.half_height();
        const auto markers = std::views::indices(marker_count) | std::views::transform([half_height](std::size_t tile) {
            const auto col_tile = static_cast<int>(tile % static_cast<std::size_t>(tile_grid));
            const auto row_tile = static_cast<int>(tile / static_cast<std::size_t>(tile_grid));
            const double nx_low = tile_origin + (tile_stride * static_cast<double>(col_tile));
            const double ny_low = tile_origin + (tile_stride * static_cast<double>(row_tile));
            return grid_of(marker_cells,
                ON_2dPoint{nx_low * half_width, ny_low * half_height},
                ON_2dPoint{(nx_low + tile_size) * half_width, (ny_low + tile_size) * half_height},
                0.0,
                marker_lift + static_cast<double>(tile));
        }) | std::ranges::to<std::vector>();
        const auto meshes = std::views::concat(std::views::single(ramp.get()), markers | std::views::transform(&std::unique_ptr<ON_Mesh>::get));
        const auto objects = meshes | std::views::enumerate | std::views::transform([](const auto& entry) static {
            const auto& [index, mesh] = entry;
            return rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(mesh), .mesh_parameters = nullptr, .id = ramp_id + static_cast<std::uint32_t>(index), .reserved = 0U};
        }) | std::ranges::to<std::vector>();
        const ON_Viewport projection = projection_of(frame);
        std::unique_ptr<rhino_depth_scene, std::constant_wrapper<rhino_depth_scene_destroy>> scene;
        const auto created = rhino_depth_scene_create(&projection, frame.width, frame.height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene));
        verify_oracle(state, created == rhino_status_done, "rhino_depth_scene_create refused the multi-object ramp scene");
        const auto rendered = measure(state, [&] {
            return std::ranges::all_of(std::views::indices(bands), [&](std::uint32_t band) {
                const auto top = static_cast<std::uint32_t>(std::uint64_t{frame.height} * band / bands);
                const auto rows = static_cast<std::uint32_t>(std::uint64_t{frame.height} * (band + 1U) / bands) - top;
                const auto start = std::size_t{frame.width} * top;
                const auto count = std::size_t{frame.width} * rows;
                return rhino_depth_scene_render(scene.get(), top, rows, std::span{frame.depths}.subspan(start, count).data(), std::span{frame.ids}.subspan(start, count).data(), count)
                       == rhino_status_done;
            });
        });
        verify_oracle(state, rendered, "rhino_depth_scene_render refused a band of the scene");
        const auto indices = std::views::indices(pixels);
        const auto wrong = [&](std::size_t pixel) {
            const Pixel_truth truth = expected_at(frame, pixel);
            const auto matches = [&](Hit hit) { return frame.ids[pixel] == hit.id && std::abs(frame.depths[pixel] - hit.depth) <= hit.spread + depth_tolerance; };
            return (!truth.edge || !matches(truth.marker)) && (truth.inside || !matches(truth.ramp));
        };
        const auto refused = std::ranges::find_if(indices, wrong);
        const auto diagnosis = [&] {
            const auto pixel = *refused;
            const auto last = std::ranges::find_last_if(indices, wrong).front();
            const Pixel_truth truth = expected_at(frame, pixel);
            const Hit want = truth.inside || (truth.edge && frame.ids[pixel] == truth.marker.id) ? truth.marker : truth.ramp;
            return std::format("{} mismatches from ({}, {}) to ({}, {}). First pixel holds id {} at depth {}, expected id {} at depth {}",
                std::ranges::count_if(indices, wrong),
                pixel % width,
                pixel / width,
                last % width,
                last / width,
                frame.ids[pixel],
                frame.depths[pixel],
                want.id,
                want.depth);
        };
        verify_oracle(state, refused == indices.end(), digest(frame.ids), refused == indices.end() ? "" : diagnosis());
        processed(state, static_cast<std::int64_t>(pixels), pixels * (sizeof(double) + sizeof(std::uint32_t)));
    });
}

}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto bench::register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("viewport/depth_scene_render", viewport::depth_scene_render)
        ->ArgNames({"width", "height", "bands"})
        ->Args({1920, 1080, 1})
        ->Args({1920, 1080, 32})
        ->Args({3840, 2160, 1})
        ->Args({3840, 2160, 32});
}
