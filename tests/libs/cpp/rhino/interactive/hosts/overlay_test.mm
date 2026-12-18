#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/interactive/hosts/interactions.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/evaluations.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"

namespace rhino::interactive::hosts {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto since = scene::Clock::time_point{std::chrono::seconds{10}};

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

auto placement(ON_3dPoint origin) -> scene::Placement {
    const ON_Xform frame = ON_Xform::TranslationTransformation(origin - ON_3dPoint::Origin);
    return {
        .frame = {.xform = frame, .sized = frame, .inverse = frame.Inverse(), .origin = origin, .ahead = true},
        .shown = 1.0,
        .opacity = 1.0,
        .copies = 1U,
        .state = rhino_style_state_idle,
        .visible = true
    };
}

auto picking_list(const CRhinoViewport& viewport, std::span<const ON_3dPoint> origins, rhino_place point = {}) -> std::unique_ptr<scene::List> {
    scene::Rows rows{};
    rows.styles.resize(1U);
    rows.styles.front().pickbox_radius = 12.0;
    rows.parts = std::views::indices(static_cast<std::uint32_t>(origins.size())) | std::views::transform([](std::uint32_t part) {
        rhino_part row{};
        row.primitives = {.first = part, .count = 1U};
        row.group = part;
        row.frame_kind = rhino_frame_kind_model;
        return row;
    }) | std::ranges::to<std::vector>();
    rows.facts.resize(origins.size());
    rows.primitives.assign(origins.size(), scene::Primitive{.shape = point});
    auto list =
        std::make_unique<scene::List>(rhino::values::Registration{rhino_display_callbacks{}}, std::weak_ptr<scene::Scene>{}, rhino_handle{}, std::make_shared<const scene::Rows>(std::move(rows)));
    list->marked.resize(origins.size());
    list->evaluations.resize(1U);
    scene::Evaluation& evaluation = list->evaluations.front();
    evaluation.refreshed.emplace();
    evaluation.dpi = 1.0;
    evaluation.viewport = viewport.RuntimeSerialNumber();
    evaluation.built.resize(origins.size());
    evaluation.placements = origins | std::views::transform(placement) | std::ranges::to<std::vector>();
    return list;
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Pointer distance takes precedence over camera depth when grips overlap", "[rhino][interactive]") {
    const auto [first, second, winner] = GENERATE(
        Catch::Generators::table<ON_3dPoint, ON_3dPoint, std::uint32_t>({{ON_3dPoint{0.5, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 1U}, {ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}, 0U}}));
    CAPTURE(first.x, first.z, second.x, second.z, winner);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{first, second};
    const auto owner = picking_list(viewport, origins);
    scene::List& list = *owner;
    const auto center = ON_2dPoint{100.0, 100.0};
    const auto hit = scene::pick(list, viewport, center, scene::Selection{});
    REQUIRE(hit.has_value());
    CHECK(hit->part == winner);
    CHECK(hit->origin == origins[winner]);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(20.0 - origins[winner].z, 1.0e-8));
}

TEST_CASE("A hidden or disabled grip yields the hit to the one behind it", "[rhino][interactive]") {
    const auto disabled = GENERATE(false, true);
    CAPTURE(disabled);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}};
    const auto owner = picking_list(viewport, origins);
    scene::List& list = *owner;
    scene::Rows disabled_rows = *list.rows;
    disabled_rows.parts.front().flags = disabled ? rhino_part_flags_disabled : rhino_part_flags_none;
    list.rows = std::make_shared<const scene::Rows>(std::move(disabled_rows));
    list.evaluations.front().placements.front().visible = disabled;
    const auto after = scene::pick(list, viewport, ON_2dPoint{100.0, 100.0}, {});
    REQUIRE(after.has_value());
    CHECK(after->part == 1U);
    scene::Rows hidden_rows = *list.rows;
    hidden_rows.presence = rhino_presence_flags_hidden;
    list.rows = std::make_shared<const scene::Rows>(std::move(hidden_rows));
    CHECK(scene::pick(list, viewport, ON_2dPoint{100.0, 100.0}, {}) == std::nullopt);
}

