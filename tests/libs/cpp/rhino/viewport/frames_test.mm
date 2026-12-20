#include <RhinoSdkDisplayEngine_GDI.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <functional>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <stdexcept>
#include <utility>
#include <vector>

#include "rhino/library_session.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/top_view.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"
#include "rhino/viewport/depth.h"
#include "rhino/viewport/drawings.h"
#include "rhino/viewport/frames.h"

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

enum class Save_result : std::uint8_t { accepted, unavailable, failed };

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float canary = -31.0F;
constexpr std::int32_t edge = std::numeric_limits<std::int32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

struct Buffers {
    static constexpr int width = 4;
    static constexpr int height = 7;

    static constexpr auto index(int row, int column) noexcept -> std::size_t { return static_cast<std::size_t>(row) * std::size_t{width} + static_cast<std::size_t>(column); }

    std::array<float, std::size_t{width} * std::size_t{height}> depth = [] static {
        decltype(depth) values{};
        std::ranges::transform(std::views::indices(values.size()), values.begin(), [](std::size_t index) static { return static_cast<float>(index + 1U) / 32.0F; });
        return values;
    }();
    int back = 73;
    bool color = true;

    auto operator==(const Buffers&) const -> bool = default;
};

struct Depth_failure {
    unsigned clears{};
    ON_3dPoint camera{};
    std::optional<ON_3dPoint> light{};
};

