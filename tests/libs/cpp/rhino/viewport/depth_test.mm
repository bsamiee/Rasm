#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <iterator>
#include <latch>
#include <limits>
#include <memory>
#include <ranges>
#include <thread>
#include <tuple>
#include <utility>

#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <opennurbs_plus_idimage.h>
#include <rhinoSdkMeshObject.h>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/viewport/depth.h"
#include "rhino_host/top_view.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr unsigned width = 12U;
constexpr unsigned height = 9U;
constexpr std::size_t pixels = std::size_t{width} * height;

// --- [FIXTURES] ------------------------------------------------------------------------

struct Sample {
    unsigned column;
    unsigned row;
    double elevation;
    std::uint32_t id;

    auto point() const -> ON_3dPoint { return ON_3dPoint{column + 0.5 - width / 2.0, height / 2.0 - row - 0.5, elevation}; }
};

struct Image {
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};

    Image() {
        depths.fill(-1.0);
        ids.fill(53U);
    }

    auto operator==(const Image&) const -> bool = default;

    auto band(unsigned top, unsigned rows, rhino_cancellation cancellation = {}) & [[clang::lifetimebound]] -> rhino_depth_request {
        return test::Depth_image{.depths = depths, .ids = ids, .width = width, .workers = 0U, .bands_per_worker = 2U}.band(top, rows, cancellation);
    }

    auto render(const rhino_depth_scene& scene, unsigned top, unsigned rows, rhino_cancellation cancellation = {}) -> rhino_status {
        const auto request = band(top, rows, cancellation);
        return rhino_depth_scene_sample(&scene, &request);
    }

    auto check_pixel(std::size_t index, ON__UINT_PTR id, double depth) const -> void {
        CAPTURE(index / width, index % width);
        CHECK(ids[index] == id);
        CHECK_THAT(depths[index], Catch::Matchers::WithinAbs(depth, ON_ZERO_TOLERANCE));
    }

    auto check_sample(const Sample& sample, double eye) const -> void { check_pixel(std::size_t{sample.row} * width + sample.column, sample.id, eye - sample.elevation); }
};

template <std::size_t Count = 0>
auto capture_scene(const ON_Viewport& camera, std::array<rhino_depth_object, Count> objects = {}, int offset = 0) {
    std::ranges::rotate(objects, std::ranges::next(objects.begin(), offset, objects.end()));
    test::Depth_scene capture{camera, width, height, objects};
    REQUIRE(capture.status == rhino_status_done);
    REQUIRE(capture.scene != nullptr);
    return std::move(capture.scene);
}

auto projection(double eye) -> ON_Viewport {
    const auto camera = test::Top_view{.port = {width, height}, .pixels_per_unit = 1.0, .eye = eye, .depth = {1.0, 40.0}}.projection();
    REQUIRE(camera.has_value());
    return *camera;
}

auto depth_object(const ON_Geometry& geometry [[clang::lifetimebound]], std::uint32_t id) -> rhino_depth_object { return {.geometry = &geometry, .id = id}; }

template <std::size_t Count>
auto capture_points(const ON_Viewport& camera, const std::array<Sample, Count>& samples, int offset = 0) {
    return std::apply([&](const auto&... sample) { return capture_scene(camera, std::array{depth_object(ON_Point{sample.point()}, sample.id)...}, offset); }, samples);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Concurrent top-origin bands keep the nearest captured object at each pixel", "[rhino][viewport]") {
    const auto eye = GENERATE(12.0, 20.0);
    const auto camera = projection(eye);
    const auto offset = GENERATE(0, 1);
    const auto split = GENERATE(1U, 4U, height - 1U);
    CAPTURE(eye, split, offset);
    const std::array visible{Sample{.column = 2U, .row = split - 1U, .elevation = 4.0, .id = 17U}, Sample{.column = width - 1U, .row = split, .elevation = -1.0, .id = 41U}};
    const auto& [foreground, below] = visible;
    const Sample hidden{.column = foreground.column, .row = foreground.row, .elevation = -3.0, .id = 23U};
    const auto scene = capture_points(camera, std::array{foreground, hidden, below}, offset);
    Image image;
    std::latch start{2};
    rhino_status upper = rhino_status_failed;
    std::jthread worker{[&] {
        start.arrive_and_wait();
        upper = image.render(*scene, 0U, split);
    }};
    start.arrive_and_wait();
    const auto lower = image.render(*scene, split, height - split);
    worker.join();
    REQUIRE(std::array{upper, lower} == std::array{rhino_status_done, rhino_status_done});
    std::ranges::for_each(visible, [&](const Sample& sample) { image.check_sample(sample, eye); });
    const auto empty = static_cast<std::ptrdiff_t>(pixels - visible.size());
    CHECK(std::ranges::count(image.ids, 0U) == empty);
    CHECK(std::ranges::count(image.depths, std::numeric_limits<double>::infinity()) == empty);
}