TEST_CASE("Picking a repeated grip applies its rotation before the translation", "[rhino][interactive]") {
    const auto [copy, point] = GENERATE(Catch::Generators::table<std::uint32_t, ON_3dPoint>({{1U, ON_3dPoint{0.0, 4.0, 2.0}}, {2U, ON_3dPoint{3.0, 4.0, 4.0}}}));
    CAPTURE(copy);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const ON_3dPoint origin{0.5, -2.0, 3.0};
    const auto owner = picking_list(viewport, std::span{&origin, 1U}, rhino_place{.x = {.constant = 1.0, .program = {}}, .y = {.constant = 2.0, .program = {}}, .z = {}});
    scene::List& list = *owner;
    auto& repeated = list.evaluations.front().placements.front();
    repeated.copies = 4U;
    repeated.frame.offset = ON_3dVector{2.0, 3.0, 2.0};
    repeated.frame.rotation = std::numbers::pi / 2.0;
    ON_Xform screen;
    REQUIRE(viewport.VP().GetXform(ON::world_cs, ON::screen_cs, screen));
    const ON_3dPoint at = screen * (origin + ON_3dVector{point});
    const auto hit = scene::pick(list, viewport, ON_2dPoint{at.x, at.y}, {});
    REQUIRE(hit.has_value());
    CHECK(hit->part == 0U);
    CHECK_THAT(hit->distance, Catch::Matchers::WithinAbs(0.0, 1.0e-8));
    CHECK_THAT(hit->depth, Catch::Matchers::WithinAbs(17.0 - (2.0 * copy), 1.0e-8));
}

TEST_CASE_METHOD(test::Headless_document, "An overlay with keyboard focus owns navigation keys without claiming text entry", "[rhino][overlay]") {
    REQUIRE(ready());
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{ON_3dPoint::Origin};
    const std::shared_ptr<scene::List> list = picking_list(viewport, origins);
    auto rows = std::make_shared<scene::Rows>(*list->rows);
    rows->parts.front().input.kind = rhino_input_kind_press;
    rows->facts.front().responsive = true;
    list->rows = std::move(rows);
    const Binding binding{.owner = ON_CreateId(), .document = ownership.get(), .viewport = 0U};
    const auto overlay = std::make_shared<Overlay>(std::weak_ptr<scene::Scene>{}, std::weak_ptr<const Overlays>{}, binding, since);
    REQUIRE(overlay->attach(list).has_value());
    take_focus(*overlay, *document, {.list = list->handle, .part = 0U}, CRhinoUserInterfaceObject::FocusReason::Pointer, since);
    REQUIRE(overlay->canvas->HasKeyboardFocus());
    auto flags = rhino_input_state_flags_none;
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_focused) != 0U);
    CHECK((flags & rhino_input_state_flags_overlay_entering) == 0U);
    overlay->canvas->release_keyboard_focus(*document);
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_focused) == 0U);
}

TEST_CASE("Right drag orbits unless the frontmost grip offers a secondary action", "[rhino][overlay]") {
    const bool secondary = GENERATE(false, true);
    CAPTURE(secondary);
    ON::Begin();
    CRhinoViewport viewport;
    configure(viewport);
    const std::array origins{ON_3dPoint{0.0, 0.0, 8.0}, ON_3dPoint{0.0, 0.0, 2.0}};
    const std::shared_ptr<scene::List> list = picking_list(viewport, origins);
    auto rows = std::make_shared<scene::Rows>(*list->rows);
    std::ranges::for_each(rows->parts, [](rhino_part& part) { part.input.kind = rhino_input_kind_press; });
    rows->parts[secondary ? 0U : 1U].secondary.count = 1U;
    std::ranges::for_each(rows->facts, [](scene::Part_facts& facts) { facts.responsive = true; });
    list->rows = std::move(rows);
    const auto overlay = std::make_shared<Overlay>(std::weak_ptr<scene::Scene>{}, std::weak_ptr<const Overlays>{}, Binding{}, since);
    REQUIRE(overlay->attach(list).has_value());
    const CRhinoMouseEventArgs primary{100, 100, CRhinoMouseCallback::left_mouse_button, &viewport};
    const CRhinoMouseEventArgs orbit{100, 100, CRhinoMouseCallback::right_mouse_button, &viewport};
    REQUIRE(overlay->canvas->IsMouseOver(primary));
    CHECK(overlay->canvas->IsMouseOver(orbit) == secondary);
}

}
