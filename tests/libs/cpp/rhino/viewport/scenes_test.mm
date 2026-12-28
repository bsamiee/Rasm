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
#include <iterator>
#include <latch>
#include <limits>
#include <memory>
#include <ranges>
#include <span>
#include <thread>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/viewport/depth.h"
#include "rhino_host/top_view.hpp"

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

    auto point() const -> ON_Point { return ON_Point{ON_3dPoint{column + 0.5 - width / 2.0, height / 2.0 - row - 0.5, elevation}}; }
};

struct Image {
    std::array<double, pixels> depths{};
    std::array<std::uint32_t, pixels> ids{};

    Image() {
        depths.fill(-1.0);
        ids.fill(53U);
    }

    auto operator==(const Image&) const -> bool = default;

    auto check_pixel(std::size_t index, ON__UINT_PTR id, double depth) const -> void {
        CAPTURE(index / width, index % width);
        CHECK(ids[index] == id);
        CHECK_THAT(depths[index], Catch::Matchers::WithinAbs(depth, ON_ZERO_TOLERANCE));
    }

    auto check_sample(const Sample& sample, double eye) const -> void { check_pixel(std::size_t{sample.row} * width + sample.column, sample.id, eye - sample.elevation); }
};

auto band_of(unsigned top, unsigned rows, std::span<double> depths, std::span<std::uint32_t> ids, rhino_cancellation cancellation = {}) -> rhino_depth_request {
    return {
        .area = {.x = 0, .y = static_cast<int>(top), .width = static_cast<int>(width), .height = static_cast<int>(rows)},
        .comparison = rhino_depth_comparison_nearer,
        .facing = rhino_depth_facing_both,
        .depths = depths.data(),
        .ids = ids.data(),
        .count = depths.size(),
        .cancellation = cancellation,
        .workers = 0U,
        .bands_per_worker = 2U
    };
}

struct Captured_scene {
    std::unique_ptr<rhino_depth_scene, std::constant_wrapper<rhino_depth_scene_destroy>> scene{};
    rhino_status status;

    template <std::size_t Count = 0>
    explicit Captured_scene(const ON_Viewport& camera, std::array<rhino_depth_object, Count> objects = {}, int offset = 0) {
        std::ranges::rotate(objects, std::ranges::next(objects.begin(), offset, objects.end()));
        status = rhino_depth_scene_create(&camera, width, height, objects.data(), objects.size(), nullptr, 0U, std::out_ptr(scene));
    }

    auto render(Image& image, unsigned top, unsigned rows, rhino_cancellation cancellation = {}) const -> rhino_status {
        const auto first = std::size_t{top} * width;
        const auto count = std::size_t{rows} * width;
        const auto band = band_of(top, rows, std::span{image.depths}.subspan(first, count), std::span{image.ids}.subspan(first, count), cancellation);
        return rhino_depth_scene_sample(scene.get(), &band);
    }
};

auto projection(double eye) -> ON_Viewport {
    ON::Begin();
    const auto camera = test::Top_view{.port = {width, height}, .pixels_per_unit = 1.0, .eye = eye, .depth = {1.0, 40.0}}.projection();
    REQUIRE(camera.has_value());
    return *camera;
}

auto depth_object(const ON_Geometry& geometry [[clang::lifetimebound]], std::uint32_t id) -> rhino_depth_object {
    return {.geometry = &geometry, .mesh_parameters = nullptr, .id = id, .reserved = 0U};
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
    const auto capture = [&] {
        const auto points = std::array{foreground.point(), hidden.point(), below.point()};
        return Captured_scene{camera, std::array{depth_object(points[0], foreground.id), depth_object(points[1], hidden.id), depth_object(points[2], below.id)}, offset};
    }();
    REQUIRE(capture.status == rhino_status_done);
    REQUIRE(capture.scene != nullptr);
    Image image;
    std::latch start{2};
    rhino_status upper = rhino_status_failed;
    std::jthread worker{[&] {
        start.arrive_and_wait();
        upper = capture.render(image, 0U, split);
    }};
    start.arrive_and_wait();
    const auto lower = capture.render(image, split, height - split);
    worker.join();
    REQUIRE(std::array{upper, lower} == std::array{rhino_status_done, rhino_status_done});
    std::ranges::for_each(visible, [&](const Sample& sample) { image.check_sample(sample, eye); });
    const auto empty = static_cast<std::ptrdiff_t>(pixels - visible.size());
    CHECK(std::ranges::count(image.ids, 0U) == empty);
    CHECK(std::ranges::count(image.depths, std::numeric_limits<double>::infinity()) == empty);
}

