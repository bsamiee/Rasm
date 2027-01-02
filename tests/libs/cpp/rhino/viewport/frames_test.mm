#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <stdexcept>
#include <utility>
#include <vector>

#include <RhinoSdkDisplayEngine_GDI.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include "rhino/buffers.h"
#include "rhino/errors.h"
#include "rhino/pixels.h"
#include "rhino/viewport/depth.h"
#include "rhino/viewport/frames.h"
#include "rhino_host/library_session.hxx"
#include "rhino_host/top_view.hxx"
#include "testing/string_makers.hxx"

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr std::int32_t edge = std::numeric_limits<std::int32_t>::max();
constexpr rhino_region whole{.x = 0, .y = 0, .width = 4, .height = 7};
constexpr double prior_elevation = 5.0;
constexpr double pushed_elevation = 30.0;

// --- [FIXTURES] ------------------------------------------------------------------------

enum class Frame_buffer : std::uint8_t { back, depth, color };

enum class Frame_fault : std::uint8_t { none, back_unsaved, depth_unsavable, depth_unsaved, depth_unrestored };

auto light_at(double elevation) -> ON_Light {
    ON_Light light;
    light.SetLocation(ON_3dPoint{2.0, 3.0, elevation});
    return light;
}

constexpr auto depth_at(int column, int row) -> float { return static_cast<float>(row * whole.width + column + 1) / 32.0F; }

struct Frame_engine final : CRhinoDisplayEngine_GDI {
    struct Cleared {
        double camera;
        std::vector<double> lights;
    };

    std::array<int, 3> contents{73, 11, 1};
    std::array<std::vector<int>, 3> saved{};
    std::vector<ON_Light> lights{light_at(prior_elevation)};
    Frame_fault fault = Frame_fault::none;
    std::optional<std::runtime_error> clear_failure{};
    std::vector<Cleared> clears{};
    std::optional<std::array<int, 4>> transfer{};
    int readable_rows = whole.height;
    unsigned calls{};
    bool underflow{};

    auto balanced() const -> bool {
        return !underflow && std::ranges::all_of(saved, [](const std::vector<int>& stack) static { return stack.empty(); });
    }

    auto light_elevations() const -> std::vector<double> {
        return lights | std::views::transform([](const ON_Light& light) static { return light.Location().z; }) | std::ranges::to<std::vector>();
    }

    auto AddLight(const ON_Light& light) -> void override { lights.push_back(light); }

    auto LightCount() const -> int override { return static_cast<int>(lights.size()); }

    auto ClearLights() -> void override { lights.clear(); }

    auto GetLight(int index) const -> const ON_Light* override { return &lights[static_cast<std::size_t>(index)]; }

    auto HasDepthBuffer() -> bool override { return true; }

    auto GetDepthBuffer(float* out, int left, int bottom, int across, int rows) -> bool override {
        transfer = std::array{left, bottom, across, rows};
        const auto pixels = std::views::indices(across * std::min(readable_rows, rows));
        std::ranges::transform(pixels, out, [=](int pixel) { return depth_at(left + pixel % across, bottom + pixel / across); });
        return readable_rows >= rows;
    }

    auto SaveBackBuffer() -> bool override { return save(Frame_buffer::back, fault != Frame_fault::back_unsaved); }

    auto RestoreBackBuffer() -> bool override { return restore(Frame_buffer::back); }

    auto CanSaveDepthBuffer() -> bool override { return fault != Frame_fault::depth_unsavable; }

    auto SaveDepthBuffer() -> bool override { return save(Frame_buffer::depth, fault != Frame_fault::depth_unsaved); }

    auto RestoreDepthBuffer() -> bool override { return restore(Frame_buffer::depth) && fault != Frame_fault::depth_unrestored; }

