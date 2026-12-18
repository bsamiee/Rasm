#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <latch>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <thread>
#include <utility>

#include "rhino/viewport/depth.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Concurrent top-origin bands keep the nearest captured object at each pixel", "[rhino][viewport]") {
    ON::Begin();
    constexpr unsigned width = 12U;
    constexpr unsigned height = 9U;
    const auto eye = GENERATE(12.0, 20.0);
    ON_Viewport camera;
    REQUIRE(camera.SetProjection(ON::parallel_view));
    REQUIRE(camera.SetCameraLocation(ON_3dPoint{0.0, 0.0, eye}));
    REQUIRE(camera.SetCameraDirection(-ON_3dVector::ZAxis));
    REQUIRE(camera.SetCameraUp(ON_3dVector::YAxis));
    REQUIRE(camera.SetFrustum(width / -2.0, width / 2.0, height / -2.0, height / 2.0, 1.0, 40.0));
    REQUIRE(camera.SetScreenPort(0, width, height, 0, 0, 1));

    struct Sample {
        unsigned column;
        unsigned row;
        double elevation;
        std::uint32_t id;
    };

    const auto split = GENERATE(1U, 4U, height - 1U);
    const std::array visible{Sample{.column = 2U, .row = split - 1U, .elevation = 4.0, .id = 17U}, Sample{.column = width - 1U, .row = split, .elevation = -1.0, .id = 41U}};
    std::unique_ptr<rhino_depth_scene, decltype(&rhino_depth_scene_destroy)> scene{nullptr, rhino_depth_scene_destroy};
    {
        const auto point = [](Sample sample) { return ON_Point{ON_3dPoint{sample.column + 0.5 - width / 2.0, height / 2.0 - sample.row - 0.5, sample.elevation}}; };
        const auto near_point = point(visible.front());
        const auto behind = point({.column = visible.front().column, .row = visible.front().row, .elevation = -3.0, .id = 23U});
        const auto bottom = point(visible.back());
        std::array objects{
            rhino_depth_object{.geometry = &near_point, .mesh_parameters = nullptr, .id = visible.front().id, .reserved = 0U},
            rhino_depth_object{.geometry = &behind, .mesh_parameters = nullptr, .id = 23U, .reserved = 0U},
            rhino_depth_object{.geometry = &bottom, .mesh_parameters = nullptr, .id = visible.back().id, .reserved = 0U}
        };
        const auto offset = GENERATE(0, 1);
        std::ranges::rotate(objects, std::ranges::next(objects.begin(), offset, objects.end()));
        REQUIRE(rhino_depth_scene_create(&camera, width, height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene)) == rhino_status_done);
    }
    REQUIRE(scene != nullptr);
    constexpr std::size_t pixels = std::size_t{width} * height;
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};
    SECTION("Disjoint bands meet without dropping or repeating a row") {
        std::latch start{2};
        std::array results{rhino_status_failed, rhino_status_failed};
        const std::array bands{std::pair{0U, split}, std::pair{split, height - split}};
        const auto draw = [&](std::size_t index) {
            const auto [top, rows] = bands[index];
            const auto first = std::size_t{top} * width;
            start.arrive_and_wait();
            results[index] = rhino_depth_scene_render(scene.get(), top, rows, std::span{depths}.subspan(first).data(), std::span{ids}.subspan(first).data(), std::size_t{rows} * width);
        };
        std::jthread upper{draw, 0UZ};
        draw(1UZ);
        upper.join();
        REQUIRE(std::ranges::all_of(results, [](rhino_status result) { return result == rhino_status_done; }));
        std::ranges::for_each(visible, [&](Sample sample) {
            const auto index = sample.row * width + sample.column;
            CHECK(ids[index] == sample.id);
            CHECK_THAT(depths[index], Catch::Matchers::WithinAbs(eye - sample.elevation, ON_ZERO_TOLERANCE));
        });
        const auto empty = static_cast<std::ptrdiff_t>(ids.size() - visible.size());
        CHECK(std::ranges::count(ids, 0U) == empty);
        CHECK(std::ranges::count(depths, std::numeric_limits<double>::infinity()) == empty);
    }
    SECTION("An invalid band cannot erase either buffer") {
        const auto [top, rows, count] =
            GENERATE_COPY(table<unsigned, unsigned, std::size_t>({{0U, height, width * height - 1U}, {height - 1U, 2U, width * 2U}, {std::numeric_limits<unsigned>::max(), 1U, width}, {0U, 0U, 0U}}));
        ids.fill(53U);
        depths.fill(-1.0);
        CHECK(rhino_depth_scene_render(scene.get(), top, rows, depths.data(), ids.data(), count) == rhino_status_invalid);
        CHECK(std::ranges::equal(ids, std::views::repeat(53U, ids.size())));
        CHECK(std::ranges::equal(depths, std::views::repeat(-1.0, depths.size())));
    }
}

