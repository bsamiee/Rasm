#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cmath>
#include <cstdint>
#include <format>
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
#include "rhino/registrations.hxx"
#include "rhino/viewport/displays.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/hosts/entries.hxx"
#include "rhino/widgets/hosts/overlay.hxx"
#include "rhino/widgets/hosts/scenes.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/holds.hxx"
#include "rhino/widgets/interaction/pointers.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/evaluations.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "rhino/widgets/text/lettering.hxx"
#include "rhino_host/evaluated_list.hxx"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/top_view.hxx"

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
        test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_choose, 1.0)},
        test::Placed_primitive{.origin = ON_3dPoint{2.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .flags = action}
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
    CHECK_THAT(stops_of(*overlay, ON_nil_uuid), Catch::Matchers::RangeEquals({chosen}));
    REQUIRE(release(*state, *second).has_value());
    CHECK_FALSE(overlay->focus);
    CHECK_FALSE(list->interaction.pressed);
    CHECK(stops_of(*overlay, ON_nil_uuid).empty());
}

TEST_CASE("Tab stops offer the chosen choice, else the first enabled one, and every enabled action", "[rhino][overlay]") {
    const auto [current, locked, action, expected] = GENERATE(table<double, std::optional<std::uint32_t>, rhino_part_flags, std::vector<std::uint32_t>>(
        {{1.0, std::nullopt, rhino_part_flags_disabled, {1U}},
            {1.0, 1U, rhino_part_flags_disabled, {0U}},
            {0.5, std::nullopt, rhino_part_flags_disabled, {0U}},
            {0.5, 0U, rhino_part_flags_disabled, {1U}},
            {1.0, std::nullopt, rhino_part_flags_none, {1U, 2U}}}));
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
        return test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, depth}, .input = test::Placed_primitive::command(rhino_input_kind_press), .secondary = {.count = offers ? 1U : 0U}};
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

TEST_CASE("Entry positions count only editable fields on accepted labels and follow viewport scale", "[rhino][entry]") {
    ON::Begin();
    CRhinoViewport viewport;
    const std::array grips{test::Placed_primitive{}, test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}}};
    const auto list = grips_at(viewport, grips, {.components = {{}, {.flags = rhino_component_flags_locked}, {}}});
    auto& layout = list->evaluations.emplace_back(std::move(list->measurements.back()));
    const ON_BoundingBox box{ON_3dPoint{8.0, 12.0, 0.0}, ON_3dPoint{16.0, 20.0, 0.0}};
    const auto label = [&box](std::uint32_t part, const std::vector<std::uint32_t>& components, Verdict verdict) {
        const auto field = [&box](std::uint32_t component) { return Field{.component = component, .format = 0U, .box = box}; };
        return Candidate{.anchor = {.fields = components | std::views::transform(field) | std::ranges::to<std::vector>()}, .part = part, .verdict = verdict};
    };
    layout.candidates = {label(1U, {0U}, Verdict::accepted), label(0U, {0U}, Verdict::refused), label(0U, {0U, 1U}, Verdict::accepted), label(0U, {2U}, Verdict::accepted)};
    layout.labeled = Label_key{.refreshes = layout.refreshes, .model = ON_Xform::IdentityTransformation};
    layout.published = std::make_shared<const List_snapshot>(list->snapshot());
    const auto [state, overlay, host] = attach(list, {.viewport = layout.viewport});
    const auto fields = [&] { return overlay->fields({.list = list->handle, .part = 0U}); };
    const auto first = fields();
    REQUIRE_THAT(first | std::views::transform(&Field::component), Catch::Matchers::RangeEquals(std::array{0U, 2U}));
    CHECK(first.back().box.Min() == box.Min());
    layout.dpi = 2.0;
    const auto scaled = fields();
    REQUIRE(scaled.size() == 2U);
    CHECK(scaled.back().box.Max() == ON_3dPoint{8.0, 10.0, 0.0});
    layout.candidates.back().verdict = Verdict::refused;
    CHECK(fields().size() == 1U);
    Rows empty{};
    empty.scale = 1.0;
    auto removed = prepare_list_parts(std::move(empty));
    REQUIRE(removed.has_value());
    define(*list, *std::move(removed), since);
    CHECK(fields().empty());
}

TEST_CASE("A typed percentage is a share of the stated whole, else a point in the entire interval, unless percent is the display unit", "[rhino][entry]") {
    const auto [limits, whole, factor, suffix, expected] = GENERATE(table<rhino_interval, double, double, const wchar_t*, rhino_interval>(
        {{{-32.0, 64.0}, 0.0, 1.0, L"", {-32.0, 64.0}}, {{12.0, 52.0}, 0.0, 10.0, L"", {12.0, 52.0}}, {{-32.0, 64.0}, 7.0, 1.0, L"", {0.0, 7.0}}, {{-1.0, 2.0}, 0.0, 100.0, L"%", {0.0, 1.0}}}));
    const auto percent = GENERATE(0, 37, 100);
    CAPTURE(limits.t0, limits.t1, whole, factor, percent);
    ON::Begin();
    CRhinoViewport viewport;
    const double initial = std::lerp(limits.t0, limits.t1, 0.375);
    const auto list = grips_at(viewport, std::array{test::Placed_primitive{}}, {.components = {{.range = limits, .whole = whole}}, .values = {initial}});
    Rows rows = *list->rows;
    rows.strings.insert_or_assign(range_key({.count = 1U}), ON_wString{suffix});
    rows.formats.front().suffix = {.count = 1U};
    rows.formats.front().factor = factor;
    define(*list, std::move(rows), since);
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
    entry->SetText(std::format(L"{}%", percent).c_str());
    entry->OnTextChanged();
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(std::lerp(expected.t0, expected.t1, percent / 100.0), ON_ZERO_TOLERANCE));
    entry->OnEditCanceled();
    CHECK(cancellations == 1U);
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(initial, 0.0));
}

}
