#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/input/guides.h"
#include "rhino/values/identities.h"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/drawing/evaluations.hpp"
#include "rhino/widgets/drawing/lettering.hpp"
#include "rhino/widgets/drawing/model.hpp"
#include "rhino/widgets/hosts/interactions.hpp"
#include "rhino/widgets/hosts/overlay.hpp"
#include "rhino/widgets/lists.h"
#include "rhino_host/evaluated_list.hpp"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/top_view.hpp"

namespace rhino::widgets::hosts {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto since = drawing::Clock::time_point{std::chrono::seconds{10}};
constexpr test::Top_view top{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto grips_at(CRhinoViewport& viewport, std::span<const test::Placed_primitive> grips, const test::Evaluated_list& options = {}) -> std::shared_ptr<drawing::List> {
    REQUIRE(top.bind(viewport));
    auto placed = test::evaluated_list(viewport, 12.0, grips, options);
    REQUIRE(placed.has_value());
    return *std::move(placed);
}

auto choices(CRhinoViewport& viewport, double current, bool press_enabled) -> std::shared_ptr<drawing::List> {
    const std::array grips{
        test::Placed_primitive{.input = test::Placed_primitive::command(rhino_input_kind_choose)},
        test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_choose, 1.0)},
        test::Placed_primitive{
            .origin = ON_3dPoint{2.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .flags = press_enabled ? rhino_part_flags_none : rhino_part_flags_disabled
        }
    };
    return grips_at(viewport, grips, {.components = {{}}, .values = {current}});
}

struct Attached_overlay {
    std::shared_ptr<drawing::Scene> scene;
    std::shared_ptr<Overlay> overlay;
    rhino_handle host;
};

auto attach(const std::shared_ptr<drawing::List>& list, Binding binding = {}) -> Attached_overlay {
    const auto state = std::make_shared<drawing::Scene>(std::make_shared<viewport::Displays>(1U), 1U + viewport::Displays::pool_count, 2U + viewport::Displays::pool_count);
    const auto installed = state->lists.add([&](rhino_handle key) {
        list->state = state;
        list->handle = key;
        return list;
    });
    REQUIRE(installed.has_value());
    const auto overlay = std::make_shared<Overlay>(state, std::weak_ptr<const Overlays>{}, binding, since);
    const auto detached = [&] {
        overlay->canvas = std::make_shared<Canvas>(overlay);
        return true;
    };
    const bool mounted = binding.document == CRhinoDoc::NullRuntimeSerialNumber ? detached() : overlay->mount().has_value();
    REQUIRE(mounted);
    const auto host = state->hosts.add([&](rhino_handle key) { return std::make_unique<Attachment>(list, overlay, key); });
    REQUIRE(host.has_value());
    return {.scene = state, .overlay = overlay, .host = *host};
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Releasing one of two attachments keeps the focused list and its press", "[rhino][overlay]") {
    ON::Begin();
    CRhinoViewport viewport;
    const auto list = choices(viewport, 1.0, false);
    const auto [state, overlay, first] = attach(list);
    const auto second = state->hosts.add([&](rhino_handle key) { return std::make_unique<Attachment>(list, overlay, key); });
    REQUIRE(second.has_value());
    const Part chosen{.list = list->handle, .part = 1U};
    const auto held = overlay->part_of(chosen);
    REQUIRE(held.has_value());
    const auto reference = held->reference();
    list->interaction.pressed = drawing::Press{.part = chosen.part, .faulted = false};
    const auto contact = interaction::pointer_contact(viewport);
    const auto authority = interaction::acquire(list, chosen.part, viewport.DocumentRuntimeSerialNumber(), since, contact);
    overlay->gesture = Pressing{
        .list = list,
        .authority = authority,
        .target = reference,
        .down = {.point = ON_3dPoint::UnsetPoint, .at = since},
        .viewport = viewport.RuntimeSerialNumber(),
        .position = {.viewport = viewport.RuntimeSerialNumber(), .at = {}, .device = {}}
    };
    overlay->focus = reference;
    REQUIRE(drawing::release(*state, first).has_value());
    CHECK(overlay->focused() == chosen);
    CHECK(list->interaction.pressed.has_value());
    CHECK_THAT(stops_of(*overlay, ON_nil_uuid), Catch::Matchers::RangeEquals({chosen}));
    REQUIRE(drawing::release(*state, *second).has_value());
    CHECK_FALSE(overlay->focus);
    CHECK_FALSE(list->interaction.pressed);
    CHECK(stops_of(*overlay, ON_nil_uuid).empty());
}

TEST_CASE("Tab stops offer the chosen choice, else the first enabled one, and every enabled action", "[rhino][overlay]") {
    const auto [current, locked, press_enabled, expected] = GENERATE(table<double, std::optional<std::uint32_t>, bool, std::vector<std::uint32_t>>(
        {{1.0, std::nullopt, false, {1U}}, {1.0, 1U, false, {0U}}, {0.5, std::nullopt, false, {0U}}, {0.5, 0U, false, {1U}}, {1.0, std::nullopt, true, {1U, 2U}}}));
    CAPTURE(current, locked, press_enabled);
    ON::Begin();
    CRhinoViewport viewport;
    const auto list = choices(viewport, current, press_enabled);
    std::ranges::for_each(locked, [&list](std::uint32_t part) { list->marked[part].locked = true; });
    const auto [state, overlay, host] = attach(list);
    const auto matches = [handle = list->handle](Part stop, std::uint32_t part) { return stop == Part{.list = handle, .part = part}; };
    CHECK_THAT(stops_of(*overlay, ON_nil_uuid), Catch::Matchers::RangeEquals(expected, matches));
}

TEST_CASE("Entry positions count only editable fields on accepted labels and follow viewport scale", "[rhino][overlay]") {
    ON::Begin();
    CRhinoViewport viewport;
    const std::array grips{test::Placed_primitive{}, test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}}};
    rhino_component locked{};
    locked.flags = rhino_component_flags_locked;
    const auto list = grips_at(viewport, grips, {.components = {{}, locked, {}}});
    auto& displayed = list->evaluations.emplace_back(std::move(list->measurements.back()));
    displayed.published = std::make_shared<const drawing::List_snapshot>(list->snapshot());
    const auto layout = list->evaluation(viewport.RuntimeSerialNumber());
    REQUIRE(layout.has_value());
    const ON_BoundingBox box{ON_3dPoint{8.0, 12.0, 0.0}, ON_3dPoint{16.0, 20.0, 0.0}};
    std::array labels{
        drawing::Candidate{.anchor = {.fields = {{}}}, .part = 1U, .verdict = drawing::Verdict::accepted},
        drawing::Candidate{.anchor = {.fields = {{}}}, .verdict = drawing::Verdict::refused},
        drawing::Candidate{.anchor = {.fields = {{}, {.component = 1U, .format = 0U, .box = {}}}}, .verdict = drawing::Verdict::accepted},
        drawing::Candidate{.anchor = {.fields = {{.component = 2U, .format = 0U, .box = box}}}, .verdict = drawing::Verdict::accepted}
    };
    layout->candidates.assign_range(labels | std::views::as_rvalue);
    layout->labeled = drawing::Label_key{.refreshes = layout->refreshes, .model = ON_Xform::IdentityTransformation};
    const auto [state, overlay, host] = attach(list, {.owner = {}, .document = CRhinoDoc::NullRuntimeSerialNumber, .viewport = layout->viewport});
    const Part part{.list = list->handle, .part = 0U};
    const auto positions = [&] { return overlay->fields(part); };
    const auto first = positions();
    REQUIRE(first.size() >= 2U);
    CHECK(first[1].component == 2U);
    CHECK(first[1].box.Min() == box.Min());
    layout->dpi = 2.0;
    const auto scaled = positions();
    REQUIRE(scaled.size() == 2U);
    const auto half = ON_Xform::DiagonalTransformation(0.5);
    CHECK(scaled[1].box.Max() == half * box.Max());
    layout->candidates.back().verdict = drawing::Verdict::refused;
    CHECK(std::ranges::distance(overlay->fields(part)) == 1);
    drawing::Rows empty{};
    empty.scale = 1.0;
    auto removed = drawing::prepare_list_parts(std::move(empty));
    REQUIRE(removed.has_value());
    drawing::define(*list, std::move(*removed), since);
    CHECK(positions().empty());
}

