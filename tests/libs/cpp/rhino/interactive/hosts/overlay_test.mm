#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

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

#include "rhino/evaluated_list.hpp"
#include "rhino/headless_document.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/top_view.hpp"
#include "rhino/values/identities.h"

namespace rhino::interactive::hosts {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Offered_stops {
    double current;
    std::optional<std::uint32_t> locked{};
    bool press_enabled{};
    std::vector<std::uint32_t> expected;
};

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto since = scene::Clock::time_point{std::chrono::seconds{10}};
constexpr test::Top_view top{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}};
constexpr double pickbox_radius = 12.0;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto grips_at(const CRhinoViewport& viewport, std::span<const test::Placed_primitive> grips, const test::Evaluated_list& options = {}) -> std::shared_ptr<scene::List> {
    const auto placed = test::evaluated_list(viewport, pickbox_radius, grips, options);
    REQUIRE(placed.has_value());
    return *placed;
}

auto choices(const CRhinoViewport& viewport, double current, bool press_enabled) -> std::shared_ptr<scene::List> {
    const std::array grips{
        test::Placed_primitive{.origin = ON_3dPoint::Origin, .input = test::Placed_primitive::command(rhino_input_kind_choose)},
        test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_choose, 1.0)},
        test::Placed_primitive{
            .origin = ON_3dPoint{2.0, 0.0, 0.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .flags = press_enabled ? rhino_part_flags_none : rhino_part_flags_disabled
        }
    };
    return grips_at(viewport, grips, {.components = std::vector<rhino_component>(1U), .values = {current}});
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Releasing one of two attachments keeps the focused list and its press", "[rhino][overlay]") {
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const auto list = choices(viewport, 1.0, false);
    const auto overlay = std::make_shared<Overlay>(std::weak_ptr<scene::Scene>{}, std::weak_ptr<const Overlays>{}, Binding{}, since);
    REQUIRE(overlay->attach(list).has_value());
    REQUIRE(overlay->attach(list).has_value());
    const Part chosen{.list = list->handle, .part = 1U};
    list->interaction.pressed = scene::Press{.part = chosen.part, .faulted = false};
    overlay->gesture = Pressing{.part = chosen, .defined = list->defined, .viewport = viewport.RuntimeSerialNumber(), .down = {}};
    overlay->focus = chosen;
    overlay->detach(list->handle, since);
    CHECK(overlay->focus == chosen);
    CHECK(list->interaction.pressed.has_value());
    CHECK(stops_of(*overlay, ON_nil_uuid) == std::vector{chosen});
    overlay->detach(list->handle, since);
    CHECK_FALSE(overlay->focus);
    CHECK_FALSE(list->interaction.pressed);
    CHECK(stops_of(*overlay, ON_nil_uuid).empty());
}

TEST_CASE("Tab stops offer the chosen choice, else the first enabled one, and every enabled action", "[rhino][overlay]") {
    const auto row = GENERATE(Catch::Generators::values<Offered_stops>(
        {{.current = 1.0, .expected = {1U}},
            {.current = 1.0, .locked = 1U, .expected = {0U}},
            {.current = 0.5, .expected = {0U}},
            {.current = 0.5, .locked = 0U, .expected = {1U}},
            {.current = 1.0, .press_enabled = true, .expected = {1U, 2U}}}));
    CAPTURE(row.current, row.locked, row.press_enabled);
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const auto list = choices(viewport, row.current, row.press_enabled);
    std::ranges::for_each(row.locked, [&list](std::uint32_t part) { list->marked[part].locked = true; });
    Overlay overlay{{}, {}, Binding{}, since};
    REQUIRE(overlay.attach(list).has_value());
    CHECK(stops_of(overlay, ON_nil_uuid) == (row.expected | std::views::transform([&list](std::uint32_t part) { return Part{.list = list->handle, .part = part}; }) | std::ranges::to<std::vector>()));
}

