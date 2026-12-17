#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include <array>
#include <cmath>
#include <cstdint>
#include <memory>
#include <string>
#include <utility>
#include <vector>

#include "rhino/interactive/gestures/solvers.hpp"
#include "rhino/interactive/hosts/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/registrations.hpp"

namespace rhino::interactive::hosts {

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("A typed percentage is a share of the stated whole, else a point in the entire interval, unless percent is the display unit", "[rhino][entry]") {
    const auto [limits, factor, percent_unit, whole, at_none, at_all] = GENERATE(table<rhino_interval, double, bool, double, double, double>(
        {{{-32.0, 64.0}, 1.0, false, 0.0, -32.0, 64.0}, {{12.0, 52.0}, 10.0, false, 0.0, 12.0, 52.0}, {{-32.0, 64.0}, 1.0, false, 7.0, 0.0, 7.0}, {{-1.0, 2.0}, 100.0, true, 0.0, 0.0, 1.0}}));
    const auto percent = GENERATE(range(0, 101, 5));
    CAPTURE(limits.t0, limits.t1, factor, whole, percent);
    ON::Begin();
    constexpr rhino_range unit{.first = 0U, .count = 1U};
    scene::Rows rows{};
    rows.strings = {{scene::key_of({}), ON_wString{}}, {scene::key_of(unit), ON_wString{L"%"}}};
    auto& format = rows.formats.emplace_back();
    format.kind = rhino_format_kind_number;
    format.factor = factor;
    format.digits = 2;
    format.suffix = percent_unit ? unit : rhino_range{};
    auto& component = rows.components.emplace_back();
    component.range = limits;
    component.whole = whole;
    const double initial = std::lerp(limits.t0, limits.t1, 0.375);
    rows.values = {initial};
    std::vector<rhino_display_event_kind> events;
    const rhino_display_callbacks callbacks{
        .on =
            [](void* context, const rhino_display_event* event) {
                static_cast<std::vector<rhino_display_event_kind>*>(context)->push_back(event->kind);
                return rhino_status_done;
            },
        .released = [](void*) {},
        .context = &events
    };
    const auto list = std::make_shared<scene::List>(values::Registration{callbacks}, std::weak_ptr<scene::Scene>{}, rhino_handle{}, std::make_shared<const scene::Rows>(std::move(rows)));
    list->values = {{.current = initial}};
    {
        auto held = gestures::press(list, std::array{0U}, CRhinoDoc::NullRuntimeSerialNumber);
        REQUIRE(held.has_value());
        Entry entry{{}, {}, std::move(*held), {.component = 0U, .format = 0U, .box = {}}};
        entry.SetText((std::to_wstring(percent) + L"%").c_str());
        entry.OnTextChanged();
        CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(std::lerp(at_none, at_all, percent / 100.0), ON_ZERO_TOLERANCE));
    }
    CHECK(events == std::vector{rhino_display_event_kind_canceled});
    CHECK_THAT(list->values.front().current, Catch::Matchers::WithinAbs(initial, 0.0));
}

}