    auto ClearDepthBuffer() -> void override {
        ++calls;
        contents[std::to_underlying(Frame_buffer::depth)] = 0;
        clears.push_back({.camera = VP().CameraLocation().z, .lights = light_elevations()});
        std::ranges::for_each(clear_failure, [] [[noreturn]] (const std::runtime_error& failure) static { throw failure; });
    }

    auto PushColorWriting(bool enabled) -> void override {
        ++calls;
        const auto slot = std::to_underlying(Frame_buffer::color);
        saved[slot].push_back(std::exchange(contents[slot], enabled ? 1 : 0));
    }

    auto PopColorWriting() -> bool override { return restore(Frame_buffer::color); }

private:
    auto save(Frame_buffer buffer, bool accepted) -> bool {
        ++calls;
        const auto slot = std::to_underlying(buffer);
        saved[slot].append_range(accepted ? std::optional{contents[slot]} : std::nullopt);
        return accepted;
    }

    auto restore(Frame_buffer buffer) -> bool {
        ++calls;
        const auto slot = std::to_underlying(buffer);
        const bool held = !saved[slot].empty();
        const auto pop = [&] {
            contents[slot] = saved[slot].back();
            saved[slot].pop_back();
            return true;
        };
        underflow = underflow || !held;
        return held && pop();
    }
};

struct Frame_pipeline final : CRhinoDisplayPipeline {
    Frame_engine& driver = [this] -> Frame_engine& {
        auto engine = std::make_unique<Frame_engine>();
        REQUIRE(AttachEngine(engine.get()));
        return *engine.release();
    }();

    explicit Frame_pipeline(CRhinoViewport& viewport)
        : CRhinoDisplayPipeline{viewport} {}

    Frame_pipeline(Frame_pipeline&&) = delete;
    auto operator=(Frame_pipeline&&) -> Frame_pipeline& = delete;

    ~Frame_pipeline() override { const std::unique_ptr<CRhinoDisplayEngine> detached{DetachEngine()}; }
};

struct Frame {
    CRhinoViewport viewport{};
    Frame_pipeline pipeline{[this] -> CRhinoViewport& {
        REQUIRE(test::Top_view{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}}.bind(viewport));
        return viewport;
    }()};
    ON_Viewport projection{viewport.VP()};
    ON_Light light = light_at(pushed_elevation);
    std::array<const ON_Light*, 1> lights{&light};
    rhino_frame_projection change{
        .projection = &projection,
        .lights = lights.data(),
        .light_count = lights.size(),
        .flags = static_cast<rhino_frame_push_flags>(rhino_frame_push_flags_clears_depth | rhino_frame_push_flags_saves_back_buffer | rhino_frame_push_flags_disables_color_write)
    };

    Frame() {
        REQUIRE(projection.SetCameraLocation(ON_3dPoint{0.0, 0.0, pushed_elevation}));
        pipeline.driver.SetCamera(viewport.VP());
        pipeline.SetFrameSize(whole.width, whole.height);
        pipeline.driver.calls = 0U;
    }

    auto push(rhino_status expected) & [[clang::lifetimebound]] {
        const auto pop = std::bind_front<rhino_frame_pop>(&pipeline);
        std::unique_ptr<rhino_prior_frame, decltype(pop)> prior{nullptr, pop};
        REQUIRE(rhino_frame_push(&pipeline, &change, std::out_ptr(prior)) == expected);
        return prior;
    }
};

struct Depth_read {
    std::vector<float> bottom_up{};
    std::array<float, 2> extrema{};
    unsigned deliveries{};
    rhino_status status{rhino_status_failed};

