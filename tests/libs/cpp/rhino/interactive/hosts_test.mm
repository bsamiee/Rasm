#if !__has_feature(objc_arc)
#error "Objective-C++ tests compile with -fobjc-arc"
#endif

#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <bit>
#include <cstddef>
#include <cstdint>
#include <format>
#include <limits>
#include <memory>
#include <numbers>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/interactive/gumball.h"
#include "rhino/interactive/hosts/grips.hpp"
#include "rhino/interactive/hosts/hosts.h"
#include "rhino/interactive/hosts/widgets.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"
#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"

namespace {

using Catch::Matchers::RangeEquals;
using Catch::Matchers::WithinAbs;
using rasm::test::approx_vec;
using rhino::interactive::scene::copy_of;
using rhino::interactive::scene::Evaluation;
using rhino::interactive::scene::List;
using rhino::interactive::scene::pick;
using rhino::interactive::scene::Placement;
using rhino::interactive::scene::Primitive;
using rhino::interactive::scene::Rows;
using rhino::interactive::scene::Scene;
using rhino::interactive::scene::Selection;

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr rasm_rhino_uuid product{.data1 = 0x395173BEU, .data2 = 0xE221U, .data3 = 0x45F3U, .data4 = {0x85U, 0x31U, 0x2AU, 0x0BU, 0x68U, 0xC9U, 0xD1U, 0x04U}};
constexpr std::uint32_t limit = std::numeric_limits<std::uint32_t>::max();
constexpr rasm_rhino_plane xy_plane{
    .origin = {}, .xaxis = {.x = 1.0, .y = 0.0, .z = 0.0}, .yaxis = {.x = 0.0, .y = 1.0, .z = 0.0}, .zaxis = {.x = 0.0, .y = 0.0, .z = 1.0}, .equation = {0.0, 0.0, 1.0, 0.0}
};

// --- [MODELS] --------------------------------------------------------------------------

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

TEST_CASE("Hit selection prefers the nearest pointer distance and then the nearer camera depth", "[unit][rhino][interactive]") {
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

TEST_CASE("Hidden and disabled parts cannot out-rank a visible selectable part", "[unit][rhino][interactive]") {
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

TEST_CASE("Repeated placements rotate then translate every copy and pick the transformed primitive", "[unit][rhino][interactive]") {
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
        .data = {.widget = {.associated = nullptr, .attributes = {.data = nullptr, .count = 0U, .version = 0, .opennurbs = 0U}, .associated_count = 1U, .document = document.serial(), .follows = false, .reserved = {}}},
        .kind = rasm_rhino_host_kind_widget,
        .reserved = 0U
    };
    CHECK(rasm_rhino_host_add(raw, list, &malformed, &host) == rasm_rhino_status_invalid);
    CHECK(host == rasm_rhino_handle{});
    CHECK(rasm_rhino_release(raw, list) == rasm_rhino_status_done);
}
