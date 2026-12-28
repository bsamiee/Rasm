#include <RhinoSdkDisplayEngine_GDI.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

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

#include "rhino/errors.h"
#include "rhino/pixels.h"
#include "rhino/viewport/depth.h"
#include "rhino/viewport/frames.h"
#include "rhino_host/library_session.hpp"
#include "rhino_host/top_view.hpp"
#include "testing/string_makers.hpp"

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

struct Frame_engine final : CRhinoDisplayEngine_GDI {
    std::array<int, 3> contents{73, 11, 1};
    std::array<std::vector<int>, 3> saved{};
    std::vector<ON_Light> lights{light_at(prior_elevation)};
    Frame_fault fault = Frame_fault::none;
    std::optional<std::runtime_error> clear_failure{};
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

    auto GetDepthBuffer(float* out, int, int, int across, int rows) -> bool override {
        std::ranges::fill_n(out, std::ptrdiff_t{across} * rows, 0.5F);
        return true;
    }

    auto SaveBackBuffer() -> bool override { return save(Frame_buffer::back, fault != Frame_fault::back_unsaved); }

    auto RestoreBackBuffer() -> bool override { return restore(Frame_buffer::back); }

    auto CanSaveDepthBuffer() -> bool override { return fault != Frame_fault::depth_unsavable; }

    auto SaveDepthBuffer() -> bool override { return save(Frame_buffer::depth, fault != Frame_fault::depth_unsaved); }

    auto RestoreDepthBuffer() -> bool override { return restore(Frame_buffer::depth) && fault != Frame_fault::depth_unrestored; }

    auto ClearDepthBuffer() -> void override {
        contents[std::to_underlying(Frame_buffer::depth)] = 0;
        std::ranges::for_each(clear_failure, [](const std::runtime_error& failure) static { throw failure; });
    }

    auto PushColorWriting(bool enabled) -> void override {
        const auto slot = std::to_underlying(Frame_buffer::color);
        saved[slot].push_back(std::exchange(contents[slot], enabled ? 1 : 0));
    }

    auto PopColorWriting() -> bool override { return restore(Frame_buffer::color); }

private:
    auto save(Frame_buffer buffer, bool accepted) -> bool {
        const auto slot = std::to_underlying(buffer);
        saved[slot].append_range(accepted ? std::optional{contents[slot]} : std::nullopt);
        return accepted;
    }

    auto restore(Frame_buffer buffer) -> bool {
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
    CRhinoViewport viewport = [] static {
        ON::Begin();
        return CRhinoViewport{};
    }();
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
    }

    auto push(rhino_status expected) & [[clang::lifetimebound]] {
        const auto pop = std::bind_front<rhino_frame_pop>(&pipeline);
        std::unique_ptr<rhino_prior_frame, decltype(pop)> prior{nullptr, pop};
        REQUIRE(rhino_frame_push(&pipeline, &change, std::out_ptr(prior)) == expected);
        return prior;
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Frame, "A frame the driver cannot save or clear leaves its buffers, camera, lights and color writing as they were", "[rhino][viewport]") {
    const auto [fault, clear_failure, reason] = GENERATE(table<Frame_fault, std::optional<std::runtime_error>, rhino_status>(
        {{Frame_fault::back_unsaved, {}, rhino_status_unsupported},
            {Frame_fault::depth_unsavable, {}, rhino_status_unsupported},
            {Frame_fault::depth_unsaved, {}, rhino_status_unsupported},
            {Frame_fault::none, std::runtime_error{"depth clear"}, rhino_status_failed}}));
    CAPTURE(fault);
    auto& driver = pipeline.driver;
    const auto camera = pipeline.VP().ViewProjectionContentHash();
    const auto contents = driver.contents;
    driver.fault = fault;
    driver.clear_failure = clear_failure;
    CHECK(push(reason) == nullptr);
    CHECK(driver.balanced());
    CHECK(driver.contents == contents);
    CHECK(driver.light_elevations() == std::vector{prior_elevation});
    CHECK(pipeline.VP().ViewProjectionContentHash() == camera);
}

TEST_CASE_METHOD(Frame, "A nested frame closes before its owner, on its own pipeline, and gives back the enclosing one even where the depth buffer fails to return", "[rhino][viewport]") {
    auto& driver = pipeline.driver;
    const auto camera = pipeline.VP().ViewProjectionContentHash();
    const auto contents = driver.contents;
    auto outer = push(rhino_status_done);
    CHECK(driver.contents == std::array{contents.front(), 0, 0});
    CHECK(driver.light_elevations() == std::vector{pushed_elevation});
    CHECK_THAT(pipeline.VP().CameraLocation().z, Catch::Matchers::WithinAbs(pushed_elevation, ON_ZERO_TOLERANCE));

    constexpr std::array enclosing{19, 5, 0};
    driver.contents = enclosing;
    auto inner = push(rhino_status_done);
    driver.contents = {38, 9, 0};
    Frame other;
    CHECK(rhino_frame_pop(&other.pipeline, inner.get()) == rhino_status_mismatched);
    CHECK(rhino_frame_pop(&pipeline, outer.get()) == rhino_status_mismatched);

    const auto [fault, reason] = GENERATE(table<Frame_fault, rhino_status>({{Frame_fault::none, rhino_status_done}, {Frame_fault::depth_unrestored, rhino_status_declined}}));
    CAPTURE(fault);
    driver.fault = fault;
    CHECK(rhino_frame_pop(&pipeline, inner.release()) == reason);
    CHECK(driver.contents == enclosing);

    driver.fault = Frame_fault::none;
    CHECK(rhino_frame_pop(&pipeline, outer.release()) == rhino_status_done);
    CHECK(driver.balanced());
    CHECK(driver.contents == contents);
    CHECK(driver.light_elevations() == std::vector{prior_elevation});
    CHECK(pipeline.VP().ViewProjectionContentHash() == camera);
}

TEST_CASE_METHOD(Frame, "A depth rectangle that is empty or reaches past the frame is refused, sums past the integer range included", "[rhino][viewport]") {
    const auto [area, reason] = GENERATE(table<rhino_region, rhino_status>(
        {{whole, rhino_status_done},
            {{0, 0, 0, 1}, rhino_status_invalid},
            {{-1, 0, 1, 1}, rhino_status_invalid},
            {{3, 0, 2, 1}, rhino_status_invalid},
            {{0, 6, 1, 2}, rhino_status_invalid},
            {{edge, 0, edge, 1}, rhino_status_invalid}}));
    CAPTURE(area.x, area.y, area.width, area.height);
    const rhino_depth_source source{.pipeline = &pipeline};
    const rhino_depth_view view{.region = &area};
    unsigned deliveries{};
    CHECK(rhino_depth_read(&source, &view, test::counting_rows(deliveries)) == reason);
    CHECK(deliveries == (reason == rhino_status_done ? 1U : 0U));
}