    Depth_read(Frame_pipeline& pipeline, const rhino_region& area) {
        const rhino_depth_source source{.pipeline = &pipeline};
        const rhino_depth_view view{.region = &area};
        const rhino_rows snapshots{.context = this, .receive = [](void* context, const void* rows, std::size_t, ON_Geometry**) static {
                                       const auto& snapshot = *static_cast<const rhino_depth_snapshot*>(rows);
                                       auto& read = *static_cast<Depth_read*>(context);
                                       read.bottom_up.assign_range(std::views::counted(snapshot.bottom_up, std::ptrdiff_t{snapshot.area.width} * snapshot.area.height));
                                       read.extrema = {snapshot.nearest, snapshot.farthest};
                                       ++read.deliveries;
                                       return rhino_status_done;
                                   }};
        status = rhino_depth_read(&source, &view, snapshots);
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

// --- [DEPTHS]

TEST_CASE_METHOD(Frame, "A cropped depth read keeps the rows of the buffer and limits its range to the requested pixels", "[rhino][viewport]") {
    const auto area = GENERATE(rhino_region{0, 0, 4, 4}, rhino_region{1, 1, 2, 3}, rhino_region{3, 4, 1, 1}, whole);
    CAPTURE(area.x, area.y, area.width, area.height);
    const auto bottom = whole.height - area.y - area.height;
    const auto expected = std::views::indices(area.width * area.height)
                          | std::views::transform([&](int pixel) { return depth_at(area.x + pixel % area.width, bottom + pixel / area.width); })
                          | std::ranges::to<std::vector>();
    const Depth_read read{pipeline, area};
    REQUIRE(read.status == rhino_status_done);
    CHECK(read.deliveries == 1U);
    CHECK(pipeline.driver.transfer == std::array{area.x, bottom, area.width, area.height});
    CHECK_THAT(read.bottom_up, Catch::Matchers::RangeEquals(expected));
    CHECK(read.extrema == std::array{expected.front(), expected.back()});
}

TEST_CASE_METHOD(Frame, "Depth rectangles outside the frame touch neither the driver nor the receiver", "[rhino][viewport]") {
    const auto area = GENERATE(rhino_region{0, 0, 0, 1},
        rhino_region{0, 0, 1, 0},
        rhino_region{-1, 0, 1, 1},
        rhino_region{0, -1, 1, 1},
        rhino_region{3, 0, 2, 1},
        rhino_region{0, 6, 1, 2},
        rhino_region{edge, 0, edge, 1},
        rhino_region{0, edge, 1, edge});
    CAPTURE(area.x, area.y, area.width, area.height);
    const Depth_read read{pipeline, area};
    CHECK(read.status == rhino_status_invalid);
    CHECK_FALSE(pipeline.driver.transfer.has_value());
    CHECK(read.deliveries == 0U);
}

TEST_CASE_METHOD(Frame, "A failed depth transfer delivers nothing", "[rhino][viewport]") {
    pipeline.driver.readable_rows = GENERATE(0, 1);
    const Depth_read read{pipeline, {.x = 1, .y = 0, .width = 2, .height = 2}};
    CHECK(read.status == rhino_status_declined);
    CHECK(pipeline.driver.transfer == std::array{1, 5, 2, 2});
    CHECK(read.deliveries == 0U);
}

// --- [SCOPES]

TEST_CASE_METHOD(Frame, "Omitting lights preserves the rig and an empty replacement clears it only within the frame", "[rhino][viewport]") {
    const bool replace = GENERATE(false, true);
    change.lights = replace ? lights.data() : nullptr;
    change.light_count = 0U;
    auto prior = push(rhino_status_done);
    CHECK(pipeline.driver.light_elevations() == (replace ? std::vector<double>{} : std::vector{prior_elevation}));
    prior.reset();
    CHECK(pipeline.driver.light_elevations() == std::vector{prior_elevation});
}

TEST_CASE_METHOD(Frame, "A nonempty light replacement needs storage before any buffer is saved", "[rhino][viewport]") {
    change.lights = nullptr;
    CHECK(push(rhino_status_invalid) == nullptr);
    CHECK(pipeline.driver.calls == 0U);
}

TEST_CASE_METHOD(Frame, "Failure saving a frame unwinds only resources already acquired", "[rhino][viewport]") {
    auto& driver = pipeline.driver;
    driver.fault = GENERATE(Frame_fault::back_unsaved, Frame_fault::depth_unsavable, Frame_fault::depth_unsaved);
    CAPTURE(driver.fault);
    const auto contents = driver.contents;
    CHECK(push(rhino_status_unsupported) == nullptr);
    CHECK(driver.balanced());
    CHECK(driver.contents == contents);
}

TEST_CASE_METHOD(Frame, "A missing clipping subject restores the projection, lights and buffers", "[rhino][viewport]") {
    const auto missing = test::new_uuid();
    change.stands_for_outermost_first = &missing;
    change.stands_for_count = 1U;
    const auto contents = pipeline.driver.contents;
    const auto camera = pipeline.VP().ViewProjectionContentHash();
    CHECK(push(rhino_status_missing) == nullptr);
    CHECK(pipeline.driver.balanced());
    CHECK(pipeline.driver.contents == contents);
    CHECK(pipeline.driver.light_elevations() == std::vector{prior_elevation});
    CHECK(pipeline.VP().ViewProjectionContentHash() == camera);
}

TEST_CASE_METHOD(Frame, "A nested frame returns to its owner and restores the enclosing buffers even after a depth restore failure", "[rhino][viewport]") {
    auto& driver = pipeline.driver;
    const auto contents = driver.contents;
    auto outer = push(rhino_status_done);
    CHECK(driver.contents == std::array{contents.front(), 0, 0});
    constexpr std::array enclosing{19, 5, 0};
    driver.contents = enclosing;
    auto inner = push(rhino_status_done);
    driver.contents = {38, 9, 0};

    Frame other;
    CHECK(rhino_frame_pop(&other.pipeline, inner.get()) == rhino_status_mismatched);
    CHECK(other.pipeline.driver.calls == 0U);

    const auto [fault, reason] = GENERATE(table<Frame_fault, rhino_status>({{Frame_fault::none, rhino_status_done}, {Frame_fault::depth_unrestored, rhino_status_declined}}));
    CAPTURE(fault);
    driver.fault = fault;
    CHECK(rhino_frame_pop(&pipeline, inner.release()) == reason);
    CHECK(driver.contents == enclosing);

    driver.fault = Frame_fault::none;
    CHECK(rhino_frame_pop(&pipeline, outer.release()) == rhino_status_done);
    CHECK(driver.contents == contents);
    CHECK(driver.balanced());
}

TEST_CASE_METHOD(Frame, "Invalid frame flags are refused before touching the driver", "[rhino][viewport]") {
    const auto raw = GENERATE(std::to_underlying(rhino_frame_push_flags_clears_depth_in_place) << 1U,
        std::to_underlying(rhino_frame_push_flags_clears_depth) | std::to_underlying(rhino_frame_push_flags_clears_depth_in_place));
    CAPTURE(raw);
    change.flags = static_cast<rhino_frame_push_flags>(raw);
    CHECK(push(rhino_status_invalid) == nullptr);
    CHECK(pipeline.driver.calls == 0U);
}

TEST_CASE_METHOD(Frame, "Failure after the depth buffer was cleared restores the complete previous frame", "[rhino][viewport]") {
    auto& driver = pipeline.driver;
    const auto camera = pipeline.VP().ViewProjectionContentHash();
    const auto contents = driver.contents;
    driver.clear_failure.emplace("depth clear");
    CHECK(push(rhino_status_failed) == nullptr);
    REQUIRE(driver.clears.size() == 1U);
    CHECK_THAT(driver.clears.front().camera, Catch::Matchers::WithinAbs(pushed_elevation, ON_ZERO_TOLERANCE));
    CHECK(driver.clears.front().lights == std::vector{pushed_elevation});
    CHECK(driver.balanced());
    CHECK(driver.contents == contents);
    CHECK(driver.light_elevations() == std::vector{prior_elevation});
    CHECK(pipeline.VP().ViewProjectionContentHash() == camera);
}
