#if !__has_feature(objc_arc)
#error "Objective-C++ tests compile with -fobjc-arc"
#endif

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
#include <format>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <stdexcept>
#include <thread>
#include <tuple>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/document/annotation/dimension_layers.h"
#include "rhino/document/objects/attributes.h"
#include "rhino/document/state.hpp"
#include "rhino/events/watchers.hpp"
#include "rhino/interactive/gumball/drags.h"
#include "rhino/interactive/gumball/frames.h"
#include "rhino/interactive/hosts/grips.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/hosts/widgets.hpp"
#include "rhino/interactive/lists/parts.h"
#include "rhino/interactive/lists/pools.h"
#include "rhino/interactive/lists/scalars.h"
#include "rhino/interactive/lists/styles.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screens.hpp"
#include "rhino/session/drawings.h"
#include "rhino/session/hosts.h"
#include "rhino/session/library.h"
#include "rhino/session/lists.h"
#include "rhino/session/session.hpp"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/depth/reads.h"
#include "rhino/viewport/drawings/bitmaps.h"
#include "rhino/viewport/frames/scopes.h"
#include "rhino/viewport/frames/scopes.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;
using rasm::test::expected_refusal;
using rhino::interactive::scene::copy_of;
using rhino::interactive::scene::Evaluation;
using rhino::interactive::scene::List;
using rhino::interactive::scene::pick;
using rhino::interactive::scene::Placement;
using rhino::interactive::scene::Primitive;
using rhino::interactive::scene::Rows;
using rhino::interactive::scene::Scene;
using rhino::interactive::scene::Selection;
using rhino::values::Rhino_error;
using rhino::viewport::push;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
constexpr float canary = -31.0F;
constexpr std::uint32_t limit = std::numeric_limits<std::uint32_t>::max();
constexpr std::int32_t edge = std::numeric_limits<std::int32_t>::max();
constexpr rasm_rhino_plane xy_plane{
    .origin = {}, .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0}, .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0}, .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0}, .equation = {0.0, 0.0, 1.0, 0.0}
};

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

class Headless_document {
public:
    Headless_document() {
        CRhinoCreateDocumentOptions options;
        options.SetCreateDefaultViews(false);
        options.SetCreateHeadless(true);
        serial_ = CRhinoDoc::CreateDocument(L"", &options);
        REQUIRE(serial_ != CRhinoDoc::NullRuntimeSerialNumber);
        auto cleanup = boost::scope::make_scope_exit([this] { CRhinoDoc::CloseDocument(serial_); });
        const auto* const document = CRhinoDoc::FromRuntimeSerialNumber(serial_);
        REQUIRE(document != nullptr);
        REQUIRE(document->IsHeadless());
        cleanup.set_active(false);
    }

    Headless_document(Headless_document&&) = delete;
    auto operator=(Headless_document&&) -> Headless_document& = delete;

    ~Headless_document() { CRhinoDoc::CloseDocument(serial_); }