TEST_CASE_METHOD(test::Headless_document, "An overlay with keyboard focus owns navigation keys without claiming text entry", test::Headless_document::tags) {
    REQUIRE(ready());
    CRhinoViewport viewport;
    const auto list = grips_at(viewport, std::array{test::Placed_primitive{.input = test::Placed_primitive::command(rhino_input_kind_press)}});
    const auto [state, overlay, host] = attach(list, {.owner = ON_CreateId(), .document = serial(), .viewport = 0U});
    take_focus(*overlay, *document(), {.list = list->handle, .part = 0U}, CRhinoUserInterfaceObject::FocusReason::Pointer, since);
    REQUIRE(overlay->canvas->HasKeyboardFocus());
    auto flags = rhino_input_state_flags_none;
    REQUIRE(rhino_input_state_read(serial(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_focused) != 0U);
    CHECK((flags & rhino_input_state_flags_overlay_entering) == 0U);
    overlay->canvas->release_keyboard_focus(*document());
    REQUIRE(rhino_input_state_read(serial(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_focused) == 0U);
}

TEST_CASE("Right drag orbits unless the frontmost grip offers a secondary action", "[rhino][overlay]") {
    const bool secondary = GENERATE(false, true);
    CAPTURE(secondary);
    ON::Begin();
    CRhinoViewport viewport;
    const auto grip = [](double depth, bool offers) static {
        return test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, depth}, .input = test::Placed_primitive::command(rhino_input_kind_press), .secondary = {.first = 0U, .count = offers ? 1U : 0U}};
    };
    const auto list = grips_at(viewport, std::array{grip(8.0, secondary), grip(2.0, !secondary)});
    CRhinoDisplayPipeline pipeline{viewport};
    CDisplayPipelineAttributes display;
    auto* const previous = viewport.AttachPipeline(&pipeline);
    auto* const attributes = std::exchange(pipeline.m_pDisplayAttrs, &display);
    const auto restore = boost::scope::make_scope_exit([&] noexcept {
        pipeline.m_pDisplayAttrs = attributes;
        viewport.AttachPipeline(previous);
    });
    pipeline.VP() = viewport.VP();
    pipeline.SetDpiScale(1.0F);
    std::ranges::for_each(drawing::prepare_frame(*list, pipeline, since), [&](drawing::Evaluation& ready) { drawing::publish(*list, ready); });
    const auto [state, overlay, host] = attach(list);
    const auto over = [&](CRhinoMouseCallback::mouse_button button) { return overlay->canvas->IsMouseOver({top.port[0] / 2, top.port[1] / 2, button, &viewport}); };
    REQUIRE(over(CRhinoMouseCallback::left_mouse_button));
    CHECK(over(CRhinoMouseCallback::right_mouse_button) == secondary);
}

}