struct Frame_state {
    Buffers buffers{};
    std::optional<Depth_failure> failure{};
    unsigned driver_calls{};
    std::optional<int> readable_rows{};
    std::optional<std::array<int, 4>> region{};
    Save_result saves_depth = Save_result::accepted;
    bool saves_back = true;
    bool restores_depth = true;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Frame_engine final : public CRhinoDisplayEngine_GDI {
public:
    auto state() & [[clang::lifetimebound]] -> Frame_state& { return state_; }

    auto balanced() const -> bool { return !underflow_ && saved_back_.empty() && saved_depth_.empty() && saved_color_.empty(); }

    auto AddLight(const ON_Light& light) -> void override { lights_.push_back(light); }

    auto LightCount() const -> int override { return static_cast<int>(lights_.size()); }

    auto ClearLights() -> void override { lights_.clear(); }

    auto GetLight(int index) const -> const ON_Light* override { return index >= 0 && std::cmp_less(index, lights_.size()) ? &lights_[static_cast<std::size_t>(index)] : nullptr; }

    auto HasDepthBuffer() -> bool override { return true; }

    auto GetDepthBuffer(float* out, int left, int bottom, int across, int rows) -> bool override {
        state_.region = std::array{left, bottom, across, rows};
        const bool fits = out != nullptr && left >= 0 && bottom >= 0 && across > 0 && rows > 0 && std::int64_t{left} + across <= Buffers::width && std::int64_t{bottom} + rows <= Buffers::height;
        const int copied = fits ? std::min(state_.readable_rows.value_or(rows), rows) : 0;
        std::ranges::copy(std::views::indices(copied) | std::views::transform([&](int row) {
            return std::span{state_.buffers.depth}.subspan(Buffers::index(bottom + row, left), static_cast<std::size_t>(across));
        }) | std::views::join,
            out);
        return fits && copied == rows;
    }

    auto SaveBackBuffer() -> bool override { return save(saved_back_, state_.buffers.back, state_.saves_back); }

    auto RestoreBackBuffer() -> bool override { return restore(saved_back_, state_.buffers.back); }

    auto CanSaveDepthBuffer() -> bool override { return state_.saves_depth != Save_result::unavailable; }

    auto SaveDepthBuffer() -> bool override { return save(saved_depth_, state_.buffers.depth, state_.saves_depth == Save_result::accepted); }

    auto RestoreDepthBuffer() -> bool override { return restore(saved_depth_, state_.buffers.depth) && state_.restores_depth; }

    auto ClearDepthBuffer() -> void override {
        ++state_.driver_calls;
        state_.buffers.depth.fill(1.0F);
        std::ranges::for_each(state_.failure, [this](Depth_failure& failure) {
            ++failure.clears;
            failure.camera = VP().CameraLocation();
            failure.light = lights_.size() == 1UZ ? std::optional{lights_.front().Location()} : std::nullopt;
            throw std::runtime_error{"frame driver failed during depth clear"};
        });
    }

    auto PushColorWriting(bool enabled) -> void override {
        ++state_.driver_calls;
        saved_color_.push_back(state_.buffers.color);
        state_.buffers.color = enabled;
    }

    auto PopColorWriting() -> bool override { return restore(saved_color_, state_.buffers.color) && state_.buffers.color; }

    using CRhinoDisplayEngine::ClearFrameBuffer;
    using CRhinoDisplayEngine::DrawPoints;
    using CRhinoDisplayEngine::DrawPolylines;
    using CRhinoDisplayEngine::DrawString;

    auto ClearFrameBuffer(const ON_Color&, const ON_Color&, const ON_Color&, const ON_Color&) -> void override { std::abort(); }

    auto DrawPoints(int, const CRhPointData*, CRhinoCacheHandle*) -> void override { std::abort(); }

    auto DrawPolylines(const CRhinoClippingVertexCollection*, int) -> void override { std::abort(); }

    auto Draw2dLines(const ON_2fPoint*, int, bool, ON_Color, float, RhinoDashStyle, bool) -> void override { std::abort(); }

    auto DrawRoundedRectangle(ON_2fPoint, float, float, float, ON_Color, float, ON_Color) -> void override { std::abort(); }

    auto DrawDot(const ON_TextDot&, bool, ON_Color, ON_Color, ON_Color, CRhinoCacheHandle*) -> void override { std::abort(); }

    auto DrawString(const wchar_t*, const ON_Xform&, const ON_Font*, const ON_Color&, ON::TextHorizontalAlignment, ON::TextVerticalAlignment, CRhinoCacheHandle*) -> void override { std::abort(); }

    auto DrawString(const wchar_t*, const ON_Color&, const ON_2dPoint&, bool, float, const ON_Font*) -> void override { std::abort(); }

private:
    template <typename Value>
    auto save(std::vector<Value>& stack, const Value& current, bool accepted) -> bool {
        ++state_.driver_calls;
        stack.append_range(accepted ? std::optional<const Value&>{current} : std::nullopt);
        return accepted;
    }

    template <typename Value>
    auto restore(std::vector<Value>& stack, Value& destination) -> bool {
        ++state_.driver_calls;
        const bool available = !stack.empty();
        underflow_ = underflow_ || !available;
        const auto pop = [&] {
            destination = stack.back();
            stack.pop_back();
            return true;
        };
        return available && pop();
    }

    bool underflow_{};
    Frame_state state_{};
    std::vector<ON_Light> lights_{};
    std::vector<decltype(Buffers::depth)> saved_depth_{};
    std::vector<int> saved_back_{};
    std::vector<bool> saved_color_{};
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
    Frame_state& state = pipeline.driver.state();
    rhino_frame_scope scope{
        .kind = rhino_frame_scope_kind_projection,
        .reserved = 0U,
        .data = {
            .projection = {
                .projection = nullptr,
                .lights = nullptr,
                .clipping = nullptr,
                .flags = static_cast<rhino_frame_push_flags>(rhino_frame_push_flags_clears_depth | rhino_frame_push_flags_saves_back_buffer | rhino_frame_push_flags_disables_color_write),
                .reserved = 0U
            }
        }
    };

    Frame() {
        pipeline.driver.SetCamera(viewport.VP());
        pipeline.SetFrameSize(Buffers::width, Buffers::height);
        REQUIRE(state.buffers.color);
        state.driver_calls = 0U;
        state.region.reset();
    }

    auto prior_frame() & [[clang::lifetimebound]] {
        const auto pop = std::bind_front<rhino_frame_pop>(&pipeline);
        return std::unique_ptr<rhino_prior_frame, decltype(pop)>{nullptr, pop};
    }

    auto push() & [[clang::lifetimebound]] {
        auto prior = prior_frame();
        REQUIRE(rhino_frame_push(&pipeline, &scope, std::out_ptr(prior)) == rhino_status_done);
        REQUIRE(prior != nullptr);
        return prior;
    }

    auto check_refusal(rhino_status reason) -> void {
        auto prior = prior_frame();
        CHECK(rhino_frame_push(&pipeline, &scope, std::out_ptr(prior)) == reason);
        CHECK(prior == nullptr);
    }
};

struct Depth_read {
    std::vector<float> guarded;
    std::array<float, 2> extrema{canary, canary};
    rhino_status status;

    Depth_read(Frame_pipeline& pipeline, int frame_height, rhino_region area, std::size_t count)
        : guarded(count + 2U, canary), status{rhino_depth_read(&pipeline, frame_height, area, std::span{guarded}.subspan(1U, count).data(), count, &extrema.front(), &extrema.back())} {}

