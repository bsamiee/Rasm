#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <opennurbs_plus_idimage.h>
#include <rhinoSdkMeshObject.h>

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

#include "rhino/top_view.hpp"
#include "rhino/viewport/depth.h"

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr unsigned width = 12U;
constexpr unsigned height = 9U;
constexpr std::size_t pixels = std::size_t{width} * height;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto projection(double eye) -> ON_Viewport {
    ON::Begin();
    const auto camera = test::Top_view{.port = {width, height}, .pixels_per_unit = 1.0, .eye = eye, .depth = {1.0, 40.0}}.projection();
    REQUIRE(camera.has_value());
    return *camera;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Concurrent top-origin bands keep the nearest captured object at each pixel", "[rhino][viewport]") {
    const auto eye = GENERATE(12.0, 20.0);
    const auto camera = projection(eye);
    const auto offset = GENERATE(0, 1);

    struct Sample {
        unsigned column;
        unsigned row;
        double elevation;
        std::uint32_t id;
    };

    const auto split = GENERATE(1U, 4U, height - 1U);
    CAPTURE(eye, split, offset);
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
        std::ranges::rotate(objects, std::ranges::next(objects.begin(), offset, objects.end()));
        REQUIRE(rhino_depth_scene_create(&camera, width, height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene)) == rhino_status_done);
    }
    REQUIRE(scene != nullptr);
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};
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

TEST_CASE("An invalid band cannot erase either buffer", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    std::unique_ptr<rhino_depth_scene, decltype(&rhino_depth_scene_destroy)> scene{nullptr, rhino_depth_scene_destroy};
    REQUIRE(rhino_depth_scene_create(&camera, width, height, nullptr, 0U, nullptr, 0U, std::out_ptr(scene)) == rhino_status_done);
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};
    const auto [top, rows, count] =
        GENERATE_COPY(table<unsigned, unsigned, std::size_t>({{0U, height, width * height - 1U}, {height - 1U, 2U, width * 2U}, {std::numeric_limits<unsigned>::max(), 1U, width}, {0U, 0U, 0U}}));
    CAPTURE(top, rows, count);
    ids.fill(53U);
    depths.fill(-1.0);
    CHECK(rhino_depth_scene_render(scene.get(), top, rows, depths.data(), ids.data(), count) == rhino_status_invalid);
    CHECK(std::ranges::equal(ids, std::views::repeat(53U, ids.size())));
    CHECK(std::ranges::equal(depths, std::views::repeat(-1.0, depths.size())));
}

TEST_CASE("Cancellation leaves both buffers intact and a retry renders the same captured scene", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    std::unique_ptr<rhino_depth_scene, decltype(&rhino_depth_scene_destroy)> scene{nullptr, rhino_depth_scene_destroy};
    constexpr unsigned column = 2U;
    constexpr unsigned row = 3U;
    constexpr std::uint32_t object_id = 23U;
    constexpr double elevation = 5.0;
    const ON_Point point{ON_3dPoint{column + 0.5 - width / 2.0, height / 2.0 - row - 0.5, elevation}};
    const rhino_depth_object captured{.geometry = &point, .mesh_parameters = nullptr, .id = object_id, .reserved = 0U};
    REQUIRE(rhino_depth_scene_create(&camera, width, height, &captured, 1U, nullptr, 0U, std::out_ptr(scene)) == rhino_status_done);
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};
    depths.fill(-1.0);
    ids.fill(53U);
    const rhino_cancellation cancellation{.context = nullptr, .requested = [](void*) static { return true; }};
    CHECK(rhino_depth_scene_render_interruptible(scene.get(), 0U, height, depths.data(), ids.data(), pixels, cancellation) == rhino_status_declined);
    CHECK(std::ranges::equal(depths, std::views::repeat(-1.0, depths.size())));
    CHECK(std::ranges::equal(ids, std::views::repeat(53U, ids.size())));
    REQUIRE(rhino_depth_scene_render(scene.get(), 0U, height, depths.data(), ids.data(), pixels) == rhino_status_done);
    CHECK(ids[row * width + column] == object_id);
    CHECK(std::ranges::count(ids, 0U) == std::ssize(ids) - 1);
    CHECK_THAT(depths[row * width + column], Catch::Matchers::WithinAbs(camera.CameraLocation().z - elevation, ON_ZERO_TOLERANCE));
}

