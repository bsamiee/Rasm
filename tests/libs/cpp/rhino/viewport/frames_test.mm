#include <RhinoSdkDisplayEngine_GDI.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdlib>
#include <exception>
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

struct Frame_state {
    static constexpr int width = 4;
    static constexpr int height = 7;
    static constexpr std::size_t pixel_count = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);

    std::optional<std::exception_ptr> clear_failure{};
    std::optional<ON_3dPoint> camera_at_failure{};
    std::optional<ON_3dPoint> light_at_failure{};
    int back = 73;
    unsigned driver_calls{};
    std::optional<int> readable_rows{};
    std::optional<std::array<int, 4>> region{};
    std::array<float, pixel_count> depth = [] {
        std::array<float, pixel_count> values{};
        std::ranges::transform(std::views::iota(1, (width * height) + 1), values.begin(), [](int value) { return static_cast<float>(value) / 32.0F; });
        return values;
    }();
    bool color = true;
    Save_result saves_depth = Save_result::accepted;
    bool saves_back = true;
    bool restores_depth = true;
};

// --- [SERVICES] ------------------------------------------------------------------------

class Frame_engine final : public CRhinoDisplayEngine_GDI {
public:
    auto state() -> Frame_state& { return state_; }

    auto balanced() const -> bool { return !underflow_ && saved_back_.empty() && saved_depth_.empty() && saved_color_.empty(); }

    auto AddLight(const ON_Light& light) -> void override { lights_.push_back(light); }

    auto LightCount() const -> int override { return static_cast<int>(lights_.size()); }

    auto ClearLights() -> void override { lights_.clear(); }

    auto GetLight(int index) const -> const ON_Light* override { return index >= 0 && std::cmp_less(index, lights_.size()) ? &lights_[static_cast<std::size_t>(index)] : nullptr; }

    auto HasDepthBuffer() -> bool override { return true; }

    auto GetDepthBuffer(float* out, int left, int bottom, int across, int rows) -> bool override {
        state_.region = std::array{left, bottom, across, rows};
        const bool fits = left >= 0 && bottom >= 0 && across > 0 && rows > 0 && std::int64_t{left} + across <= Frame_state::width && std::int64_t{bottom} + rows <= Frame_state::height;
        return out != nullptr && fits && [&] {
            const auto available = state_.readable_rows.value_or(rows);
            const auto copied = std::min(available, rows);
            auto source = std::views::iota(bottom, bottom + copied) | std::views::transform([&](int row) {
                const auto offset = static_cast<std::size_t>(row) * static_cast<std::size_t>(Frame_state::width) + static_cast<std::size_t>(left);
                return std::span{state_.depth}.subspan(offset, static_cast<std::size_t>(across));
            }) | std::views::join;
            std::ranges::copy(source, out);
            return copied == rows;
        }();
    }

    auto SaveBackBuffer() -> bool override {
        ++state_.driver_calls;
        return save(saved_back_, state_.back, state_.saves_back);
    }

    auto RestoreBackBuffer() -> bool override {
        ++state_.driver_calls;
        return restore(saved_back_, state_.back);
    }

    auto CanSaveDepthBuffer() -> bool override { return state_.saves_depth != Save_result::unavailable; }

    auto SaveDepthBuffer() -> bool override {
        ++state_.driver_calls;
        return save(saved_depth_, state_.depth, state_.saves_depth == Save_result::accepted);
    }

    auto RestoreDepthBuffer() -> bool override {
        ++state_.driver_calls;
        return restore(saved_depth_, state_.depth) && state_.restores_depth;
    }

    auto ClearDepthBuffer() -> void override {
        ++state_.driver_calls;
        state_.depth.fill(1.0F);
        std::ranges::for_each(state_.clear_failure, [&](const std::exception_ptr& failure) {
            state_.camera_at_failure = VP().CameraLocation();
            state_.light_at_failure = lights_.size() == 1U ? std::optional{lights_.front().Location()} : std::nullopt;
            std::rethrow_exception(failure);
        });
    }

    auto PushColorWriting(bool enabled) -> void override {
        ++state_.driver_calls;
        saved_color_.push_back(state_.color);
        state_.color = enabled;
    }

    auto PopColorWriting() -> bool override {
        ++state_.driver_calls;
        return restore(saved_color_, state_.color) && state_.color;
    }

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
    static auto save(std::vector<Value>& stack, const Value& current, bool accepted) -> bool {
        stack.append_range(accepted ? std::optional<const Value&>{current} : std::nullopt);
        return accepted;
    }

