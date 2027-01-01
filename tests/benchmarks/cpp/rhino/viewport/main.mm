#include <algorithm>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <vector>

#include <benchmark/benchmark_api.h>
#include <benchmark/state.h>
#include <rhinoSdkMeshObject.h>

#include "bench/results.hxx"
#include "bench/runner.hxx"
#include "rhino/errors.h"
#include "rhino/viewport/depth.h"
#include "rhino_host/runtime.hxx"
#include "rhino_host/top_view.hxx"

namespace bench {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr double half_width = 36.0;
constexpr double marker_lift = 20.0;
constexpr std::uint32_t ramp_id = 1U;
constexpr double ramp_slope = 0.25;

constexpr int tiles = 4;
constexpr double tile_origin = -0.85;
constexpr double tile_size = 0.25;
constexpr double tile_stride = 0.45;

constexpr double depth_tolerance = 1.0e-3;

// --- [TYPES] ---------------------------------------------------------------------------

struct Axis_sample {
    int tile;
    double normalized;
    double margin;
};

struct Hit {
    std::uint32_t id{};
    double depth{};
    double spread{};

    auto matches(std::uint32_t observed, double distance) const -> bool { return observed == id && std::abs(distance - depth) <= spread + depth_tolerance; }
};

struct Mismatches {
    std::size_t count{};
    std::size_t first{};
    std::size_t last{};
};

// --- [FIXTURES] ------------------------------------------------------------------------

auto grid_of(int cells, ON_2dPoint from, ON_2dPoint to, double slope, double lift) -> std::unique_ptr<ON_Mesh> {
    const ON_3dVector rise{0.0, 1.0, slope};
    const ON_Plane plane{ON_3dPoint{0.0, 0.0, lift}, ON_3dVector::XAxis, rise};
    return std::unique_ptr<ON_Mesh>{RhinoMeshPlane(plane, ON_Interval{from.x, to.x}, ON_Interval{from.y * rise.Length(), to.y * rise.Length()}, cells, cells)};
}

constexpr auto tile_edge(int index) noexcept -> double { return tile_origin + tile_stride * static_cast<double>(index); }

auto axis_samples(std::uint32_t size) -> std::vector<Axis_sample> {
    return std::views::indices(size) | std::views::transform([size](std::uint32_t index) {
        const double center = static_cast<double>(index) + 0.5;
        const double normalized = (2.0 * center / static_cast<double>(size)) - 1.0;
        const int tile = std::clamp(static_cast<int>(std::floor((normalized - tile_origin + (tile_stride - tile_size) / 2.0) / tile_stride)), 0, tiles - 1);
        const double edge = tile_edge(tile) + 1.0;
        const double radius = 0.5 * static_cast<double>(size);
        return Axis_sample{.tile = tile, .normalized = normalized, .margin = std::min(center - edge * radius, (edge + tile_size) * radius - center)};
    }) | std::ranges::to<std::vector>();
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[[gnu::aligned(128)]] auto depth_scene_render(benchmark::State& state) -> void {
    with_geometry_kernel(state, [&] {
        const auto width = static_cast<std::uint32_t>(state.range(0));
        const auto height = static_cast<std::uint32_t>(state.range(1));
        constexpr auto bands = 32U;
        const std::size_t pixels = std::size_t{width} * height;
        const double half_height = half_width * static_cast<double>(height) / static_cast<double>(width);
        auto projection = ON_Viewport::DefaultTopViewYUp;
        const double camera_z = projection.CameraLocation().z;
        const bool configured =
            projection.SetFrustum(-half_width, half_width, -half_height, half_height, 1.0, 400.0) && projection.SetScreenPort(0, static_cast<int>(width), static_cast<int>(height), 0, 0, 1);
        const auto capture = [&] {
            const auto ramp = grid_of(128, ON_2dPoint{-40.0, -40.0}, ON_2dPoint{40.0, 40.0}, ramp_slope, 0.0);
            const auto markers = std::views::indices(tiles * tiles) | std::views::transform([half_height](int tile) {
                const double x = tile_edge(tile % tiles);
                const double y = tile_edge(tile / tiles);
                return grid_of(16, ON_2dPoint{x * half_width, y * half_height}, ON_2dPoint{(x + tile_size) * half_width, (y + tile_size) * half_height}, 0.0, marker_lift + static_cast<double>(tile));
            }) | std::ranges::to<std::vector>();
            const auto meshes = std::views::concat(std::views::single(ramp.get()), markers | std::views::transform(&std::unique_ptr<ON_Mesh>::get));
            const auto objects = meshes | std::views::enumerate | std::views::transform([](const auto& entry) static {
                const auto& [index, mesh] = entry;
                return rhino_depth_object{.geometry = mesh, .id = ramp_id + static_cast<std::uint32_t>(index)};
            }) | std::ranges::to<std::vector>();
            return test::Depth_scene{projection, width, height, objects};
        };
        const auto created = configured ? std::optional{capture()} : std::nullopt;
        const auto prepared = created && created->status == rhino_status_done && created->scene ? std::optional{std::cref(*created->scene)} : std::nullopt;
        verify(state, prepared.has_value(), created ? "rhino_depth_scene_create refused the multi-object ramp scene" : "openNURBS refused the camera projection");
        std::ranges::for_each(prepared, [&](const rhino_depth_scene& ready) {
            std::vector<double> depths(pixels);
            std::vector<std::uint32_t> ids(pixels);
            const auto boundaries =
                std::views::indices(bands + 1U) | std::views::transform([height](std::uint32_t index) { return static_cast<std::uint32_t>(std::uint64_t{height} * index / bands); });
            const test::Depth_image image{.depths = depths, .ids = ids, .width = width, .workers = 1U, .bands_per_worker = 1U};
            const auto slices = boundaries | std::views::pairwise_transform([&image](std::uint32_t top, std::uint32_t end) { return image.band(top, end - top); }) | std::ranges::to<std::vector>();
            bool rendered = true;
            const auto render_band = [&ready](const rhino_depth_request& band) { return rhino_depth_scene_sample(&ready, &band) == rhino_status_done; };
            verify(state, measure(state, [&] { return rendered = std::ranges::all_of(slices, render_band) && rendered; }), "rhino_depth_scene_sample refused a band of the scene");
            const auto columns = axis_samples(width);
            const auto rows = axis_samples(height);
            const auto expected = [&](std::size_t pixel) -> Hit {
                const auto& row = rows[height - 1U - pixel / width];
                const auto& column = columns[pixel % width];
                const auto tile = row.tile * tiles + column.tile;
                const auto margin = std::min(column.margin, row.margin);
                const auto marker = ramp_id + 1U + static_cast<std::uint32_t>(tile);
                return margin > 1.0 || (margin >= -1.0 && ids[pixel] == marker)
                           ? Hit{.id = marker, .depth = camera_z - (marker_lift + static_cast<double>(tile))}
                           : Hit{.id = ramp_id, .depth = camera_z - (ramp_slope * row.normalized * half_height), .spread = ramp_slope * half_height / static_cast<double>(height)};
            };
            const auto differs = [&](std::size_t pixel) { return !expected(pixel).matches(ids[pixel], depths[pixel]); };
            const auto mismatches = std::ranges::fold_left(std::views::indices(pixels) | std::views::filter(differs), Mismatches{}, [](Mismatches found, std::size_t pixel) static {
                return Mismatches{.count = found.count + 1U, .first = found.count == 0U ? pixel : found.first, .last = pixel};
            });
            const auto diagnosis = [&] {
                const auto [count, pixel, last] = mismatches;
                const auto want = expected(pixel);
                return std::format("{} mismatches from ({}, {}) to ({}, {}). First pixel holds id {} at depth {}, expected id {} at depth {}",
                    count,
                    pixel % width,
                    pixel / width,
                    last % width,
                    last / width,
                    ids[pixel],
                    depths[pixel],
                    want.id,
                    want.depth);
            };
            record_digest(state, digest(ids));
            verify(state, mismatches.count == 0U, mismatches.count == 0U ? std::string{} : diagnosis());
        });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

auto register_benchmarks() -> void {
    ON::Begin();
    benchmark::RegisterBenchmark("viewport/depth_scene_render", depth_scene_render)->ArgNames({"width", "height"})->Args({3840, 2160});
}

}
