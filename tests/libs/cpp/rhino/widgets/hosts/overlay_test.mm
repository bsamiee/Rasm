#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <limits>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/errors.h"
#include "rhino/geometry.h"
#include "rhino/identities.h"
#include "rhino/input/getters.h"
#include "rhino/registrations.hpp"
#include "rhino/viewport/displays.hpp"
#include "rhino/widgets/drawing/styles.hpp"
#include "rhino/widgets/hosts/entries.hpp"
#include "rhino/widgets/hosts/overlay.hpp"
#include "rhino/widgets/hosts/scenes.hpp"
#include "rhino/widgets/interaction/events.hpp"
#include "rhino/widgets/interaction/holds.hpp"
#include "rhino/widgets/interaction/pointers.hpp"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hpp"
#include "rhino/widgets/lists/evaluations.hpp"
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/labels.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rhino_host/evaluated_list.hpp"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/top_view.hpp"

namespace rhino::widgets {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto since = Clock::time_point{std::chrono::seconds{10}};
constexpr test::Top_view top{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}};

// --- [FIXTURES] ------------------------------------------------------------------------

auto grips_at(CRhinoViewport& viewport, std::span<const test::Placed_primitive> grips, const test::Evaluated_list& options = {}) -> std::shared_ptr<List> {
    REQUIRE(top.bind(viewport));
    auto placed = test::evaluated_list(viewport, 12.0, grips, options);
    REQUIRE(placed.has_value());
    return *std::move(placed);
}