    template <typename Value>
    auto restore(std::vector<Value>& stack, Value& destination) -> bool {
        underflow_ = underflow_ || stack.empty();
        const auto top = stack.empty() ? std::nullopt : std::optional<Value>{stack.back()};
        std::ranges::for_each(top, [&](const Value& prior) {
            destination = prior;
            stack.pop_back();
        });
        return top.has_value();
    }

    bool underflow_{};
    Frame_state state_{};
    std::vector<ON_Light> lights_{};
    std::vector<decltype(Frame_state::depth)> saved_depth_{};
    std::vector<int> saved_back_{};
    std::vector<bool> saved_color_{};
};

class Frame_pipeline final : public CRhinoDisplayPipeline {
public:
    explicit Frame_pipeline(CRhinoViewport& viewport)
        : CRhinoDisplayPipeline{viewport} {
        auto engine = std::make_unique<Frame_engine>();
        REQUIRE(AttachEngine(engine.get()));
        held_ = engine.release();
        held_->SetCamera(viewport.VP());
        SetFrameSize(Frame_state::width, Frame_state::height);
        held_->state().driver_calls = 0U;
        held_->state().region.reset();
    }

    Frame_pipeline(Frame_pipeline&&) = delete;
    auto operator=(Frame_pipeline&&) -> Frame_pipeline& = delete;

    ~Frame_pipeline() override { const std::unique_ptr<CRhinoDisplayEngine> detached{DetachEngine()}; }

    auto driver() -> Frame_engine& { return *held_; }

private:
    Frame_engine* held_{};
};

struct Frame {
    CRhinoViewport viewport = [] {
        ON::Begin();
        return CRhinoViewport{};
    }();
    std::optional<Frame_pipeline> attached;
    rhino_frame_scope scope{};

