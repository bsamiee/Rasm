#include <array>
#include <cstdint>
#include <memory>

#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include "data/outcomes/borrowed.hxx"
#include "rhino/errors.h"
#include "rhino/input/getters.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A focused text box reserves keys only in its own document until focus leaves", test::Headless_document::tags) {
    REQUIRE(ready());
    const test::Headless_document other;
    REQUIRE(other.ready());
    const auto add_view = [](unsigned int document) static { return data::outcomes::borrowed(CRhinoView::FromRuntimeSerialNumber(CRhinoView::CreateView(document, nullptr, false))); };
    const auto view = add_view(serial());
    REQUIRE((view && add_view(other.serial())));
    auto& owner = *document();
    const auto box = std::make_shared<CRhinoUserInterfaceTextBox>();
    box->BindToViewport(view->MainViewport().RuntimeSerialNumber());
    REQUIRE(owner.AddUserInterfaceObject(box, ON_CreateId()));
    const auto remove = boost::scope::make_scope_exit([&owner, token = box->RuntimeSerialNumber()] noexcept { owner.RemoveUserInterfaceObject(token); });
    constexpr auto reserved = rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused;
    const auto claimed = [](unsigned int document) static {
        rhino_input_state state{};
        REQUIRE(rhino_input_state_read(document, &state) == rhino_status_done);
        return state.flags & reserved;
    };
    box->TakeKeyboardFocus(&owner);
    REQUIRE(box->HasKeyboardFocus());
    CHECK(claimed(serial()) == reserved);
    CHECK(claimed(other.serial()) == 0U);
    CRhinoUserInterfaceObject::ClearKeyboardFocus(&owner);
    CHECK(claimed(serial()) == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "Input entries refuse workers before reading their arguments and reset what they publish", test::Headless_document::tags) {
    REQUIRE(ready());
    CRhinoGetPoint getter;
    const rhino_getter_settings settings{.flags = rhino_getter_flags_ignores_history_dependents};
    double value{};
    const rhino_number_option option{.english = {.count = 1U}, .value = &value};
    std::int32_t index = -1;
    rhino_input_state state{.flags = rhino_input_state_flags_overlay_focused};
    const auto enter = [&] {
        @autoreleasepool {
            return std::array{rhino_getter_configure(&getter, &settings), rhino_number_option_add(&getter, &option, &index), rhino_input_state_read(ON_UNSET_UINT_INDEX, &state)};
        }
    };
    CHECK(test::off_main_thread(enter) == std::array{rhino_status_declined, rhino_status_declined, rhino_status_declined});
    CHECK(index == 0);
    CHECK(state.flags == rhino_input_state_flags_none);
    CHECK(enter() == std::array{rhino_status_mismatched, rhino_status_invalid, rhino_status_missing});
}

TEST_CASE_METHOD(test::Headless_document, "Number options accept one-sided ranges and leave invalid ranges unregistered", test::Headless_document::tags) {
    REQUIRE(ready());
    const auto [lower, upper, status] = GENERATE(table<double, double, rhino_status>({
        {ON_UNSET_VALUE, 1.0, rhino_status_done},
        {-1.0, ON_UNSET_VALUE, rhino_status_done},
        {1.0, -1.0, rhino_status_invalid},
        {ON_DBL_QNAN, 1.0, rhino_status_invalid},
        {-1.0, ON_DBL_QNAN, rhino_status_invalid},
    }));
    constexpr auto name = test::nul_split_text(1UZ);
    double value{};
    CRhinoGetPoint getter;
    const rhino_number_option option{.english = name, .localized = name, .value = &value, .range = {.t0 = lower, .t1 = upper}};
    std::int32_t index = -1;
    CHECK(rhino_number_option_add(&getter, &option, &index) == status);
    CHECK(getter.OptionCount() == (status == rhino_status_done ? 1 : 0));
    CHECK(index == getter.OptionCount());
}