TEST_CASE("A frame-covering mesh fills every row of every band split beneath a nearer mesh", "[rhino][viewport]") {
    ON::Begin();
    constexpr unsigned width = 12U;
    constexpr unsigned height = 9U;
    constexpr double eye = 20.0;
    constexpr std::array elevations{-2.0, 3.0};
    constexpr std::array<std::uint32_t, 2> labels{29U, 31U};
    ON_Viewport camera;
    REQUIRE(camera.SetProjection(ON::parallel_view));
    REQUIRE(camera.SetCameraLocation(ON_3dPoint{0.0, 0.0, eye}));
    REQUIRE(camera.SetCameraDirection(-ON_3dVector::ZAxis));
    REQUIRE(camera.SetCameraUp(ON_3dVector::YAxis));
    REQUIRE(camera.SetFrustum(width / -2.0, width / 2.0, height / -2.0, height / 2.0, 1.0, 40.0));
    REQUIRE(camera.SetScreenPort(0, width, height, 0, 0, 1));
    const auto grid = [](double left, double bottom, int columns, int rows, double elevation) static {
        ON_Mesh mesh{columns * rows, (columns + 1) * (rows + 1), false, false};
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(rows + 1), std::views::indices(columns + 1)), [&](const auto& corner) {
            const auto [row, column] = corner;
            mesh.m_dV.Append(ON_3dPoint{left + column, bottom + row, elevation});
        });
        mesh.UpdateSinglePrecisionVertices();
        std::ranges::for_each(std::views::cartesian_product(std::views::indices(rows), std::views::indices(columns)), [&](const auto& cell) {
            const auto [row, column] = cell;
            const int corner = (row * (columns + 1)) + column;
            std::ranges::copy(std::array{corner, corner + 1, corner + columns + 2, corner + columns + 1}, mesh.m_F.AppendNew().vi);
        });
        return mesh;
    };
    const ON_Mesh ground = grid(-7.0, -5.5, 14, 11, elevations.front());
    const ON_Mesh raised = grid(-4.0, -1.5, 5, 5, elevations.back());
    std::array objects{
        rhino_depth_object{.geometry = &raised, .mesh_parameters = nullptr, .id = labels.back(), .reserved = 0U},
        rhino_depth_object{.geometry = &ground, .mesh_parameters = nullptr, .id = labels.front(), .reserved = 0U}
    };
    std::ranges::rotate(objects, std::ranges::next(objects.begin(), GENERATE(0, 1), objects.end()));
    std::unique_ptr<rhino_depth_scene, decltype(&rhino_depth_scene_destroy)> scene{nullptr, rhino_depth_scene_destroy};
    REQUIRE(rhino_depth_scene_create(&camera, width, height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene)) == rhino_status_done);
    constexpr std::size_t pixels = std::size_t{width} * height;
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};
    const auto band = GENERATE(1U, 2U, 4U, height);
    std::ranges::for_each(std::views::indices(height) | std::views::stride(band), [&](unsigned top) {
        const auto rows = std::min(band, height - top);
        const auto first = std::size_t{top} * width;
        REQUIRE(rhino_depth_scene_render(scene.get(), top, rows, std::span{depths}.subspan(first).data(), std::span{ids}.subspan(first).data(), std::size_t{rows} * width) == rhino_status_done);
    });
    std::ranges::for_each(std::views::cartesian_product(std::views::indices(height), std::views::indices(width)), [&](const auto& pixel) {
        const auto [row, column] = pixel;
        const auto index = (std::size_t{row} * width) + column;
        const auto layer = std::ranges::find(labels, ids[index]);
        CAPTURE(band, row, column, ids[index]);
        REQUIRE(layer != labels.end());
        CHECK_THAT(depths[index], Catch::Matchers::WithinAbs(eye - elevations[static_cast<std::size_t>(layer - labels.begin())], ON_ZERO_TOLERANCE));
        CHECK_FALSE((column >= 2U && column <= 6U && row >= 1U && row <= 5U && ids[index] != labels.back()));
        CHECK_FALSE((column == 0U || column >= 8U || row >= 7U) && ids[index] != labels.front());
    });
}