    Frame() {
        REQUIRE(test::Top_view{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}}.bind(viewport));
        attached.emplace(viewport);
        using magic_enum::bitwise_operators::operator|;
        scope.kind = rhino_frame_scope_kind_projection;
        scope.data.projection.flags = rhino_frame_push_flags_clears_depth | rhino_frame_push_flags_saves_back_buffer | rhino_frame_push_flags_disables_color_write;
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(Frame, "A cropped depth read reverses rows and limits extrema to the requested pixels", "[rhino][viewport]") {
    const auto frame_height = GENERATE(5, Frame_state::height);
    const auto area = GENERATE(rhino_region{0, 0, 4, 4}, rhino_region{1, 1, 2, 3}, rhino_region{3, 4, 1, 1});
    auto& pipeline = *attached;
    const auto& depth = pipeline.driver().state().depth;
    const auto expected = std::views::indices(frame_height) | std::views::reverse | std::views::drop(area.y) | std::views::take(area.height) | std::views::transform([&](int row) {
        return depth | std::views::drop(row * Frame_state::width + area.x) | std::views::take(area.width);
    }) | std::views::join | std::ranges::to<std::vector>();
    std::vector<float> buffer(expected.size() + 2U, canary);
    auto pixels = std::span{buffer}.subspan(1U, expected.size());
    float low = canary;
    float high = canary;
    REQUIRE(rhino_depth_read(&pipeline, frame_height, area, pixels.data(), pixels.size(), &low, &high) == rhino_status_done);
    CHECK_THAT(pixels, Catch::Matchers::RangeEquals(expected));
    const auto [nearest, farthest] = std::ranges::minmax(expected);
    CHECK(std::array{buffer.front(), buffer.back(), low, high} == std::array{canary, canary, nearest, farthest});
}

TEST_CASE_METHOD(Frame, "Invalid depth rectangles and undersized buffers do not touch the driver or output", "[rhino][viewport]") {
    auto& pipeline = *attached;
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
    std::array pixels{canary, canary, canary, canary};
    float low = canary;
    float high = canary;
    CHECK(rhino_depth_read(&pipeline, frame_height, area, pixels.data(), count, &low, &high) == rhino_status_invalid);
    CHECK_FALSE(pipeline.driver().state().region.has_value());
    CHECK(std::ranges::equal(pixels, std::views::repeat(canary, pixels.size())));
    CHECK(std::array{low, high} == std::array{canary, canary});
}

TEST_CASE_METHOD(Frame, "A failed depth transfer cannot publish extrema or overwrite pixels", "[rhino][viewport]") {
    auto& pipeline = *attached;
    pipeline.driver().state().readable_rows = GENERATE(0, 1);
    std::array pixels{canary, canary, canary, canary};
    const auto original = pixels;
    float low = canary;
    float high = canary;
    CHECK(rhino_depth_read(&pipeline, 5, {1, 0, 2, 2}, pixels.data(), pixels.size(), &low, &high) == rhino_status_declined);
    CHECK(pipeline.driver().state().region.has_value());
    CHECK(pixels == original);
    CHECK(std::array{low, high} == std::array{canary, canary});
}

TEST_CASE_METHOD(Frame, "Failure saving a frame unwinds only resources already acquired", "[rhino][viewport]") {
    auto& pipeline = *attached;
    const auto [saves_back, saves_depth] = GENERATE(Catch::Generators::table<bool, Save_result>({{false, Save_result::accepted}, {true, Save_result::unavailable}, {true, Save_result::failed}}));
    CAPTURE(saves_back, static_cast<int>(saves_depth));
    Frame_engine& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto initial_depth = state.depth;
    const auto initial_back = state.back;
    state.saves_back = saves_back;
    state.saves_depth = saves_depth;
    rhino_prior_frame* prior{};
    CHECK(rhino_frame_push(&pipeline, &scope, &prior) == rhino_status_unsupported);
    CHECK(prior == nullptr);
    CHECK(driver.balanced());
    CHECK(state.depth == initial_depth);
    CHECK(state.back == initial_back);
    CHECK(state.color);
}

TEST_CASE_METHOD(Frame, "A nested frame returns to its owner and restores the enclosing buffers even after a depth restore failure", "[rhino][viewport]") {
    auto& pipeline = *attached;
    Frame_engine& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto initial_depth = state.depth;
    const auto initial_back = state.back;
    rhino_prior_frame* outer = nullptr;
    REQUIRE(rhino_frame_push(&pipeline, &scope, &outer) == rhino_status_done);
    REQUIRE(outer != nullptr);
    auto pop_outer = boost::scope::make_scope_exit([&] noexcept { CHECK(rhino_frame_pop(&pipeline, outer) == rhino_status_done); });
    CHECK(std::ranges::equal(state.depth, std::views::repeat(1.0F, state.depth.size())));
    CHECK_FALSE(state.color);
    state.depth.fill(0.25F);
    state.back = 19;
    rhino_prior_frame* inner = nullptr;
    REQUIRE(rhino_frame_push(&pipeline, &scope, &inner) == rhino_status_done);
    REQUIRE(inner != nullptr);
    auto pop_inner = boost::scope::make_scope_exit([&] noexcept { CHECK(rhino_frame_pop(&pipeline, inner) == rhino_status_done); });
    state.depth.fill(0.5F);
    state.back = 38;

    Frame other;
    CHECK(rhino_frame_pop(&*other.attached, inner) == rhino_status_mismatched);
    CHECK(other.attached->driver().state().driver_calls == 0U);
    state.restores_depth = GENERATE(true, false);
    pop_inner.set_active(false);
    CHECK(rhino_frame_pop(&pipeline, inner) == (state.restores_depth ? rhino_status_done : rhino_status_declined));
    state.restores_depth = true;
    CHECK(std::ranges::equal(state.depth, std::views::repeat(0.25F, state.depth.size())));
    CHECK(state.back == 19);
    CHECK_FALSE(state.color);

    pop_outer.set_active(false);
    REQUIRE(rhino_frame_pop(&pipeline, outer) == rhino_status_done);
    CHECK(state.depth == initial_depth);
    CHECK(state.back == initial_back);
    CHECK(state.color);
    CHECK(driver.balanced());
}

TEST_CASE_METHOD(Frame, "Invalid frame flags are refused before touching the driver", "[rhino][viewport]") {
    auto& pipeline = *attached;
    const auto raw = GENERATE(std::to_underlying(rhino_frame_push_flags_clears_depth_in_place) << 1U,
        std::to_underlying(rhino_frame_push_flags_clears_depth) | std::to_underlying(rhino_frame_push_flags_clears_depth_in_place));
    CAPTURE(raw);
    scope.data.projection.flags = static_cast<rhino_frame_push_flags>(raw);
    rhino_prior_frame* prior = nullptr;
    CHECK(rhino_frame_push(&pipeline, &scope, &prior) == rhino_status_invalid);
    CHECK(prior == nullptr);
    CHECK(pipeline.driver().state().driver_calls == 0U);
}

TEST_CASE_METHOD(Frame, "Failure after the depth buffer was cleared restores the complete previous frame", "[rhino][viewport]") {
    auto& pipeline = *attached;
    auto& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto depth = state.depth;
    const auto initial_back = state.back;
    const auto projection = pipeline.VP().ViewProjectionContentHash();
    ON_Viewport changed{pipeline.VP()};
    REQUIRE(changed.SetCameraLocation(ON_3dPoint{0.0, 0.0, 30.0}));
    ON_Light original_light;
    original_light.SetLocation(ON_3dPoint{2.0, 3.0, 5.0});
    driver.AddLight(original_light);
    ON_Light replacement;
    replacement.SetLocation(ON_3dPoint{7.0, 11.0, 13.0});
    ON_SimpleArray<ON_Geometry*> lights;
    lights.Append(&replacement);
    state.clear_failure = std::make_exception_ptr(std::runtime_error{"frame driver failed during depth clear"});
    scope.data.projection.projection = &changed;
    scope.data.projection.lights = &lights;
    rhino_prior_frame* prior = nullptr;
    CHECK(rhino_frame_push(&pipeline, &scope, &prior) == rhino_status_failed);
    CHECK(prior == nullptr);
    REQUIRE(state.camera_at_failure.has_value());
    REQUIRE(state.light_at_failure.has_value());
    CHECK_THAT(state.camera_at_failure->DistanceTo(changed.CameraLocation()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK_THAT(state.light_at_failure->DistanceTo(replacement.Location()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
    CHECK(driver.balanced());
    CHECK(state.depth == depth);
    CHECK(state.back == initial_back);
    CHECK(state.color);
    CHECK(pipeline.VP().ViewProjectionContentHash() == projection);
    REQUIRE(driver.LightCount() == 1);
    REQUIRE(driver.GetLight(0) != nullptr);
    CHECK_THAT(driver.GetLight(0)->Location().DistanceTo(original_light.Location()), Catch::Matchers::WithinAbs(0.0, ON_ZERO_TOLERANCE));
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
    rhino_drawing drawing{};
    drawing.kind = rhino_drawing_kind_bitmap;
    drawing.data.bitmap = {
        .data = pixels.data(),
        .length = bytes,
        .stride = stride,
        .region = {.x = 0, .y = 0, .width = 2, .height = 2},
        .format = std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8),
        .pixel_size = sizeof(std::uint32_t),
        .bottom_up = false,
        .reserved = {}
    };
    rhino_handle handle{};
    CHECK(rhino_drawing_add(library.ownership.get(), &drawing, &handle) == expected);
    CHECK((handle.pool != 0U) == (expected == rhino_status_done));
}

TEST_CASE_METHOD(Frame, "Object previews require the main thread before looking up the outlined object", "[rhino][viewport]") {
    rhino_preview preview{};
    preview.kind = GENERATE(rhino_preview_kind_silhouette, rhino_preview_kind_technical_wires);
    preview.object.id = std::bit_cast<rhino_uuid>(ON_CreateId());
    CHECK(test::off_main_thread(rhino_preview_draw, &*attached, &preview) == rhino_status_declined);
    CHECK(rhino_preview_draw(&*attached, &preview) == rhino_status_missing);
}

TEST_CASE_METHOD(Frame, "Frame metadata and explicit display modes cannot access global state on a worker", "[rhino][viewport]") {
    const auto mode = std::bit_cast<rhino_uuid>(ON_CreateId());
    rhino_frame frame{};
    frame.serial = 1U;
    CHECK(test::off_main_thread(rhino_frame_read, &*attached, ON_ZERO_TOLERANCE, &frame) == rhino_status_declined);
    CHECK(frame.serial == 0U);

    rhino_frame_image image{};
    image.kind = rhino_frame_image_kind_wires;
    image.mode = &mode;
    image.width = Frame_state::width;
    image.height = Frame_state::height;
    image.scale = 1;
    bool received{};
    const rhino_rows rows{.context = &received, .receive = [](void* context, const void*, std::size_t) static { *static_cast<bool*>(context) = true; }};
    CHECK(test::off_main_thread(rhino_frame_image_read, &*attached, &image, rows) == rhino_status_declined);
    CHECK(rhino_frame_image_read(&*attached, &image, rows) == rhino_status_missing);
    CHECK_FALSE(received);

    scope.kind = rhino_frame_scope_kind_nested;
    scope.data.nested = {};
    scope.data.nested.mode = &mode;
    rhino_prior_frame* prior{};
    CHECK(test::off_main_thread(rhino_frame_push, &*attached, &scope, &prior) == rhino_status_declined);
    CHECK(rhino_frame_push(&*attached, &scope, &prior) == rhino_status_missing);
    CHECK(prior == nullptr);
}