TEST_CASE("An invalid band cannot erase either buffer", "[rhino][viewport]") {
    const Captured_scene capture{projection(20.0)};
    REQUIRE(capture.status == rhino_status_done);
    const auto [top, rows, count] =
        GENERATE(table<unsigned, unsigned, std::size_t>({{0U, height, pixels - 1U}, {height - 1U, 2U, width * 2U}, {static_cast<unsigned>(std::numeric_limits<int>::max()), 1U, width}, {0U, 0U, 0U}}));
    CAPTURE(top, rows, count);
    Image image;
    const auto band = band_of(top, rows, std::span{image.depths}.first(count), std::span{image.ids}.first(count));
    CHECK(rhino_depth_scene_sample(capture.scene.get(), &band) == rhino_status_invalid);
    CHECK(image == Image{});
}

TEST_CASE("Cancellation leaves both buffers intact and a retry renders the same captured scene", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    const Sample sample{.column = 2U, .row = 3U, .elevation = 5.0, .id = 23U};
    const auto capture = [&] {
        const auto point = sample.point();
        return Captured_scene{camera, std::array{depth_object(point, sample.id)}};
    }();
    REQUIRE(capture.status == rhino_status_done);
    Image image;
    const rhino_cancellation cancellation{.context = nullptr, .requested = [](void*) static { return true; }};
    CHECK(capture.render(image, 0U, height, cancellation) == rhino_status_declined);
    CHECK(image == Image{});
    REQUIRE(capture.render(image, 0U, height) == rhino_status_done);
    image.check_sample(sample, camera.CameraLocation().z);
    CHECK(std::ranges::count(image.ids, 0U) == std::ssize(image.ids) - 1);
}

TEST_CASE("Mesh capture preserves every face and matches an unsplit SDK image", "[rhino][viewport]") {
    const auto camera = projection(20.0);
    const auto unit_faces = [](double elevation, ON_Interval across, ON_Interval along) static {
        const ON_Plane plane{ON_3dPoint{0.0, 0.0, elevation}, ON_3dVector::XAxis, ON_3dVector::YAxis};
        std::unique_ptr<ON_Mesh> mesh{RhinoMeshPlane(plane, across, along, static_cast<int>(across.Length()), static_cast<int>(along.Length()))};
        REQUIRE(mesh);
        return mesh;
    };
    auto ground = unit_faces(-2.0, {-7.0, 7.0}, {-5.5, 5.5});
    auto raised = unit_faces(3.0, {-4.0, 1.0}, {-1.5, 3.5});
    const std::array objects{depth_object(*raised, 31U), depth_object(*ground, 29U)};

    SECTION("One out-of-range vertex rejects the entire scene") {
        REQUIRE(ground->FaceCount() > 1);
        ground->m_F[0].vi[0] = ground->VertexCount();
        const Captured_scene capture{camera, objects};
        CHECK(capture.status == rhino_status_declined);
        CHECK(capture.scene == nullptr);
    }

    SECTION("Bands preserve coverage and occlusion after both source meshes are gone") {
        ON_DepthImage reference;
        REQUIRE(reference.SetProjection(camera, width, height, ON_nil_uuid));
        reference.EraseImageDepth(ON_DBL_MAX);
        reference.EraseImageId(0U);
        REQUIRE(reference.DrawMesh(*ground, nullptr, objects.back().id, nullptr));
        REQUIRE(reference.DrawMesh(*raised, nullptr, objects.front().id, nullptr));
        const auto offset = GENERATE(0, 1);
        const Captured_scene capture{camera, objects, offset};
        REQUIRE(capture.status == rhino_status_done);
        ground.reset();
        raised.reset();
        Image image;
        const auto band = GENERATE(1U, 2U, 4U, height);
        CAPTURE(offset, band);
        std::ranges::for_each(std::views::indices(height) | std::views::stride(band), [&](unsigned top) { REQUIRE(capture.render(image, top, std::min(band, height - top)) == rhino_status_done); });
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
