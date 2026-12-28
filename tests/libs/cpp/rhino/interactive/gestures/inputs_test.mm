#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>

#include <array>
#include <cstdint>
#include <memory>

#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/errors.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A focused text box reserves keys only in its own document until focus leaves", test::Headless_document::tags) {
    REQUIRE(ready());
    const test::Headless_document other;
    REQUIRE(other.ready());
    const auto add_view = [](unsigned int serial) static -> const CRhinoView& {
        const auto* const view = CRhinoView::FromRuntimeSerialNumber(CRhinoView::CreateView(serial, nullptr, false));
        REQUIRE(view != nullptr);
        REQUIRE(view->IsHeadless());
        return *view;
    };
    const auto& view = add_view(serial());
    add_view(other.serial());
    auto& owner = *document();
    const auto box = std::make_shared<CRhinoUserInterfaceTextBox>();
    box->BindToViewport(view.MainViewport().RuntimeSerialNumber());
    REQUIRE(owner.AddUserInterfaceObject(box, ON_CreateId()));
    const auto remove = boost::scope::make_scope_exit([&owner, token = box->RuntimeSerialNumber()] noexcept { owner.RemoveUserInterfaceObject(token); });
    box->TakeKeyboardFocus(&owner);
    REQUIRE(box->HasKeyboardFocus());
    constexpr auto overlay = rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused;
    const auto focus = [](unsigned int serial) static {
        auto flags = rhino_input_state_flags_none;
        REQUIRE(rhino_input_state_read(serial, &flags) == rhino_status_done);
        return flags & overlay;
    };
    CHECK(focus(serial()) == overlay);
    CHECK(focus(other.serial()) == 0U);
    CRhinoUserInterfaceObject::ClearKeyboardFocus(&owner);
    REQUIRE_FALSE(box->HasKeyboardFocus());
    CHECK(focus(serial()) == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "Input entries refuse workers before reading their arguments and reset what they publish", test::Headless_document::tags) {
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
        @autoreleasepool {
            return std::array{
                rhino_getter_guide_set(&getter, &guide), rhino_number_option_add(&getter, &option, &index), rhino_work_run(serial, {}, -1, nullptr, 0U), rhino_input_state_read(0U, &flags)
            };
        }
    };
    const auto refused = test::off_main_thread(enter);
    CHECK(refused == std::array{rhino_status_declined, rhino_status_declined, rhino_status_declined, rhino_status_declined});
    CHECK(index == 0);
    CHECK(flags == rhino_input_state_flags_none);
    CHECK(enter() == std::array{rhino_status_mismatched, rhino_status_invalid, rhino_status_out_of_range, rhino_status_missing});
}
