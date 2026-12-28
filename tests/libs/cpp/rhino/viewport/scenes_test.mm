#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <opennurbs_plus_idimage.h>
#include <rhinoSdkMeshObject.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <vector>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/pixels.h"
#include "rhino/viewport/depth.h"
#include "rhino_host/top_view.hpp"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::size_t columns = 12UZ;
constexpr std::size_t rows = 9UZ;
constexpr rhino_region whole{.x = 0, .y = 0, .width = static_cast<int>(columns), .height = static_cast<int>(rows)};
constexpr double eye = 20.0;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Samples {
    std::vector<double> depths;
    std::vector<std::uint32_t> ids;

    explicit Samples(std::size_t count)
        : depths(count, -1.0), ids(count, 53U) {}

    auto operator==(const Samples&) const -> bool = default;
};

struct Captured_scene {
    std::unique_ptr<rhino_depth_scene, std::constant_wrapper<rhino_depth_scene_destroy>> scene{};
    rhino_status status;

    Captured_scene(const ON_Viewport& camera, std::span<const rhino_depth_object> objects)
        : status{rhino_depth_scene_create(&camera, columns, rows, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene))} {}

    auto sample(rhino_region area, Samples& output, rhino_cancellation cancellation, unsigned workers) const -> rhino_status {
        const rhino_depth_request request{
            .area = area,
            .comparison = rhino_depth_comparison_nearer,
            .facing = rhino_depth_facing_both,
            .depths = output.depths.data(),
            .ids = output.ids.data(),
            .triangles = nullptr,
            .count = output.ids.size(),
            .cancellation = cancellation,
            .workers = workers,
            .bands_per_worker = 4U
        };
        return rhino_depth_scene_sample(scene.get(), &request);
    }
};

auto projection() -> ON_Viewport {
    ON::Begin();
    const auto camera = test::Top_view{.port = {whole.width, whole.height}, .pixels_per_unit = 1.0, .eye = eye, .depth = {1.0, 40.0}}.projection();
    REQUIRE(camera.has_value());
    return *camera;
}

auto unit_faces(const ON_Plane& plane, ON_Interval across, ON_Interval along) -> std::unique_ptr<ON_Mesh> {
    std::unique_ptr<ON_Mesh> mesh{RhinoMeshPlane(plane, across, along, static_cast<int>(across.Length()), static_cast<int>(along.Length()))};
    REQUIRE(mesh != nullptr);
    return mesh;
}

auto depth_object(const ON_Geometry& geometry [[clang::lifetimebound]], std::uint32_t id) -> rhino_depth_object {
    return {.geometry = &geometry, .mesh_parameters = nullptr, .id = id, .reserved = 0U};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Captured meshes outlive their sources and match an undivided SDK image, for the frame and a crop of it, in one band or one per row", "[rhino][viewport]") {
    const auto camera = projection();
    auto ground = unit_faces(ON_Plane{ON_3dPoint{0.0, 0.0, -2.0}, ON_3dVector::XAxis, ON_3dVector{0.0, 1.0, 0.25}}, {-7.0, 7.0}, {-5.5, 5.5});
    auto raised = unit_faces(ON_Plane{ON_3dPoint{0.0, 0.0, 3.0}, ON_3dVector::XAxis, ON_3dVector::YAxis}, {-4.0, 1.0}, {-1.5, 3.5});
    const std::array nearest_first{depth_object(*raised, 31U), depth_object(*ground, 29U)};
    const std::array farthest_first{nearest_first.back(), nearest_first.front()};
    ON_DepthImage reference;
    REQUIRE(reference.SetProjection(camera, columns, rows, ON_nil_uuid));
    reference.EraseImageDepth(ON_DBL_MAX);
    reference.EraseImageId(0U);
    REQUIRE(reference.DrawMesh(*ground, nullptr, 29U, nullptr));
    REQUIRE(reference.DrawMesh(*raised, nullptr, 31U, nullptr));
    const bool reversed = GENERATE(false, true);
    const Captured_scene capture{camera, reversed ? farthest_first : nearest_first};
    REQUIRE(capture.status == rhino_status_done);
    ground.reset();
    raised.reset();

    const auto area = GENERATE(whole, rhino_region{.x = 3, .y = 2, .width = 5, .height = 4});
    const auto workers = GENERATE(1U, 3U);
    CAPTURE(reversed, area.width, workers);
    Samples output{static_cast<std::size_t>(area.width) * static_cast<std::size_t>(area.height)};
    REQUIRE(capture.sample(area, output, {}, workers) == rhino_status_done);
    CHECK(std::ranges::contains(output.ids, 29U));
    CHECK(std::ranges::contains(output.ids, 31U));
    std::ranges::for_each(std::views::zip(std::views::iota(0), output.ids, output.depths), [&](const auto& pixel) {
        const auto [index, id, depth] = pixel;
        const auto column = static_cast<unsigned>(area.x + index % area.width);
        const auto row = static_cast<unsigned>(area.y + index / area.width);
        ON__UINT_PTR drawn{};
        double distance{};
        REQUIRE(reference.GetPixel(column, unsigned{rows} - 1U - row, &drawn, &distance));
        CAPTURE(column, row);
        CHECK(id == drawn);
        CHECK_THAT(depth, Catch::Matchers::WithinAbs(distance, ON_ZERO_TOLERANCE));
    });
}