TEST_CASE("An invalid band cannot erase either buffer", "[rhino][viewport]") {
    const auto scene = capture_scene(projection(20.0));
    const auto [top, rows, count] =
        GENERATE(table<unsigned, unsigned, std::size_t>({{0U, height, pixels - 1U}, {height - 1U, 2U, width * 2U}, {static_cast<unsigned>(std::numeric_limits<int>::max()), 1U, width}, {0U, 0U, 0U}}));
    CAPTURE(top, rows, count);
    Image image;
    auto band = image.band(0U, height);
    band.area.y = static_cast<int>(top);
    band.area.height = static_cast<int>(rows);
    band.count = count;
    CHECK(rhino_depth_scene_sample(scene.get(), &band) == rhino_status_invalid);
    CHECK(image == Image{});
}

TEST_CASE("A cropped depth sample resolves ties in draw order and writes only the requested output", "[rhino][viewport]") {
    const auto [comparison, winner] = GENERATE(table<rhino_depth_comparison, unsigned>(
        {{rhino_depth_comparison_nearer, 1U},
            {rhino_depth_comparison_nearer_or_equal, 3U},
            {rhino_depth_comparison_farther, 0U},
            {rhino_depth_comparison_farther_or_equal, 2U},
            {rhino_depth_comparison_always, 4U}}));
    const auto camera = projection(20.0);
    const auto at = [](double elevation, std::uint32_t id) static { return Sample{.column = 7U, .row = 2U, .elevation = elevation, .id = id}; };
    const std::array samples{at(-3.0, 11U), at(5.0, 13U), at(-3.0, 17U), at(5.0, 19U), at(1.0, 23U)};
    const auto& hit = samples[winner];
    const auto scene = capture_points(camera, samples);
    const bool identify = GENERATE(false, true);
    CAPTURE(comparison, identify);
    std::array<double, 4> depths{};
    std::array<std::uint32_t, 4> ids{};
    ids.fill(53U);
    const auto untouched = ids;
    const rhino_depth_request request{
        .area = {.x = static_cast<int>(hit.column) - 1, .y = static_cast<int>(hit.row), .width = 2, .height = 2},
        .comparison = comparison,
        .facing = rhino_depth_facing_both,
        .depths = depths.data(),
        .ids = identify ? ids.data() : nullptr,
        .count = depths.size()
    };
    REQUIRE(rhino_depth_scene_sample(scene.get(), &request) == rhino_status_done);
    CHECK_THAT(depths[1], Catch::Matchers::WithinAbs(camera.CameraLocation().z - hit.elevation, ON_ZERO_TOLERANCE));
    CHECK(std::ranges::count(depths, std::numeric_limits<double>::infinity()) == std::ssize(depths) - 1);
    CHECK(ids == (identify ? std::array{0U, hit.id, 0U, 0U} : untouched));
}

TEST_CASE("A point cloud retains its captured visibility when its source points change", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    const Sample hidden{.column = 4U, .row = 2U, .elevation = 7.0, .id = 13U};
    const Sample exposed{.column = hidden.column, .row = hidden.row, .elevation = -2.0, .id = 17U};
    const Sample visible{.column = 3U, .row = 7U, .elevation = 4.0, .id = hidden.id};
    ON_PointCloud cloud;
    cloud.AppendPoint(hidden.point());
    cloud.AppendPoint(visible.point());
    cloud.SetHiddenPointFlag(0, true);
    const auto scene = capture_scene(camera, std::array{depth_object(cloud, hidden.id), depth_object(ON_Point{exposed.point()}, exposed.id)});
    cloud.SetHiddenPointFlag(0, false);
    cloud.SetHiddenPointFlag(1, true);
    Image image;
    REQUIRE(image.render(*scene, 0U, height) == rhino_status_done);
    image.check_sample(exposed, camera.CameraLocation().z);
    image.check_sample(visible, camera.CameraLocation().z);
    CHECK(std::ranges::count(image.ids, 0U) == std::ssize(image.ids) - 2);
}

TEST_CASE("Overlapping object and triangle buffers reject the band before any pixel is written", "[rhino][viewport]") {
    const auto scene = capture_scene(projection(20.0));
    Image image;
    auto band = image.band(0U, 1U);
    const auto offset = GENERATE(0U, width - 1U);
    CAPTURE(offset);
    band.triangles = &image.ids[offset];
    CHECK(rhino_depth_scene_sample(scene.get(), &band) == rhino_status_invalid);
    CHECK(image == Image{});
    band.triangles = &image.ids[width];
    REQUIRE(rhino_depth_scene_sample(scene.get(), &band) == rhino_status_done);
    CHECK(std::ranges::count(image.ids, 0U) == 2U * width);
    CHECK(std::ranges::count(image.depths, std::numeric_limits<double>::infinity()) == width);
}

