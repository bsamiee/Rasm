#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <format>
#include <memory>
#include <utility>

#include "rhino/geometry.h"
#include "rhino/identities.h"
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
#include "rhino/widgets/lists/rows.hpp"
#include "rhino/widgets/text/lettering.hpp"
#include "rhino_host/top_view.hpp"

namespace rhino::widgets {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A typed percentage is a share of the stated whole, else a point in the entire interval, unless percent is the display unit", "[rhino][entry]") {
    static constexpr rhino_range unit{.first = 0U, .count = 1U};
    const auto [limits, factor, suffix, whole, expected] = GENERATE(table<rhino_interval, double, rhino_range, double, rhino_interval>(
        {{{-32.0, 64.0}, 1.0, {}, 0.0, {-32.0, 64.0}}, {{12.0, 52.0}, 10.0, {}, 0.0, {12.0, 52.0}}, {{-32.0, 64.0}, 1.0, {}, 7.0, {0.0, 7.0}}, {{-1.0, 2.0}, 100.0, unit, 0.0, {0.0, 1.0}}}));
    const auto percent = GENERATE(0, 37, 100);
    CAPTURE(limits.t0, limits.t1, factor, suffix.count, whole, percent);
    ON::Begin();
    CRhinoViewport view;
    constexpr test::Top_view projection{.port = {200, 200}, .pixels_per_unit = 10.0, .eye = 20.0, .depth = {1.0, 40.0}};
    REQUIRE(projection.bind(view));
    const auto document = view.DocumentRuntimeSerialNumber();
    const auto contact = pointer_contact(view);
    constexpr Clock::time_point at{};
    constexpr std::uint32_t part = 0U;
    constexpr std::uint32_t column = 0U;
    const double initial = std::lerp(limits.t0, limits.t1, 0.375);

    Rows rows{};
    rows.scale = 1.0;
    rows.strings = {{range_key({}), ON_wString{}}, {range_key(unit), ON_wString{L"%"}}};
    rows.formats = {{.factor = factor, .items = {}, .pieces = {}, .suffix = suffix, .unset = {}, .digits = 2, .dimension = 0, .kind = rhino_format_kind_number, .angle = {}, .reserved = {}}};
    rows.values = {initial};
    rows.styles.emplace_back();
    auto& row = rows.parts.emplace_back();
    row.xaxis.x = row.yaxis.y = 1.0;
    auto& component = rows.components.emplace_back();
    component.range = limits;
    component.whole = whole;
    auto prepared = prepare_list_parts(std::move(rows));
    REQUIRE(prepared.has_value());

    unsigned cancellations{};
    const rhino_display_callbacks callbacks{
        .on =
            [](void* context, const rhino_display_event* event) static noexcept {
                *static_cast<unsigned*>(context) += static_cast<unsigned>(event->kind == rhino_display_event_kind_canceled);
                return rhino_status_done;
            },
        .released = [](void*) static noexcept {},
        .context = &cancellations,
        .paint = nullptr
    };
    constexpr unsigned list_pool = 1U + viewport::Displays::pool_count;
    const auto state = std::make_shared<Scene>(std::make_shared<viewport::Displays>(1U), list_pool, list_pool + 1U);
    const auto installed =
        state->lists.add([&](rhino_handle key) { return std::make_shared<List>(values::Registration{callbacks}, state, key, std::make_shared<const Rows>()); }).and_then([&](rhino_handle key) {
            return state->lists.find(key);
        });
    REQUIRE(installed.has_value());
    const auto& list = installed->get();
    define(*list, *std::move(prepared), at);
    const auto overlay = std::make_shared<Overlay>(state, std::weak_ptr<const Overlays>{}, Binding{.owner = {}, .document = document, .viewport = contact.viewport_serial}, at);
    const auto attachment = state->hosts.add([&](rhino_handle key) { return std::make_unique<Attachment>(list, overlay, key); });
    REQUIRE(attachment.has_value());
    const auto target = overlay->part_of(Part{.list = list->handle, .part = part});
    const auto authority = acquire(list, part, document, at, contact);
    auto held = press(list, std::array{column}, document, at, part, authority);
    REQUIRE((held && target));

    const auto entry = std::make_shared<Entry>(overlay, *target, *std::move(held), Field{.component = column, .format = 0U, .box = {}}, contact, std::shared_ptr<Pointer_drag>{});
    overlay->entry = entry;
    const auto text = std::format(L"{}%", percent);
    entry->SetText(text.c_str());
    entry->OnTextChanged();
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(std::lerp(expected.t0, expected.t1, percent / 100.0), ON_ZERO_TOLERANCE));
    entry->OnEditCanceled();
    CHECK(cancellations == 1U);
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(initial, 0.0));
}

}
