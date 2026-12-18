#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>

#include <algorithm>
#include <array>
#include <cstdint>
#include <memory>
#include <thread>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A focused text box reserves keys only in its own document until focus leaves", "[rhino][input]") {
    REQUIRE(ready());
    const test::Headless_document other;
    REQUIRE(other.ready());
    const auto view_serial = CRhinoView::CreateView(serial(), nullptr, false);
    const auto other_view_serial = CRhinoView::CreateView(other.serial(), nullptr, false);
    const auto* view = CRhinoView::FromRuntimeSerialNumber(view_serial);
    const auto* other_view = CRhinoView::FromRuntimeSerialNumber(other_view_serial);
    REQUIRE(view != nullptr);
    REQUIRE(other_view != nullptr);
    REQUIRE(view->IsHeadless());
    REQUIRE(other_view->IsHeadless());
    const auto box = std::make_shared<CRhinoUserInterfaceTextBox>();
    box->BindToViewport(view->MainViewport().RuntimeSerialNumber());
    REQUIRE(document()->AddUserInterfaceObject(box, ON_CreateId()));
    const auto remove = boost::scope::make_scope_exit([&] noexcept {
        std::ranges::for_each(rhino::values::borrowed(document()), [&](CRhinoDoc& live) { live.RemoveUserInterfaceObject(box->RuntimeSerialNumber()); });
    });
    box->TakeKeyboardFocus(document());
    REQUIRE(box->HasKeyboardFocus());
    auto flags = rhino_input_state_flags_none;
    REQUIRE(rhino_input_state_read(serial(), &flags) == rhino_status_done);
    CHECK((flags & (rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused)) == (rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused));
    REQUIRE(rhino_input_state_read(other.serial(), &flags) == rhino_status_done);
    CHECK((flags & (rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused)) == 0U);
    CRhinoUserInterfaceObject::ClearKeyboardFocus(document());
    REQUIRE_FALSE(box->HasKeyboardFocus());
    REQUIRE(rhino_input_state_read(serial(), &flags) == rhino_status_done);
    CHECK((flags & (rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused)) == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "Input entries refuse workers before reading their arguments and reset what they publish", "[rhino][input]") {
    REQUIRE(ready());
    CRhinoGetPoint getter;
    rhino_getter_guide guide{};
    guide.flags = rhino_guide_flags_ignores_history_dependents;
    double value{};
    rhino_number_option option{};
    option.value = &value;
    option.english.count = 1U;
    const auto serial = this->serial();
    std::int32_t index = -1;
    auto flags = rhino_input_state_flags_overlay_focused;
    const auto enter = [&] {
        return std::array{rhino_getter_guide_set(&getter, &guide), rhino_number_option_add(&getter, &option, &index), rhino_work_run(serial, {}, -1, nullptr, 0U), rhino_input_state_read(0U, &flags)};
    };
    std::array<rhino_status, 4> refused{};
    std::jthread{[&] { refused = enter(); }}.join();
    CHECK(refused == std::array{rhino_status_declined, rhino_status_declined, rhino_status_declined, rhino_status_declined});
    CHECK(index == 0);
    CHECK(flags == rhino_input_state_flags_none);
    CHECK(enter() == std::array{rhino_status_mismatched, rhino_status_invalid, rhino_status_out_of_range, rhino_status_missing});
}
