#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>

#include <cstdint>
#include <memory>
#include <thread>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/gestures/inputs.h"
#include "rhino/values/errors.h"

// --- [TYPES] ---------------------------------------------------------------------------

static_assert(sizeof(rhino_input_state_flags) == sizeof(std::uint32_t));
static_assert(rhino_input_state_flags_in_command == 1U);
static_assert(rhino_input_state_flags_prompt_active == 2U);
static_assert(rhino_input_state_flags_overlay_focused == 4U);
static_assert(rhino_input_state_flags_overlay_entering == 8U);

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE_METHOD(test::Headless_document, "A prompt outside a command reserves printable keys without claiming overlay focus", "[rhino][input]") {
    REQUIRE(ready());
    auto& app = RhinoApp();
    REQUIRE(app.InCommand() == 0);
    ON_wString idle;
    REQUIRE(app.GetCommandPrompt(idle));
    const auto restore = boost::scope::make_scope_exit([&] noexcept { app.SetCommandPromptMessage(idle.Array()); });
    auto flags = rhino_input_state_flags_overlay_entering;
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK(flags == rhino_input_state_flags_none);
    app.SetCommandPrompt(L"Pick a focus distance");
    ON_wString active;
    REQUIRE(app.GetCommandPrompt(active));
    REQUIRE_FALSE(active.EqualOrdinal(idle, false));
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK(flags == rhino_input_state_flags_prompt_active);
}

TEST_CASE_METHOD(test::Headless_document, "A focused text box reserves keys only in its own document until focus leaves", "[rhino][input]") {
    REQUIRE(ready());
    const test::Headless_document other;
    REQUIRE(other.ready());
    const auto view_serial = CRhinoView::CreateView(ownership.get(), nullptr, false);
    const auto other_view_serial = CRhinoView::CreateView(other.ownership.get(), nullptr, false);
    const auto* view = CRhinoView::FromRuntimeSerialNumber(view_serial);
    const auto* other_view = CRhinoView::FromRuntimeSerialNumber(other_view_serial);
    REQUIRE(view != nullptr);
    REQUIRE(other_view != nullptr);
    REQUIRE(view->IsHeadless());
    REQUIRE(other_view->IsHeadless());
    const auto box = std::make_shared<CRhinoUserInterfaceTextBox>();
    box->BindToViewport(view->MainViewport().RuntimeSerialNumber());
    REQUIRE(document->AddUserInterfaceObject(box, ON_CreateId()));
    const auto remove = boost::scope::make_scope_exit([&] noexcept { document->RemoveUserInterfaceObject(box->RuntimeSerialNumber()); });
    box->TakeKeyboardFocus(document);
    REQUIRE(box->HasKeyboardFocus());
    auto flags = rhino_input_state_flags_none;
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_entering) != 0U);
    REQUIRE(rhino_input_state_read(other.ownership.get(), &flags) == rhino_status_done);
    CHECK((flags & (rhino_input_state_flags_overlay_entering | rhino_input_state_flags_overlay_focused)) == 0U);
    CRhinoUserInterfaceObject::ClearKeyboardFocus(document);
    REQUIRE_FALSE(box->HasKeyboardFocus());
    REQUIRE(rhino_input_state_read(ownership.get(), &flags) == rhino_status_done);
    CHECK((flags & rhino_input_state_flags_overlay_entering) == 0U);
}

TEST_CASE_METHOD(test::Headless_document, "A worker cannot claim a key from stale input state", "[rhino][input]") {
    REQUIRE(ready());
    auto flags = rhino_input_state_flags_overlay_focused;
    auto result = rhino_status_done;
    const auto serial = ownership.get();
    std::jthread{[&] { result = rhino_input_state_read(serial, &flags); }}.join();
    CHECK(result == rhino_status_declined);
    CHECK(flags == rhino_input_state_flags_none);
}