TEST_CASE("A mesh naming a vertex it lacks refuses the whole scene", "[rhino][viewport]") {
    const auto camera = projection();
    const auto mesh = unit_faces(ON_Plane::World_xy, {-7.0, 7.0}, {-5.5, 5.5});
    mesh->m_F[0].vi[0] = mesh->VertexCount();
    const Captured_scene capture{camera, std::array{depth_object(*mesh, 29U)}};
    CHECK(capture.status == rhino_status_declined);
    CHECK(capture.scene == nullptr);
}

TEST_CASE("A band refused or cancelled before it starts leaves both buffers alone, and a retry writes the object and infinity around it", "[rhino][viewport]") {
    const ON_Point point{ON_3dPoint{-3.5, 1.0, 5.0}};
    const Captured_scene capture{projection(), std::array{depth_object(point, 23U)}};
    REQUIRE(capture.status == rhino_status_done);
    const auto [area, count, cancelled, reason] = GENERATE(table<rhino_region, std::size_t, bool, rhino_status>(
        {{whole, rows * columns, true, rhino_status_declined},
            {whole, rows * columns - 1UZ, false, rhino_status_invalid},
            {{0, whole.height - 1, whole.width, 2}, 2UZ * columns, false, rhino_status_invalid},
            {{1, 0, whole.width, 1}, columns, false, rhino_status_invalid},
            {{0, -1, whole.width, 1}, columns, false, rhino_status_invalid},
            {{0, 0, whole.width, 0}, 0UZ, false, rhino_status_invalid}}));
    CAPTURE(area.x, area.y, area.height, count);
    const rhino_cancellation cancellation{.context = nullptr, .requested = [](void*) static { return true; }};
    Samples output{count};
    CHECK(capture.sample(area, output, cancelled ? cancellation : rhino_cancellation{}, 1U) == reason);
    CHECK(output == Samples{count});

    Samples retried{rows * columns};
    REQUIRE(capture.sample(whole, retried, {}, 1U) == rhino_status_done);
    constexpr auto index = 3UZ * columns + 2UZ;
    CHECK(retried.ids[index] == 23U);
    CHECK_THAT(retried.depths[index], Catch::Matchers::WithinAbs(eye - 5.0, ON_ZERO_TOLERANCE));
    CHECK(std::ranges::count(retried.ids, 0U) == std::ssize(retried.ids) - 1);
    CHECK(std::ranges::count(retried.depths, std::numeric_limits<double>::infinity()) == std::ssize(retried.depths) - 1);
}
