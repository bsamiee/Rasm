#if !__has_feature(objc_arc)
#error "Objective-C++ tests compile with -fobjc-arc"
#endif

#include <RhinoSdkDisplayEngine_GDI.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>

#include <algorithm>
#include <array>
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

#include "catch2/matchers.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/viewport/depth.h"
#include "rhino/viewport/frames.h"
#include "rhino/viewport/frames.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using rasm::test::expected_refusal;
using rhino::values::Rhino_error;
using rhino::viewport::push;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr float canary = -31.0F;
constexpr std::int32_t edge = std::numeric_limits<std::int32_t>::max();

// --- [MODELS] --------------------------------------------------------------------------

enum class Save_result : std::uint8_t { accepted, unavailable, failed };

struct Frame_state {
    static constexpr int width = 4;
    static constexpr int height = 7;
    static constexpr std::size_t pixel_count = static_cast<std::size_t>(width) * static_cast<std::size_t>(height);

    std::array<float, pixel_count> depth = [] {
        std::array<float, pixel_count> values{};
        std::ranges::transform(std::views::iota(1, (width * height) + 1), values.begin(), [](int value) { return static_cast<float>(value) / 32.0F; });
        return values;
    }();
    int back = 73;
    bool color = true;
    bool reads = true;
    Save_result saves_depth = Save_result::accepted;
    bool saves_back = true;
    std::optional<std::exception_ptr> clear_failure{};
    std::optional<ON_3dPoint> camera_at_failure{};
    std::optional<ON_3dPoint> light_at_failure{};
    std::optional<std::array<int, 4>> region{};
    unsigned driver_calls{};
};

class Frame_engine final : public CRhinoDisplayEngine_GDI {
public:
    // --- [FRAMEBUFFER]

    auto state() -> Frame_state& { return state_; }

    auto balanced() const -> bool { return saved_back_.empty() && saved_depth_.empty() && saved_color_.empty(); }

    auto AddLight(const ON_Light& light) -> void override { lights_.push_back(light); }

    auto LightCount() const -> int override { return static_cast<int>(lights_.size()); }

    auto ClearLights() -> void override { lights_.clear(); }

    auto GetLight(int index) const -> const ON_Light* override { return index >= 0 && std::cmp_less(index, lights_.size()) ? &lights_[static_cast<std::size_t>(index)] : nullptr; }

    auto HasDepthBuffer() -> bool override { return true; }