auto choices(CRhinoViewport& viewport, double current, rhino_part_flags action = rhino_part_flags_disabled) -> std::shared_ptr<List> {
    const std::array grips{
        test::Placed_primitive{.input = test::Placed_primitive::command(rhino_input_kind_choose)},
        test::Placed_primitive{.origin = {1.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_choose, 1.0)},
        test::Placed_primitive{.origin = {2.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .flags = action}
    };
    return grips_at(viewport, grips, {.components = {{}}, .values = {current}});
}

struct Attached_overlay {
    std::shared_ptr<Scene> scene;
    std::shared_ptr<Overlay> overlay;
    rhino_handle host;
};

auto attach(const std::shared_ptr<List>& list, const Binding& binding = {}) -> Attached_overlay {
    const auto state = std::make_shared<Scene>(std::make_shared<viewport::Displays>(1U), 1U + viewport::Displays::pool_count, 2U + viewport::Displays::pool_count);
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

// --- [FOCUS]

TEST_CASE("Releasing one of two attachments keeps the focused list and its press", "[rhino][overlay]") {
    ON::Begin();
    CRhinoViewport viewport;
    const auto list = choices(viewport, 1.0);
    const auto [state, overlay, first] = attach(list);
    const auto second = state->hosts.add([&](rhino_handle key) { return std::make_unique<Attachment>(list, overlay, key); });
    REQUIRE(second.has_value());
    const Part chosen{.list = list->handle, .part = 1U};
    const auto held = overlay->part_of(chosen);
    REQUIRE(held.has_value());
    list->interaction.pressed = Press{.part = chosen.part, .faulted = false};
    overlay->focus = held->reference();
    overlay->gesture = Pressing{
        .list = list,
        .authority = acquire(list, chosen.part, viewport.DocumentRuntimeSerialNumber(), since, pointer_contact(viewport)),
        .target = held->reference(),
        .down = {.point = ON_3dPoint::UnsetPoint, .at = since},
        .viewport = viewport.RuntimeSerialNumber()
    };
    REQUIRE(release(*state, first).has_value());
    CHECK(overlay->focused() == chosen);
    CHECK(list->interaction.pressed.has_value());
    REQUIRE(release(*state, *second).has_value());
    CHECK_FALSE(overlay->focus);
    CHECK_FALSE(list->interaction.pressed);
}

TEST_CASE("Tab stops offer the chosen choice, else the first enabled one, and every enabled action", "[rhino][overlay]") {
    const auto [current, locked, action, expected] = GENERATE(table<double, std::optional<std::uint32_t>, rhino_part_flags, std::vector<std::uint32_t>>(
        {{1.0, std::nullopt, rhino_part_flags_none, {1U, 2U}},
            {1.0, 1U, rhino_part_flags_disabled, {0U}},
            {0.5, std::nullopt, rhino_part_flags_disabled, {0U}},
            {0.5, 0U, rhino_part_flags_disabled, {1U}}}));
    CAPTURE(current, locked.has_value(), locked.value_or(0U));
    ON::Begin();
    CRhinoViewport viewport;
    const auto list = choices(viewport, current, action);
    std::ranges::for_each(locked, [&list](std::uint32_t part) { list->marked[part].locked = true; });
    const auto [state, overlay, host] = attach(list);
    const auto matches = [handle = list->handle](Part stop, std::uint32_t part) { return stop == Part{.list = handle, .part = part}; };
    CHECK_THAT(stops_of(*overlay, ON_nil_uuid), Catch::Matchers::RangeEquals(expected, matches));
}

TEST_CASE_METHOD(test::Headless_document, "An overlay with keyboard focus owns navigation keys without claiming text entry", test::Headless_document::tags) {
    REQUIRE(ready());
    CRhinoViewport viewport;
    const auto list = grips_at(viewport, std::array{test::Placed_primitive{.input = test::Placed_primitive::command(rhino_input_kind_press)}});
    const auto [state, overlay, host] = attach(list, {.owner = ON_CreateId(), .document = serial()});
    const auto claimed = [this] {
        rhino_input_state keyboard{};
        REQUIRE(rhino_input_state_read(serial(), &keyboard) == rhino_status_done);
        return keyboard.flags & (rhino_input_state_flags_overlay_focused | rhino_input_state_flags_overlay_entering);
    };
    take_focus(*overlay, *document(), {.list = list->handle, .part = 0U}, CRhinoUserInterfaceObject::FocusReason::Pointer, since);
    CHECK(claimed() == rhino_input_state_flags_overlay_focused);
    overlay->canvas->release_keyboard_focus(*document());
    CHECK(claimed() == 0U);
}

// --- [POINTERS]

TEST_CASE("Right drag orbits unless the frontmost grip offers a secondary action", "[rhino][overlay]") {
    const bool secondary = GENERATE(false, true);
    CAPTURE(secondary);
    ON::Begin();
    CRhinoViewport viewport;
    const auto grip = [](double depth, bool offers) static {
        return test::Placed_primitive{.origin = {0.0, 0.0, depth}, .input = test::Placed_primitive::command(rhino_input_kind_press), .secondary = {.count = offers ? 1U : 0U}};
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
    std::ranges::for_each(prepare_frame(*list, pipeline, since), [&](Evaluation& ready) { publish(*list, ready); });
    const auto [state, overlay, host] = attach(list);
    const auto over = [&](CRhinoMouseCallback::mouse_button button) { return overlay->canvas->IsMouseOver({top.port[0] / 2, top.port[1] / 2, button, &viewport}); };
    CHECK(over(CRhinoMouseCallback::left_mouse_button));
    CHECK(over(CRhinoMouseCallback::right_mouse_button) == secondary);
}

// --- [ENTRIES]

TEST_CASE("Text entry stops at the unlocked fields of the labels that found room, in points", "[rhino][entry]") {
    ON::Begin();
    CRhinoViewport viewport;
    const std::array grips{test::Placed_primitive{}, test::Placed_primitive{.origin = {1.0, 0.0, 0.0}}};
    const auto list = grips_at(viewport, grips, {.components = {{}, {.flags = rhino_component_flags_locked}, {}}});
    auto& layout = list->evaluations.emplace_back(std::move(list->measurements.back()));
    const auto label = [](std::uint32_t part, std::vector<std::uint32_t> components, Verdict verdict) static {
        const auto field = [](std::uint32_t component) static { return Field{.component = component, .format = 0U, .box = ON_BoundingBox{ON_3dPoint{8.0, 12.0, 0.0}, ON_3dPoint{16.0, 20.0, 0.0}}}; };
        return Candidate{.anchor = {.fields = std::move(components) | std::views::transform(field) | std::ranges::to<std::vector>()}, .part = part, .verdict = verdict};
    };
    layout.candidates = {label(0U, {0U, 1U}, Verdict::accepted), label(0U, {0U}, Verdict::refused), label(0U, {2U}, Verdict::accepted), label(1U, {0U}, Verdict::accepted)};
    layout.labeled = Label_key{.refreshes = layout.refreshes, .model = ON_Xform::IdentityTransformation};
    layout.published = std::make_shared<const List_snapshot>(list->snapshot());
    layout.dpi = 2.0;
    const auto [state, overlay, host] = attach(list, {.viewport = layout.viewport});
    const auto fields = overlay->fields({.list = list->handle, .part = 0U});
    REQUIRE_THAT(fields | std::views::transform(&Field::component), Catch::Matchers::RangeEquals(std::array{0U, 2U}));
    CHECK(fields.back().box.Min() == ON_3dPoint{4.0, 6.0, 0.0});
    CHECK(fields.back().box.Max() == ON_3dPoint{8.0, 10.0, 0.0});
}

TEST_CASE("A typed percentage is a share of a stated whole, else a place between the limits, else a share of the value, unless its field shows percent", "[rhino][entry]") {
    constexpr auto infinity = std::numeric_limits<double>::infinity();
    const auto [limits, whole, factor, suffix, expected] = GENERATE_COPY(table<rhino_interval, double, double, const wchar_t*, double>(
        {{{-32.0, 64.0}, 7.0, 1.0, L"", 2.59}, {{-32.0, 64.0}, 0.0, 1.0, L"", 3.52}, {{-infinity, infinity}, 0.0, 1.0, L"", 2.96}, {{-1.0, 2.0}, 0.0, 100.0, L"%", 0.37}}));
    CAPTURE(limits.t0, limits.t1, whole, factor);
    Rows rows{};
    rows.strings = {{range_key({}), ON_wString{}}, {range_key({.count = 1U}), ON_wString{suffix}}};
    rows.components = {{.range = limits, .whole = whole}};
    rows.formats = {{.factor = factor, .suffix = {.count = 1U}, .kind = rhino_format_kind_number}};
    List list{values::Registration{test::display_callbacks}, {}, {}, std::make_shared<const Rows>(std::move(rows))};
    list.values = {{.initial = 8.0}};
    const auto parsed = parse_value(list, *list.rows, 0U, 0U, ON_wString{L"37%"}, std::nullopt);
    REQUIRE(parsed.has_value());
    CHECK_THAT(*parsed, Catch::Matchers::WithinAbs(expected, ON_ZERO_TOLERANCE));
}

TEST_CASE("Escape in a typed value gives back the value its press found and says so once", "[rhino][entry]") {
    ON::Begin();
    CRhinoViewport viewport;
    const auto list = grips_at(viewport, std::array{test::Placed_primitive{}}, {.components = {{.range = {.t0 = -1.0, .t1 = 2.0}}}, .values = {0.25}});
    unsigned cancellations{};
    const rhino_display_callbacks callbacks{
        .on =
            [](void* context, const rhino_display_event* event) static noexcept {
                *static_cast<unsigned*>(context) += static_cast<unsigned>(event->kind == rhino_display_event_kind_canceled);
                return rhino_status_done;
            },
        .released = [](void*) static noexcept {},
        .context = &cancellations
    };
    list->registration = values::Registration{callbacks};
    const auto contact = pointer_contact(viewport);
    const auto document = viewport.DocumentRuntimeSerialNumber();
    const auto [state, overlay, host] = attach(list, {.document = document, .viewport = contact.viewport_serial});
    const auto target = overlay->part_of(Part{.list = list->handle, .part = 0U});
    auto held = press(list, std::array{0U}, document, since, 0U, acquire(list, 0U, document, since, contact));
    REQUIRE((held && target));
    const auto entry = std::make_shared<Entry>(overlay, *target, *std::move(held), Field{.component = 0U, .format = 0U, .box = {}}, contact, std::shared_ptr<Pointer_drag>{});
    overlay->entry = entry;
    entry->SetText(L"1.5");
    entry->OnTextChanged();
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(1.5, 0.0));
    entry->OnEditCanceled();
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(0.25, 0.0));
    CHECK(cancellations == 1U);
}

}