TEST_CASE("Entry positions count only editable fields on accepted labels and follow viewport scale", "[rhino][overlay]") {
    ON::Begin();
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const std::array grips{test::Placed_primitive{.origin = ON_3dPoint::Origin}, test::Placed_primitive{.origin = ON_3dPoint{1.0, 0.0, 0.0}}};
    rhino_component locked{};
    locked.flags = rhino_component_flags_locked;
    const auto list = grips_at(viewport, grips, {.components = {{}, locked, {}}});
    auto& layout = list->evaluations.front();
    layout.candidates.resize(4U);
    std::ranges::for_each(layout.candidates, [](scene::Candidate& candidate) {
        candidate.verdict = scene::Verdict::accepted;
        candidate.anchor.fields.push_back({.component = 0U, .format = 0U, .box = {}});
    });
    layout.candidates[0].part = 1U;
    layout.candidates[1].verdict = scene::Verdict::refused;
    layout.candidates[2].anchor.fields.push_back({.component = 1U, .format = 0U, .box = {}});
    layout.candidates[3].anchor.fields.front() = {.component = 2U, .format = 0U, .box = ON_BoundingBox{ON_3dPoint{8.0, 12.0, 0.0}, ON_3dPoint{16.0, 20.0, 0.0}}};
    Overlay overlay{{}, {}, Binding{.owner = {}, .document = 0U, .viewport = layout.viewport}, since};
    REQUIRE(overlay.attach(list).has_value());
    const Part part{.list = list->handle, .part = 0U};
    const auto first = overlay.field_at(part, 1U);
    REQUIRE(first.has_value());
    CHECK(first->field.component == 2U);
    CHECK(first->field.box.Min() == ON_3dPoint{8.0, 12.0, 0.0});
    layout.dpi = 2.0;
    const auto scaled = overlay.field_at(part, 1U);
    REQUIRE(scaled.has_value());
    CHECK(scaled->field.box.Max() == ON_3dPoint{8.0, 10.0, 0.0});
    CHECK_FALSE(overlay.field_at(part, 2U));
    layout.candidates.back().verdict = scene::Verdict::refused;
    CHECK_FALSE(overlay.field_at(part, 1U));
    scene::Rows empty{};
    empty.scale = 1.0;
    auto removed = scene::prepare_list_parts(std::move(empty));
    REQUIRE(removed.has_value());
    scene::define(*list, std::move(*removed), since);
    CHECK_FALSE(overlay.field_at(part, 0U));
}

TEST_CASE_METHOD(test::Headless_document, "An overlay with keyboard focus owns navigation keys without claiming text entry", "[rhino][overlay]") {
    REQUIRE(ready());
    CRhinoViewport viewport;
    REQUIRE(top.bind(viewport));
    const auto list = grips_at(viewport, std::array{test::Placed_primitive{.origin = ON_3dPoint::Origin, .input = test::Placed_primitive::command(rhino_input_kind_press)}});
    const Binding binding{.owner = ON_CreateId(), .document = serial(), .viewport = 0U};
    const auto overlay = std::make_shared<Overlay>(std::weak_ptr<scene::Scene>{}, std::weak_ptr<const Overlays>{}, binding, since);
    REQUIRE(overlay->attach(list).has_value());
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
    REQUIRE(top.bind(viewport));
    const std::array grips{
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 8.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .secondary = {.first = 0U, .count = secondary ? 1U : 0U}},
        test::Placed_primitive{.origin = ON_3dPoint{0.0, 0.0, 2.0}, .input = test::Placed_primitive::command(rhino_input_kind_press), .secondary = {.first = 0U, .count = secondary ? 0U : 1U}}
    };
    const auto list = grips_at(viewport, grips);
    const auto overlay = std::make_shared<Overlay>(std::weak_ptr<scene::Scene>{}, std::weak_ptr<const Overlays>{}, Binding{}, since);
    REQUIRE(overlay->attach(list).has_value());
    const CRhinoMouseEventArgs primary{top.port[0] / 2, top.port[1] / 2, CRhinoMouseCallback::left_mouse_button, &viewport};
    const CRhinoMouseEventArgs orbit{top.port[0] / 2, top.port[1] / 2, CRhinoMouseCallback::right_mouse_button, &viewport};
    REQUIRE(overlay->canvas->IsMouseOver(primary));
    CHECK(overlay->canvas->IsMouseOver(orbit) == secondary);
}

}