TEST_CASE("Cancellation leaves both buffers intact and a retry renders the same captured scene", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    const Sample sample{.column = 2U, .row = 3U, .elevation = 5.0, .id = 23U};
    const auto scene = capture_points(camera, std::array{sample});
    Image image;
    const rhino_cancellation cancellation{.context = nullptr, .requested = [](void*) static { return true; }};
    CHECK(image.render(*scene, 0U, height, cancellation) == rhino_status_declined);
    CHECK(image == Image{});
    REQUIRE(image.render(*scene, 0U, height) == rhino_status_done);
    image.check_sample(sample, camera.CameraLocation().z);
    CHECK(std::ranges::count(image.ids, 0U) == std::ssize(image.ids) - 1);
}

TEST_CASE("Mesh capture preserves every face and matches an unsplit SDK image", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    const auto spacing = GENERATE(1.0, 2.0);
    CAPTURE(spacing);
    const auto grid = [spacing](double elevation, ON_Interval across, ON_Interval along) {
        const ON_Plane plane{ON_3dPoint{0.0, 0.0, elevation}, ON_3dVector::XAxis, ON_3dVector::YAxis};
        std::unique_ptr<ON_Mesh> mesh{RhinoMeshPlane(plane, across, along, static_cast<int>(across.Length() / spacing), static_cast<int>(along.Length() / spacing))};
        REQUIRE(mesh);
        return mesh;
    };
    auto ground = grid(-2.0, {-7.0, 7.0}, {-5.5, 5.5});
    auto raised = grid(3.0, {-4.0, 1.0}, {-1.5, 3.5});
    const std::array objects{depth_object(*raised, 31U), depth_object(*ground, 29U)};

    SECTION("One out-of-range vertex rejects the entire scene") {
        REQUIRE(ground->FaceCount() > 1);
        ground->m_F[0].vi[0] = ground->VertexCount();
        const test::Depth_scene capture{camera, width, height, objects};
        CHECK(capture.status == rhino_status_declined);
        CHECK(capture.scene == nullptr);
    }

    SECTION("Facing selects the upward platform or the reversed ground beneath it") {
        const auto [facing, center, depth, corner] = GENERATE(table<rhino_depth_facing, std::uint32_t, double, std::uint32_t>(
            {{rhino_depth_facing_front, 31U, 17.0, 0U}, {rhino_depth_facing_back, 29U, 22.0, 29U}, {rhino_depth_facing_both, 31U, 17.0, 29U}}));
        CAPTURE(facing);
        ground->Flip();
        const auto scene = capture_scene(camera, objects);
        Image image;
        auto request = image.band(0U, height);
        request.facing = facing;
        REQUIRE(rhino_depth_scene_sample(scene.get(), &request) == rhino_status_done);
        image.check_pixel(pixels / 2U, center, depth);
        CHECK(image.ids.front() == corner);
    }

    SECTION("Bands preserve coverage and occlusion after both source meshes are gone") {
        ON_DepthImage reference;
        REQUIRE(reference.SetProjection(camera, width, height, ON_nil_uuid));
        reference.EraseImageDepth(ON_DBL_MAX);
        reference.EraseImageId(0U);
        REQUIRE(reference.DrawMesh(*ground, nullptr, objects.back().id, nullptr));
        REQUIRE(reference.DrawMesh(*raised, nullptr, objects.front().id, nullptr));
        const auto offset = GENERATE(0, 1);
        const auto scene = capture_scene(camera, objects, offset);
        ground.reset();
        raised.reset();
        Image image;
        const auto band = GENERATE(1U, 2U, 4U, height);
        CAPTURE(offset, band);
        std::ranges::for_each(std::views::indices(height) | std::views::stride(band), [&](unsigned top) { REQUIRE(image.render(*scene, top, std::min(band, height - top)) == rhino_status_done); });
        image.check_pixel(0U, 29U, 22.0);
        image.check_pixel(pixels / 2U, 31U, 17.0);
        std::ranges::for_each(std::views::indices(pixels), [&](std::size_t index) {
            ON__UINT_PTR id{};
            double depth{};
            REQUIRE(reference.GetPixel(static_cast<unsigned>(index % width), height - 1U - static_cast<unsigned>(index / width), &id, &depth));
            REQUIRE(id != 0U);
            image.check_pixel(index, id, depth);
        });
    }
}
