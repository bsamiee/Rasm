#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <format>
#include <memory>
#include <utility>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/lettering.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"

namespace rhino::interactive::hosts {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A typed percentage is a share of the stated whole, else a point in the entire interval, unless percent is the display unit", "[rhino][entry]") {
    static constexpr rhino_range unit{.first = 0U, .count = 1U};
    const auto [limits, factor, suffix, whole, expected] = GENERATE(table<rhino_interval, double, rhino_range, double, rhino_interval>(
        {{{-32.0, 64.0}, 1.0, {}, 0.0, {-32.0, 64.0}}, {{12.0, 52.0}, 10.0, {}, 0.0, {12.0, 52.0}}, {{-32.0, 64.0}, 1.0, {}, 7.0, {0.0, 7.0}}, {{-1.0, 2.0}, 100.0, unit, 0.0, {0.0, 1.0}}}));
    const auto percent = GENERATE(0, 37, 100);
    CAPTURE(limits.t0, limits.t1, factor, suffix.count, whole, percent);
    ON::Begin();
    const double initial = std::lerp(limits.t0, limits.t1, 0.375);
    auto rows = std::make_shared<scene::Rows>();
    rows->strings = {{scene::key_of({}), ON_wString{}}, {scene::key_of(unit), ON_wString{L"%"}}};
    rows->formats = {{.factor = factor, .items = {}, .pieces = {}, .suffix = suffix, .unset = {}, .digits = 2, .dimension = 0, .kind = rhino_format_kind_number, .angle = {}, .reserved = {}}};
    rows->values = {initial};
    auto& component = rows->components.emplace_back();
    component.range = limits;
    component.whole = whole;
    std::pair<unsigned, rhino_display_event_kind> events{};
    const rhino_display_callbacks callbacks{
        .on =
            [](void* context, const rhino_display_event* event) static noexcept {
                auto& [count, kind] = *static_cast<decltype(events)*>(context);
                ++count;
                kind = event->kind;
                return rhino_status_done;
            },
        .released = [](void*) static noexcept {},
        .context = &events
    };
    const auto list = std::make_shared<scene::List>(values::Registration{callbacks}, std::weak_ptr<scene::Scene>{}, rhino_handle{}, std::move(rows));
    list->values = {{.current = initial}};
    {
        auto held = gestures::press(list, std::array{0U}, CRhinoDoc::NullRuntimeSerialNumber);
        REQUIRE(held.has_value());
        Entry entry{{}, {}, *std::move(held), {}};
        entry.SetText(std::format(L"{}%", percent).c_str());
        entry.OnTextChanged();
        CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(std::lerp(expected.t0, expected.t1, percent / 100.0), ON_ZERO_TOLERANCE));
    }
    CHECK(events == std::pair{1U, rhino_display_event_kind_canceled});
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(initial, 0.0));
}

}