TEST_CASE("Mesh capture preserves every face and matches an unsplit SDK image", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    std::unique_ptr<ON_Mesh> ground{RhinoMeshPlane(ON_Plane{ON_3dPoint{0.0, 0.0, -2.0}, ON_3dVector::XAxis, ON_3dVector::YAxis}, ON_Interval{-7.0, 7.0}, ON_Interval{-5.5, 5.5}, 14, 11)};
    std::unique_ptr<ON_Mesh> raised{RhinoMeshPlane(ON_Plane{ON_3dPoint{0.0, 0.0, 3.0}, ON_3dVector::XAxis, ON_3dVector::YAxis}, ON_Interval{-4.0, 1.0}, ON_Interval{-1.5, 3.5}, 5, 5)};
    REQUIRE(ground);
    REQUIRE(raised);
    std::array objects{
        rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(raised.get()), .mesh_parameters = nullptr, .id = 31U, .reserved = 0U},
        rhino_depth_object{.geometry = static_cast<const ON_Geometry*>(ground.get()), .mesh_parameters = nullptr, .id = 29U, .reserved = 0U}
    };
    std::unique_ptr<rhino_depth_scene, decltype(&rhino_depth_scene_destroy)> scene{nullptr, rhino_depth_scene_destroy};
    const auto capture = [&] { return rhino_depth_scene_create(&camera, width, height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene)); };

    SECTION("One out-of-range vertex rejects the entire scene") {
        REQUIRE(ground->FaceCount() > 1);
        ground->m_F[0].vi[0] = ground->VertexCount();
        CHECK(capture() == rhino_status_declined);
        CHECK(scene == nullptr);
    }

    SECTION("Bands preserve coverage and occlusion after both source meshes are gone") {
        ON_DepthImage reference;
        REQUIRE(reference.SetProjection(camera, width, height, ON_nil_uuid));
        reference.EraseImageDepth(ON_DBL_MAX);
        reference.EraseImageId(0U);
        REQUIRE(reference.DrawMesh(*ground, nullptr, objects.back().id, nullptr));
        REQUIRE(reference.DrawMesh(*raised, nullptr, objects.front().id, nullptr));
        const auto offset = GENERATE(0, 1);
        std::ranges::rotate(objects, std::ranges::next(objects.begin(), offset, objects.end()));
        REQUIRE(capture() == rhino_status_done);
        ground.reset();
        raised.reset();
        std::array<double, pixels> depths{};
        std::array<std::uint32_t, pixels> ids{};
        const auto band = GENERATE(1U, 2U, 4U, height);
        std::ranges::for_each(std::views::indices(height) | std::views::stride(band), [&](unsigned top) {
            const auto rows = std::min(band, height - top);
            const auto first = std::size_t{top} * width;
            REQUIRE(rhino_depth_scene_render(scene.get(), top, rows, std::span{depths}.subspan(first).data(), std::span{ids}.subspan(first).data(), std::size_t{rows} * width) == rhino_status_done);
        });
        CHECK(ids.front() == 29U);
        CHECK_THAT(depths.front(), Catch::Matchers::WithinAbs(22.0, ON_ZERO_TOLERANCE));
        CHECK(ids[pixels / 2U] == 31U);
        CHECK_THAT(depths[pixels / 2U], Catch::Matchers::WithinAbs(17.0, ON_ZERO_TOLERANCE));
        std::ranges::for_each(std::views::indices(pixels), [&](std::size_t index) {
            const auto row = static_cast<unsigned>(index / width);
            const auto column = static_cast<unsigned>(index % width);
            ON__UINT_PTR expected_id{};
            double expected_depth{};
            CAPTURE(offset, band, row, column);
            REQUIRE(reference.GetPixel(column, height - 1U - row, &expected_id, &expected_depth));
            REQUIRE(expected_id != 0U);
            CHECK(ids[index] == expected_id);
            CHECK_THAT(depths[index], Catch::Matchers::WithinAbs(expected_depth, ON_ZERO_TOLERANCE));
        });
    }
}