    auto check_untouched() const -> void {
        CHECK(std::ranges::count(guarded, canary) == std::ssize(guarded));
        CHECK(extrema == std::array{canary, canary});
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Frame, "A cropped depth read reverses rows and limits extrema to the requested pixels", "[rhino][viewport]") {
    const auto frame_height = GENERATE(5, Buffers::height);
    const auto area = GENERATE(rhino_region{0, 0, 4, 4}, rhino_region{1, 1, 2, 3}, rhino_region{3, 4, 1, 1});
    const auto expected = std::views::indices(area.width * area.height) | std::views::transform([&](int pixel) {
        const auto row = frame_height - 1 - area.y - pixel / area.width;
        return state.buffers.depth[Buffers::index(row, area.x + pixel % area.width)];
    }) | std::ranges::to<std::vector>();
    const Depth_read read{pipeline, frame_height, area, expected.size()};
    REQUIRE(read.status == rhino_status_done);
    CHECK(state.region == std::array{area.x, frame_height - area.y - area.height, area.width, area.height});
    CHECK_THAT(std::span{read.guarded}.subspan(1U, expected.size()), Catch::Matchers::RangeEquals(expected));
    CHECK(std::array{read.guarded.front(), read.guarded.back()} == std::array{canary, canary});
    const auto [nearest, farthest] = std::ranges::minmax(expected);
    CHECK(read.extrema == std::array{nearest, farthest});
}

TEST_CASE_METHOD(Frame, "Invalid depth rectangles and undersized buffers do not touch the driver or output", "[rhino][viewport]") {
    const auto [frame_height, area, count] = GENERATE(Catch::Generators::table<int, rhino_region, std::size_t>(
        {{0, {0, 0, 1, 1}, 1U},
            {8, {0, 0, 1, 1}, 1U},
            {5, {0, 0, 0, 1}, 1U},
            {5, {0, 0, 1, 0}, 1U},
            {5, {-1, 0, 1, 1}, 1U},
            {5, {0, -1, 1, 1}, 1U},
            {5, {3, 0, 2, 1}, 2U},
            {5, {0, 4, 1, 2}, 2U},
            {5, {edge, 0, edge, 1}, 2U},
            {5, {0, edge, 1, edge}, 2U},
            {5, {0, 0, 2, 2}, 3U}}));
    CAPTURE(frame_height, area.x, area.y, area.width, area.height, count);
    const Depth_read read{pipeline, frame_height, area, count};
    CHECK(read.status == rhino_status_invalid);
    CHECK_FALSE(state.region.has_value());
    read.check_untouched();
}

TEST_CASE_METHOD(Frame, "A failed depth transfer cannot publish extrema or overwrite pixels", "[rhino][viewport]") {
    state.readable_rows = GENERATE(0, 1);
    const Depth_read read{pipeline, 5, {.x = 1, .y = 0, .width = 2, .height = 2}, 4U};
    CHECK(read.status == rhino_status_declined);
    CHECK(state.region == std::array{1, 3, 2, 2});
    read.check_untouched();
}

TEST_CASE_METHOD(Frame, "Failure saving a frame unwinds only resources already acquired", "[rhino][viewport]") {
    const auto [saves_back, saves_depth] = GENERATE(Catch::Generators::table<bool, Save_result>({{false, Save_result::accepted}, {true, Save_result::unavailable}, {true, Save_result::failed}}));
    CAPTURE(saves_back, static_cast<int>(saves_depth));
    const auto initial = state.buffers;
    state.saves_back = saves_back;
    state.saves_depth = saves_depth;
    check_refusal(rhino_status_unsupported);
    CHECK(pipeline.driver.balanced());
    CHECK(state.buffers == initial);
}

TEST_CASE_METHOD(Frame, "A nested frame returns to its owner and restores the enclosing buffers even after a depth restore failure", "[rhino][viewport]") {
    const auto initial = state.buffers;
    auto outer = push();
    CHECK(std::ranges::count(state.buffers.depth, 1.0F) == std::ssize(state.buffers.depth));
    CHECK_FALSE(state.buffers.color);
    state.buffers.depth.fill(0.25F);
    state.buffers.back = 19;
    const auto enclosing = state.buffers;
    auto inner = push();
    state.buffers.depth.fill(0.5F);
    state.buffers.back = 38;

    Frame other;
    CHECK(rhino_frame_pop(&other.pipeline, inner.get()) == rhino_status_mismatched);
    CHECK(other.state.driver_calls == 0U);
    state.restores_depth = GENERATE(true, false);
    CHECK(rhino_frame_pop(&pipeline, inner.release()) == (state.restores_depth ? rhino_status_done : rhino_status_declined));
    state.restores_depth = true;
    CHECK(state.buffers == enclosing);

    REQUIRE(rhino_frame_pop(&pipeline, outer.release()) == rhino_status_done);
    CHECK(state.buffers == initial);
    CHECK(pipeline.driver.balanced());
}

TEST_CASE_METHOD(Frame, "Invalid frame flags are refused before touching the driver", "[rhino][viewport]") {
    const auto raw = GENERATE(std::to_underlying(rhino_frame_push_flags_clears_depth_in_place) << 1U,
        std::to_underlying(rhino_frame_push_flags_clears_depth) | std::to_underlying(rhino_frame_push_flags_clears_depth_in_place));
    CAPTURE(raw);
    scope.data.projection.flags = static_cast<rhino_frame_push_flags>(raw);
    check_refusal(rhino_status_invalid);
    CHECK(state.driver_calls == 0U);
}

TEST_CASE_METHOD(Frame, "Failure after the depth buffer was cleared restores the complete previous frame", "[rhino][viewport]") {
    const auto projection = pipeline.VP().ViewProjectionContentHash();
    ON_Viewport changed{pipeline.VP()};
    REQUIRE(changed.SetCameraLocation(ON_3dPoint{0.0, 0.0, 30.0}));
    ON_Light original;
    original.SetLocation(ON_3dPoint{2.0, 3.0, 5.0});
    pipeline.driver.AddLight(original);
    ON_Light replacement;
    replacement.SetLocation(ON_3dPoint{7.0, 11.0, 13.0});
    ON_SimpleArray<ON_Geometry*> lights;
    lights.Append(&replacement);
    const auto initial = state.buffers;
    const auto& failure = state.failure.emplace();
    scope.data.projection.projection = &changed;
    scope.data.projection.lights = &lights;
    check_refusal(rhino_status_failed);
    REQUIRE(failure.clears == 1U);
    CHECK_THAT(failure.camera.DistanceTo(changed.CameraLocation()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    REQUIRE(failure.light.has_value());
    CHECK_THAT(failure.light->DistanceTo(replacement.Location()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK(pipeline.driver.balanced());
    CHECK(state.buffers == initial);
    CHECK(pipeline.VP().ViewProjectionContentHash() == projection);
    REQUIRE(pipeline.driver.LightCount() == 1);
    const auto* const restored = pipeline.driver.GetLight(0);
    REQUIRE(restored != nullptr);
    CHECK_THAT(restored->Location().DistanceTo(original.Location()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
}

TEST_CASE("Bitmap capture accepts the engine's packed and padded rows and rejects incomplete rows", "[rhino][viewport]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    const auto [stride, bytes, expected] = GENERATE(Catch::Generators::table<std::size_t, std::size_t, rhino_status>(
        {{0U, 16U, rhino_status_done},
            {8U, 16U, rhino_status_done},
            {12U, 24U, rhino_status_done},
            {0U, 15U, rhino_status_invalid},
            {7U, 14U, rhino_status_invalid},
            {9U, 18U, rhino_status_invalid}}));
    CAPTURE(stride, bytes);
    std::array<std::uint8_t, 24> pixels{};
    const rhino_drawing drawing{
        .kind = rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = pixels.data(),
                .length = bytes,
                .stride = stride,
                .region = {.x = 0, .y = 0, .width = 2, .height = 2},
                .format = rhino_pixel_format_bgra8,
                .pixel_size = sizeof(std::uint32_t),
                .bottom_up = false,
                .reserved = {}
            }
        }
    };
    rhino_handle handle{};
    CHECK(rhino_drawing_add(library.ownership.get(), &drawing, &handle) == expected);
    CHECK((handle.pool != 0U) == (expected == rhino_status_done));
}

TEST_CASE_METHOD(Frame, "Object previews require the main thread before looking up the outlined object", "[rhino][viewport]") {
    rhino_preview preview{};
    preview.kind = GENERATE(rhino_preview_kind_silhouette, rhino_preview_kind_technical_wires);
    preview.object.id = test::new_uuid();
    CHECK(test::worker_then_caller(rhino_preview_draw, &pipeline, &preview) == std::array{rhino_status_declined, rhino_status_missing});
}

TEST_CASE_METHOD(Frame, "Frame metadata and explicit display modes cannot access global state on a worker", "[rhino][viewport]") {
    const auto mode = test::new_uuid();
    rhino_frame frame{};
    frame.serial = 1U;
    CHECK(test::off_main_thread(rhino_frame_read, &pipeline, ON_ZERO_TOLERANCE, &frame) == rhino_status_declined);
    CHECK(frame.serial == 0U);

    rhino_frame_image image{};
    image.mode = &mode;
    image.kind = rhino_frame_image_kind_wires;
    image.width = Buffers::width;
    image.height = Buffers::height;
    image.scale = 1;
    unsigned deliveries{};
    CHECK(test::worker_then_caller(rhino_frame_image_read, &pipeline, &image, test::counting_rows(deliveries)) == std::array{rhino_status_declined, rhino_status_missing});
    CHECK(deliveries == 0U);

    scope = {.kind = rhino_frame_scope_kind_nested, .reserved = 0U, .data = {.nested = {.mode = &mode, .channels = 0U, .level = 0, .active = false, .reserved = {}}}};
    auto prior = prior_frame();
    CHECK(test::off_main_thread(rhino_frame_push, &pipeline, &scope, std::out_ptr(prior)) == rhino_status_declined);
    CHECK(prior == nullptr);
    check_refusal(rhino_status_missing);
}