    auto serial() const -> std::uint32_t { return serial_; }

private:
    std::uint32_t serial_{};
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

auto place(ON_3dPoint point) -> rasm_rhino_place { return {.x = {.constant = point.x, .program = {}}, .y = {.constant = point.y, .program = {}}, .z = {.constant = point.z, .program = {}}}; }

auto placement(ON_3dPoint origin) -> Placement {
    const ON_Xform frame = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
    return {
        .frame = {.xform = frame, .sized = frame, .inverse = frame.Inverse(), .origin = origin, .ahead = true},
        .shown = 1.0,
        .opacity = 1.0,
        .copies = 1U,
        .state = rasm_rhino_style_state_idle,
        .visible = true
    };
}

auto picking_list(const CRhinoViewport& viewport, std::span<const ON_3dPoint> origins, rasm_rhino_place point = {}) -> std::unique_ptr<List> {
    Rows rows{};
    rows.styles.resize(1U);
    rows.styles.front().pickbox_radius = 12.0;
    rows.parts = std::views::indices(static_cast<std::uint32_t>(origins.size())) | std::views::transform([](std::uint32_t part) {
        rasm_rhino_part row{};
        row.primitives = {.first = part, .count = 1U};
        row.group = part;
        row.frame_kind = rasm_rhino_frame_kind_model;
        return row;
    }) | std::ranges::to<std::vector>();
    rows.facts.resize(origins.size());
    rows.primitives.assign(origins.size(), Primitive{.shape = point});
    auto list = std::make_unique<List>(rhino::values::Registration{rasm_rhino_display_callbacks{}}, std::weak_ptr<Scene>{}, rasm_rhino_handle{}, std::make_shared<const Rows>(std::move(rows)));
    list->marked.resize(origins.size());
    list->evaluations.resize(1U);
    Evaluation& evaluation = list->evaluations.front();
    evaluation.refreshed.emplace();
    evaluation.dpi = 1.0;
    evaluation.viewport = viewport.RuntimeSerialNumber();
    evaluation.built.resize(origins.size());
    evaluation.placements = origins | std::views::transform(placement) | std::ranges::to<std::vector>();
    return list;
}

auto xyz_of(ON_3dPoint point) -> std::array<double, 3> { return {point.x, point.y, point.z}; }

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Depth readback returns the cropped rows in top-origin order", "[unit][rhino][display]") {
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

TEST_CASE("Invalid depth rectangles and undersized buffers do not touch the driver or output", "[unit][rhino][display]") {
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

TEST_CASE("Depth readback without a successful driver read reports declined", "[unit][rhino][display]") {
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

TEST_CASE("Failure saving a frame unwinds only resources already acquired", "[unit][rhino][display]") {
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

TEST_CASE("Nested C ABI frames restore the immediately enclosing framebuffer state", "[abi][rhino][display]") {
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

TEST_CASE("Invalid frame flags are refused before touching the driver", "[abi][rhino][display]") {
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

TEST_CASE("Hit selection prefers the nearest pointer distance and then the nearer camera depth", "[unit][rhino][display]") {
    const auto [first, second, winner] = GENERATE(
        Catch::Generators::table<ON_3dPoint, ON_3dPoint, std::uint32_t>({{ON_3dPoint{0.5, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 1U}, {ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 0U}}));
    CAPTURE(first.x, first.z, second.x, second.z, winner);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{first, second};
    const auto owner = picking_list(viewport, origins);
    List& list = *owner;
    const auto center = ON_2dPoint{100.0, 100.0};
    REQUIRE(pick(list, viewport, center, Selection{.parts = rasm_rhino_range{0U, 1U}}).has_value());
    REQUIRE(pick(list, viewport, center, Selection{.parts = rasm_rhino_range{1U, 1U}}).has_value());
    const auto hit = pick(list, viewport, center, Selection{});
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK_THAT(xyz_of(hit->origin), RangeEquals(xyz_of(origins[winner])));
    CHECK_THAT(hit->distance, WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, WithinAbs(20.0 - origins[winner].z, 1.0e-8));
}

TEST_CASE("Hidden and disabled parts cannot out-rank a visible selectable part", "[unit][rhino][display]") {
    const auto disabled = GENERATE(false, true);
    CAPTURE(disabled);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}};
    const auto owner = picking_list(viewport, origins);
    List& list = *owner;
    const auto before = pick(list, viewport, ON_2dPoint{100.0, 100.0}, {});
    REQUIRE(before.has_value());
    REQUIRE(before->part == 0U);
    Rows disabled_rows = *list.rows;
    disabled_rows.parts.front().flags = disabled ? rasm_rhino_part_flags_disabled : rasm_rhino_part_flags_none;
    list.rows = std::make_shared<const Rows>(std::move(disabled_rows));
    list.evaluations.front().placements.front().visible = disabled;
    const auto after = pick(list, viewport, ON_2dPoint{100.0, 100.0}, {});
    REQUIRE(after.has_value());
    CHECK(after->part == 1U);
    Rows hidden_rows = *list.rows;
    hidden_rows.presence = rasm_rhino_presence_flags_hidden;
    list.rows = std::make_shared<const Rows>(std::move(hidden_rows));
    CHECK_FALSE(pick(list, viewport, ON_2dPoint{100.0, 100.0}, {}).has_value());
}

TEST_CASE("Repeated placements rotate then translate every copy and pick the transformed primitive", "[unit][rhino][display]") {
    const auto [copy, point] = GENERATE(Catch::Generators::table<std::uint32_t, ON_3dPoint>({{1U, ON_3dPoint{0.0, 4.0, 2.0}}, {2U, ON_3dPoint{3.0, 4.0, 4.0}}}));
    CAPTURE(copy);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const ON_3dPoint origin{0.5, -2.0, 3.0};
    const auto owner = picking_list(viewport, std::span{&origin, 1U}, place(ON_3dPoint{1.0, 2.0, 0.0}));
    List& list = *owner;
    auto& repeated = list.evaluations.front().placements.front();
    repeated.copies = 4U;
    repeated.frame.offset = ON_3dVector{2.0, 3.0, 2.0};
    repeated.frame.rotation = std::numbers::pi / 2.0;
    const auto transformed = copy_of(repeated, copy) * ON_3dPoint{1.0, 2.0, 0.0};
    CHECK_THAT(xyz_of(transformed), approx_vec(xyz_of(point), 1.0e-10, 0.0));
    ON_Xform screen;
    REQUIRE(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen));
    const ON_3dPoint at = screen * (origin + ON_3dVector{point});
    const auto hit = pick(list, viewport, ON_2dPoint{at.x, at.y}, {});
    REQUIRE(hit.has_value());
    CHECK(hit->part == 0U);
    CHECK_THAT(hit->distance, WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, WithinAbs(17.0 - (2.0 * copy), 1.0e-8));
}

TEST_CASE("Interface verification refuses an incompatible digest", "[abi][rhino]") {
    ON::Begin();
    CHECK(rasm_rhino_interface_verify(RASM_RHINO_INTERFACE_DIGEST ^ 1ULL) == rasm_rhino_status_unsupported);
}

TEST_CASE("Session handshake refuses a nil product identity", "[abi][rhino][host]") {
    ON::Begin();
    rasm_rhino_session previous;
    rasm_rhino_session* session = &previous;
    CHECK(rasm_rhino_open({}, &session) == rasm_rhino_status_invalid);
    CHECK(session == nullptr);
}

TEST_CASE("Closing an owned session releases each accepted display registration once", "[abi][rhino][host]") {
    ON::Begin();
    std::array releases{0U, 0U};
    rasm_rhino_session* opened = nullptr;
    REQUIRE(rasm_rhino_open(product, &opened) == rasm_rhino_status_done);
    std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owner{opened};
    REQUIRE(owner != nullptr);
    rasm_rhino_display_list spec{};
    spec.scale = 1.0;
    std::array<rasm_rhino_handle, std::tuple_size_v<decltype(releases)>> handles{};
    std::ranges::for_each(std::views::zip(releases, handles), [&](auto entry) {
        auto [calls, handle] = entry;
        const rasm_rhino_display_callbacks callbacks{
            .on = [](void*, const rasm_rhino_display_event*) { return rasm_rhino_status_done; }, .released = [](void* context) { ++*static_cast<unsigned*>(context); }, .context = &calls
        };
        REQUIRE(rasm_rhino_display_list_add(opened, &spec, callbacks, &handle) == rasm_rhino_status_done);
    });
    CHECK(handles[0] != handles[1]);
    CHECK(releases == std::array{0U, 0U});
    REQUIRE(rasm_rhino_release(opened, handles[0]) == rasm_rhino_status_done);
    CHECK(releases == std::array{1U, 0U});
    owner.reset();
    CHECK(releases == std::array{1U, 1U});
}

TEST_CASE("Release refuses foreign pool and unseen handles without consuming a different resource", "[abi][rhino][host]") {
    ON::Begin();
    rasm_rhino_session* raw = nullptr;
    REQUIRE(rasm_rhino_open(product, &raw) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owned{raw};
    REQUIRE(owned != nullptr);
    std::array<std::uint8_t, 4> texel{};
    const rasm_rhino_drawing drawing{
        .kind = rasm_rhino_drawing_kind_bitmap,
        .reserved = 0U,
        .data = {
            .bitmap = {
                .data = texel.data(),
                .length = texel.size(),
                .stride = texel.size(),
                .region = {.x = 0, .y = 0, .width = 1, .height = 1},
                .format = std::to_underlying(CRhinoDisplayEngine::PixelFormat::BGRA8),
                .pixel_size = static_cast<std::uint32_t>(texel.size()),
                .bottom_up = false,
                .reserved = {}
            }
        }
    };
    rasm_rhino_handle handle{};
    REQUIRE(rasm_rhino_drawing_add(owned.get(), &drawing, &handle) == rasm_rhino_status_done);
    rasm_rhino_session* second = nullptr;
    REQUIRE(rasm_rhino_open(product, &second) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> other{second};
    rasm_rhino_handle foreign{};
    REQUIRE(rasm_rhino_drawing_add(other.get(), &drawing, &foreign) == rasm_rhino_status_done);
    CHECK(rasm_rhino_release(owned.get(), foreign) == rasm_rhino_status_mismatched);
    CHECK(rasm_rhino_release(other.get(), foreign) == rasm_rhino_status_done);
    auto forged = handle;
    forged.pool = limit;
    CHECK(rasm_rhino_release(raw, forged) == rasm_rhino_status_mismatched);
    forged = handle;
    forged.generation += 1U;
    CHECK(rasm_rhino_release(raw, forged) == rasm_rhino_status_missing);
    CHECK(rasm_rhino_release(raw, handle) == rasm_rhino_status_done);
    CHECK(rasm_rhino_release(raw, handle) == rasm_rhino_status_missing);
}

TEST_CASE("Grip tokens do not authorize a previous owner after a registration is replaced", "[unit][rhino][grips][host]") {
    ON::Begin();
    const auto id = std::bit_cast<ON_UUID>(product);
    rhino::interactive::hosts::Grips state{id};
    const CRhinoObjectGrips grips{CRhinoGripObject::custom_grip};
    const auto first = state.allocate_token();
    const auto second = state.allocate_token();
    state.register_grips(grips, first);
    REQUIRE(state.owns_grips(grips, first));
    CHECK_FALSE(state.owns_grips(grips, second));
    state.register_grips(grips, second);
    CHECK_FALSE(state.owns_grips(grips, first));
    CHECK(state.owns_grips(grips, second));
    state.unregister_grips(grips);
    CHECK_FALSE(state.owns_grips(grips, second));
}

TEST_CASE("A registered grip enabler remains usable after the owning state is destroyed", "[unit][rhino][grips][host]") {
    ON::Begin();
    const auto id = std::bit_cast<ON_UUID>(product);
    CRhinoGripsEnabler* registered = nullptr;
    {
        const rhino::interactive::hosts::Grips state{id};
        registered = RhinoApp().FindGripsEnabler(id);
    }
    REQUIRE(registered != nullptr);
    REQUIRE(RhinoApp().FindGripsEnabler(id) != nullptr);
    const Headless_document document;
    CRhinoDoc* const held = CRhinoDoc::FromRuntimeSerialNumber(document.serial());
    REQUIRE(held != nullptr);
    const ON_Line line{ON_3dPoint{1.0, 2.0, 3.0}, ON_3dPoint{4.0, 7.0, 11.0}};
    CRhinoCurveObject* const object = held->AddCurveObject(line);
    REQUIRE(object != nullptr);
    REQUIRE(object->GripsOn() == 0);
    registered->TurnOnGrips(object);
    CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
    object->EnableGrips(false);

    const rhino::interactive::hosts::Grips reopened{id};
    auto* const reopened_enabler = RhinoApp().FindGripsEnabler(id);
    REQUIRE(reopened_enabler != nullptr);
    reopened_enabler->TurnOnGrips(object);
    CHECK(object->GripsOn() == CRhinoGripObject::curve_cv_grip);
}

TEST_CASE("Interned widget names keep identity and contents through substantial dictionary growth", "[unit][rhino][widgets]") {
    ON::Begin();
    rhino::interactive::hosts::Widgets state{std::bit_cast<ON_UUID>(product)};
    const ON_wString first{L"North pier"};
    const ON_wString second{L"South façade"};
    const ON_wString* const first_interned = &state.intern(first);
    const ON_wString* const second_interned = &state.intern(second);
    REQUIRE(first_interned != second_interned);
    std::ranges::for_each(std::views::indices(1024), [&](int index) {
        const auto formatted = std::format("Member {}", index);
        const ON_wString name{formatted.c_str()};
        const auto& _ = state.intern(name);
    });
    REQUIRE(&state.intern(first) == first_interned);
    REQUIRE(&state.intern(second) == second_interned);
    CHECK(*first_interned == first);
    CHECK(*second_interned == second);
}

TEST_CASE("Missing document and object refusals clear value outputs without changing caller arrays", "[abi][rhino][document]") {
    ON::Begin();
    rasm_rhino_uuid layer = product;
    CHECK(rasm_rhino_dimension_layer_read(limit, &layer) == rasm_rhino_status_missing);
    CHECK(std::bit_cast<ON_UUID>(layer) == ON_nil_uuid);
    CHECK(rasm_rhino_dimension_layer_set(limit, product) == rasm_rhino_status_missing);
    bool received = false;
    CHECK(rasm_rhino_overrides_read(limit, &product, 1U, {.context = &received, .receive = [](void* context, const void*, std::size_t) { *static_cast<bool*>(context) = true; }})
          == rasm_rhino_status_missing);
    CHECK_FALSE(received);
    ON_Point geometry{ON_3dPoint::Origin};
    CHECK(rasm_rhino_default_override_remove(&geometry) == rasm_rhino_status_mismatched);
}

TEST_CASE("Gumball document refusal clears the frame output without starting a drag", "[abi][rhino][gumball]") {
    ON::Begin();
    rasm_rhino_gumball_frame frame{};
    frame.scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0};
    frame.scale_mode = 2;
    CHECK(rasm_rhino_gumball_frame_read(limit, nullptr, 0U, nullptr, &frame) == rasm_rhino_status_missing);
    CHECK(std::array{frame.scale_grip_distance.x, frame.scale_grip_distance.y, frame.scale_grip_distance.z} == std::array{0.0, 0.0, 0.0});
    CHECK(frame.scale_mode == 0);
    rasm_rhino_gumball request{};
    request.document = limit;
    request.appearance.controls = rasm_rhino_gumball_control_flags_translate_x;
    rasm_rhino_gumball_drag drag{};
    drag.frame.scale_grip_distance = {.x = 4.0, .y = 6.0, .z = 8.0};
    drag.frame.scale_mode = 1;
    drag.mode = 3;
    CHECK(rasm_rhino_gumball_drag_run(&request, &drag, {.context = nullptr, .receive = [](void*, const void*, std::size_t) {}}) == rasm_rhino_status_missing);
    CHECK(std::array{drag.frame.scale_grip_distance.x, drag.frame.scale_grip_distance.y, drag.frame.scale_grip_distance.z} == std::array{0.0, 0.0, 0.0});
    CHECK(drag.mode == 0);
}

TEST_CASE("Failure after the depth buffer was cleared restores the complete previous frame", "[abi][rhino][display]") {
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

TEST_CASE("Worker threads cannot acquire a session", "[abi][rhino]") {
    ON::Begin();
    rasm_rhino_session previous;
    rasm_rhino_session* session = &previous;
    rasm_rhino_status status = rasm_rhino_status_done;
    std::jthread([&] { status = rasm_rhino_open(product, &session); }).join();
    CHECK(status == rasm_rhino_status_declined);
    CHECK(session == nullptr);
}

TEST_CASE("Gumball decoding refuses malformed appearance and span inputs before headless drag execution", "[abi][rhino][gumball][host]") {
    const auto [controls, cuts, extensions, object_count, direction_count, expected] =
        GENERATE(Catch::Generators::table<rasm_rhino_gumball_control_flags, std::uint32_t, std::uint32_t, std::size_t, std::size_t, rasm_rhino_status>(
            {{rasm_rhino_gumball_control_flags_translate_x, 0U, 0U, 0U, 0U, rasm_rhino_status_unsupported},
                {static_cast<rasm_rhino_gumball_control_flags>(1U << 17U), 0U, 0U, 0U, 0U, rasm_rhino_status_invalid},
                {rasm_rhino_gumball_control_flags_translate_x, 8U, 0U, 0U, 0U, rasm_rhino_status_invalid},
                {rasm_rhino_gumball_control_flags_translate_x, 0U, 3U, 0U, 0U, rasm_rhino_status_invalid},
                {rasm_rhino_gumball_control_flags_translate_x, 0U, 0U, 1U, 0U, rasm_rhino_status_invalid},
                {rasm_rhino_gumball_control_flags_translate_x, 0U, 0U, 0U, 1U, rasm_rhino_status_invalid}}));
    CAPTURE(std::to_underlying(controls), cuts, extensions, object_count, direction_count);
    ON::Begin();
    const Headless_document document;
    rasm_rhino_gumball request{};
    request.document = document.serial();
    request.object_count = object_count;
    request.direction_count = direction_count;
    request.appearance.controls = controls;
    request.appearance.cut_axes = cuts;
    request.appearance.extend_axes = extensions;
    request.frame.plane = xy_plane;
    request.frame.scale_grip_distance = {.x = 1.0, .y = 2.0, .z = 3.0};
    rasm_rhino_gumball_drag drag{};
    drag.frame = request.frame;
    drag.mode = 11;
    CHECK(rasm_rhino_gumball_drag_run(&request, &drag, {.context = nullptr, .receive = [](void*, const void*, std::size_t) {}}) == expected);
    CHECK_THAT(drag.frame.scale_grip_distance.x, WithinAbs(0.0, 0.0));
    CHECK(drag.mode == 0);
}

TEST_CASE("Gumball frame reading accepts a stated plane without objects and refuses malformed object spans", "[abi][rhino][gumball][host]") {
    ON::Begin();
    const Headless_document document;
    const rasm_rhino_plane plane{
        .origin = {.x = 3.0, .y = -2.0, .z = 7.0},
        .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0},
        .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0},
        .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0},
        .equation = {0.0, 0.0, 1.0, -7.0}
    };
    rasm_rhino_gumball_frame frame{};
    REQUIRE(rasm_rhino_gumball_frame_read(document.serial(), nullptr, 0U, &plane, &frame) == rasm_rhino_status_done);
    CHECK(std::array{frame.plane.origin.x, frame.plane.origin.y, frame.plane.origin.z} == std::array{3.0, -2.0, 7.0});
    CHECK(rasm_rhino_gumball_frame_read(document.serial(), nullptr, 1U, &plane, &frame) == rasm_rhino_status_invalid);
    CHECK(std::array{frame.plane.origin.x, frame.plane.origin.y, frame.plane.origin.z} == std::array{0.0, 0.0, 0.0});
    const rasm_rhino_plane invalid{};
    CHECK(rasm_rhino_gumball_frame_read(document.serial(), nullptr, 0U, &invalid, &frame) == rasm_rhino_status_invalid);
}

TEST_CASE("Widget object and UI overlay refuse malformed associations, incompatible list handles, and headless overlays", "[abi][rhino][host]") {
    ON::Begin();
    const Headless_document document;
    rasm_rhino_session* raw = nullptr;
    REQUIRE(rasm_rhino_open(product, &raw) == rasm_rhino_status_done);
    const std::unique_ptr<rasm_rhino_session, decltype([](rasm_rhino_session* session) { rasm_rhino_close(session); })> owned{raw};
    REQUIRE(owned != nullptr);
    rasm_rhino_display_list spec{};
    spec.scale = 1.0;
    const rasm_rhino_display_callbacks callbacks{.on = [](void*, const rasm_rhino_display_event*) { return rasm_rhino_status_done; }, .released = [](void*) {}, .context = &spec};
    rasm_rhino_handle list{};
    REQUIRE(rasm_rhino_display_list_add(raw, &spec, callbacks, &list) == rasm_rhino_status_done);
    rasm_rhino_handle host = list;
    const rasm_rhino_host overlay{.data = {.overlay = {.viewport = {}, .owner = product, .document = document.serial()}}, .kind = rasm_rhino_host_kind_overlay, .reserved = 0U};
    CHECK(rasm_rhino_host_add(raw, list, &overlay, &host) == rasm_rhino_status_unsupported);
    CHECK(host == rasm_rhino_handle{});
    auto foreign = list;
    foreign.pool = limit;
    host = list;
    CHECK(rasm_rhino_host_add(raw, foreign, &overlay, &host) == rasm_rhino_status_mismatched);
    CHECK(host == rasm_rhino_handle{});
    CHECK(rasm_rhino_display_list_drag(raw, foreign, document.serial()) == rasm_rhino_status_mismatched);
    CHECK(rasm_rhino_host_focus(raw, document.serial()) == rasm_rhino_status_missing);
    host = list;
    const rasm_rhino_host malformed{
        .data = {.widget = {.associated = nullptr, .attributes = nullptr, .associated_count = 1U, .document = document.serial(), .follows = false, .reserved = {}}},
        .kind = rasm_rhino_host_kind_widget,
        .reserved = 0U
    };
    CHECK(rasm_rhino_host_add(raw, list, &malformed, &host) == rasm_rhino_status_invalid);
    CHECK(host == rasm_rhino_handle{});
    CHECK(rasm_rhino_release(raw, list) == rasm_rhino_status_done);
}