    auto GetDepthBuffer(float* out, int left, int bottom, int across, int rows) -> bool override {
        state_.region = std::array{left, bottom, across, rows};
        const bool fits = left >= 0 && bottom >= 0 && across > 0 && rows > 0 && std::int64_t{left} + across <= Frame_state::width && std::int64_t{bottom} + rows <= Frame_state::height;
        return rhino::values::require(state_.reads && out != nullptr && fits, Rhino_error::invalid)
            .transform([&] {
                auto source = std::views::iota(bottom, bottom + rows) | std::views::transform([&](int row) {
                    const auto offset = static_cast<std::size_t>(row) * static_cast<std::size_t>(Frame_state::width) + static_cast<std::size_t>(left);
                    return std::span{state_.depth}.subspan(offset, static_cast<std::size_t>(across));
                }) | std::views::join;
                const auto _ = std::ranges::copy(source, out);
            })
            .has_value();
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
        return restore(saved_depth_, state_.depth);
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

    // --- [DRAWING]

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
    // --- [FRAMEBUFFER]

    template <typename Value>
    static auto save(std::vector<Value>& stack, const Value& current, bool accepted) -> bool {
        stack.append_range(accepted ? std::optional<const Value&>{current} : std::nullopt);
        return accepted;
    }

    template <typename Value>
    static auto restore(std::vector<Value>& stack, Value& destination) -> bool {
        const auto top = stack.empty() ? std::nullopt : std::optional<Value>{stack.back()};
        std::ranges::for_each(top, [&](const Value& prior) {
            destination = prior;
            stack.pop_back();
        });
        return top.has_value();
    }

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
        REQUIRE(Engine() == held_);
        const auto size = GetFrameSize();
        REQUIRE(size.cx == Frame_state::width);
        REQUIRE(size.cy == Frame_state::height);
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

struct Depth_case {
    rasm_rhino_region area;
    std::array<int, 4> raw_rectangle;
    std::vector<float> expected;
    float minimum;
    float maximum;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto configure(CRhinoViewport& viewport) -> void {
    ON_Viewport projection;
    REQUIRE(projection.SetProjection(ON::parallel_view));
    REQUIRE(projection.SetCameraLocation(ON_3dPoint{0.0, 0.0, 20.0}));
    REQUIRE(projection.SetCameraDirection(ON_3dVector{0.0, 0.0, -1.0}));
    REQUIRE(projection.SetCameraUp(ON_3dVector{0.0, 1.0, 0.0}));
    REQUIRE(projection.SetFrustum(-10.0, 10.0, -10.0, 10.0, 1.0, 40.0));
    REQUIRE(projection.SetScreenPort(0, 200, 200, 0, 0, 1));
    REQUIRE(viewport.SetVP(projection, false, false));
    viewport.SetScreenSize(200, 200, true);
    REQUIRE(viewport.VP().IsValid());
}

auto xyz_of(ON_3dPoint point) -> std::array<double, 3> { return {point.x, point.y, point.z}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Depth readback returns the cropped rows in top-origin order", "[unit][rhino][viewport]") {
    const auto sample = GENERATE(Depth_case{{1, 1, 2, 3}, {1, 1, 2, 3}, {14.0F / 32.0F, 15.0F / 32.0F, 10.0F / 32.0F, 11.0F / 32.0F, 6.0F / 32.0F, 7.0F / 32.0F}, 6.0F / 32.0F, 15.0F / 32.0F},
        Depth_case{{3, 0, 1, 1}, {3, 4, 1, 1}, {20.0F / 32.0F}, 20.0F / 32.0F, 20.0F / 32.0F});
    const auto [minimum, maximum] = GENERATE(Catch::Generators::table<bool, bool>({{true, false}, {false, true}}));
    CAPTURE(sample.area.x, sample.area.y, sample.area.width, sample.area.height, minimum, maximum);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    std::vector<float> buffer(sample.expected.size() + 2U, canary);
    auto pixels = std::span{buffer}.subspan(1U, sample.expected.size());
    float low = canary;
    float high = canary;
    REQUIRE(rasm_rhino_depth_read(&pipeline, 5, sample.area, pixels.data(), pixels.size(), minimum ? &low : nullptr, maximum ? &high : nullptr) == rasm_rhino_status_done);
    REQUIRE(pipeline.driver().state().region == sample.raw_rectangle);
    CHECK_THAT(pixels, RangeEquals(sample.expected));
    CHECK(std::array{buffer.front(), buffer.back(), low, high} == std::array{canary, canary, minimum ? sample.minimum : canary, maximum ? sample.maximum : canary});
}

TEST_CASE("Invalid depth rectangles and undersized buffers do not touch the driver or output", "[unit][rhino][viewport]") {
    const auto [frame_height, area, count] = GENERATE(Catch::Generators::table<int, rasm_rhino_region, std::size_t>(
        {{0, {0, 0, 1, 1}, 1U},
            {8, {0, 0, 1, 1}, 1U},
            {5, {0, 0, 0, 1}, 1U},
            {5, {0, 0, 1, 0}, 1U},
            {5, {-1, 0, 1, 1}, 1U},
            {5, {0, -1, 1, 1}, 1U},
            {5, {3, 0, 2, 1}, 2U},
            {5, {0, 4, 1, 2}, 2U},
            {5, {edge, 0, edge, 1}, 2U},
            {5, {0, 0, 2, 2}, 3U}}));
    CAPTURE(frame_height, area.x, area.y, area.width, area.height, count);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    std::array pixels{canary, canary, canary, canary};
    float low = canary;
    float high = canary;
    CHECK(rasm_rhino_depth_read(&pipeline, frame_height, area, pixels.data(), count, &low, &high) == rasm_rhino_status_invalid);
    CHECK_FALSE(pipeline.driver().state().region.has_value());
    CHECK(pixels == std::array{canary, canary, canary, canary});
    CHECK(std::array{low, high} == std::array{canary, canary});
}

TEST_CASE("Depth readback without a successful driver read reports declined", "[unit][rhino][viewport]") {
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    pipeline.driver().state().reads = false;
    std::array pixels{canary, canary};
    float low = canary;
    float high = canary;
    CHECK(rasm_rhino_depth_read(&pipeline, 5, {1, 0, 2, 1}, pixels.data(), pixels.size(), &low, &high) == rasm_rhino_status_declined);
    CHECK(pipeline.driver().state().region == std::array{1, 4, 2, 1});
    CHECK(pixels == std::array{canary, canary});
    CHECK(std::array{low, high} == std::array{canary, canary});
}

TEST_CASE("Failure saving a frame unwinds only resources already acquired", "[unit][rhino][viewport]") {
    const auto [saves_back, saves_depth] = GENERATE(Catch::Generators::table<bool, Save_result>({{false, Save_result::accepted}, {true, Save_result::unavailable}, {true, Save_result::failed}}));
    CAPTURE(saves_back, static_cast<int>(saves_depth));
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    Frame_engine& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto initial_depth = state.depth;
    state.saves_back = saves_back;
    state.saves_depth = saves_depth;
    const auto result = push(pipeline, {.depth = rhino::viewport::Depth_buffer::clear_and_restore, .saves_back_buffer = true, .writes_color = false});
    CHECK_THAT(result, expected_refusal(Rhino_error::unsupported));
    CHECK(driver.balanced());
    CHECK(state.depth == initial_depth);
    CHECK(state.back == 73);
    CHECK(state.color);
}

TEST_CASE("Nested C ABI frames restore the immediately enclosing framebuffer state", "[abi][rhino][viewport]") {
    using magic_enum::bitwise_operators::operator|;
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    Frame_engine& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto initial_depth = state.depth;
    const rasm_rhino_frame_scope scope{
        .kind = rasm_rhino_frame_scope_kind_projection,
        .reserved = 0U,
        .data = {
            .projection = {
                .projection = nullptr,
                .lights = nullptr,
                .flags = rasm_rhino_frame_push_flags_clears_depth | rasm_rhino_frame_push_flags_saves_back_buffer | rasm_rhino_frame_push_flags_disables_color_write,
                .reserved = 0U
            }
        }
    };
    rasm_rhino_prior_frame* outer = nullptr;
    REQUIRE(rasm_rhino_frame_push(&pipeline, &scope, &outer) == rasm_rhino_status_done);
    REQUIRE(outer != nullptr);
    auto pop_outer = boost::scope::make_scope_exit([&] noexcept { const auto _ = rasm_rhino_frame_pop(&pipeline, outer); });
    CHECK(std::ranges::equal(state.depth, std::views::repeat(1.0F, state.depth.size())));
    CHECK_FALSE(state.color);
    state.depth.fill(0.25F);
    state.back = 19;
    rasm_rhino_prior_frame* inner = nullptr;
    REQUIRE(rasm_rhino_frame_push(&pipeline, &scope, &inner) == rasm_rhino_status_done);
    REQUIRE(inner != nullptr);
    auto pop_inner = boost::scope::make_scope_exit([&] noexcept { const auto _ = rasm_rhino_frame_pop(&pipeline, inner); });
    CHECK(std::ranges::equal(state.depth, std::views::repeat(1.0F, state.depth.size())));
    state.depth.fill(0.5F);
    state.back = 38;

    pop_inner.set_active(false);
    REQUIRE(rasm_rhino_frame_pop(&pipeline, inner) == rasm_rhino_status_done);
    CHECK(std::ranges::equal(state.depth, std::views::repeat(0.25F, state.depth.size())));
    CHECK(state.back == 19);
    CHECK_FALSE(state.color);

    pop_outer.set_active(false);
    REQUIRE(rasm_rhino_frame_pop(&pipeline, outer) == rasm_rhino_status_done);
    CHECK(state.depth == initial_depth);
    CHECK(state.back == 73);
    CHECK(state.color);
    CHECK(driver.balanced());
}

TEST_CASE("Invalid frame flags are refused before touching the driver", "[abi][rhino][viewport]") {
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    const auto raw = GENERATE(std::to_underlying(rasm_rhino_frame_push_flags_clears_depth_in_place) << 1U,
        std::to_underlying(rasm_rhino_frame_push_flags_clears_depth) | std::to_underlying(rasm_rhino_frame_push_flags_clears_depth_in_place));
    CAPTURE(raw);
    const rasm_rhino_frame_scope scope{
        .kind = rasm_rhino_frame_scope_kind_projection,
        .reserved = 0U,
        .data = {.projection = {.projection = nullptr, .lights = nullptr, .flags = static_cast<rasm_rhino_frame_push_flags>(raw), .reserved = 0U}}
    };
    rasm_rhino_prior_frame* prior = nullptr;
    CHECK(rasm_rhino_frame_push(&pipeline, &scope, &prior) == rasm_rhino_status_invalid);
    CHECK(prior == nullptr);
    CHECK(pipeline.driver().state().driver_calls == 0U);
}

TEST_CASE("Failure after the depth buffer was cleared restores the complete previous frame", "[abi][rhino][viewport]") {
    using magic_enum::bitwise_operators::operator|;
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    Frame_pipeline pipeline{viewport};
    auto& driver = pipeline.driver();
    Frame_state& state = driver.state();
    const auto depth = state.depth;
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
    const rasm_rhino_frame_scope scope{
        .kind = rasm_rhino_frame_scope_kind_projection,
        .reserved = 0U,
        .data = {
            .projection = {
                .projection = &changed,
                .lights = &lights,
                .flags = rasm_rhino_frame_push_flags_clears_depth | rasm_rhino_frame_push_flags_saves_back_buffer | rasm_rhino_frame_push_flags_disables_color_write,
                .reserved = 0U
            }
        }
    };
    rasm_rhino_prior_frame* prior = nullptr;
    CHECK(rasm_rhino_frame_push(&pipeline, &scope, &prior) == rasm_rhino_status_failed);
    CHECK(prior == nullptr);
    REQUIRE(state.camera_at_failure.has_value());
    REQUIRE(state.light_at_failure.has_value());
    CHECK_THAT(xyz_of(*state.camera_at_failure), RangeEquals(std::array{0.0, 0.0, 30.0}));
    CHECK_THAT(xyz_of(*state.light_at_failure), RangeEquals(std::array{7.0, 11.0, 13.0}));
    CHECK(driver.balanced());
    CHECK(state.depth == depth);
    CHECK(state.back == 73);
    CHECK(state.color);
    CHECK(pipeline.VP().ViewProjectionContentHash() == projection);
    REQUIRE(driver.LightCount() == 1);
    REQUIRE(driver.GetLight(0) != nullptr);
    CHECK_THAT(xyz_of(driver.GetLight(0)->Location()), RangeEquals(std::array{2.0, 3.0, 5.0}));
}
