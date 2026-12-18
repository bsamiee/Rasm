#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>

#include "rhino/headless_document.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/library_session.hpp"
#include "rhino/session/library.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Refusing a session clears the incoming pointer without consuming the previous owner", "[rhino][session]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    REQUIRE(library.ownership != nullptr);
    auto* incoming = library.ownership.get();
    SECTION("An anonymous product has no ownership identity") { CHECK(rhino_open({}, &incoming) == rhino_status_invalid); }
    SECTION("A worker cannot open a host session") {
        const auto open = [](rhino_uuid product, rhino_session*& output) static { return rhino_open(product, &output); };
        CHECK(test::off_main_thread(open, library.product, incoming) == rhino_status_declined);
    }
    CHECK(incoming == nullptr);
    CHECK(rhino_release(library.ownership.get(), {}) == rhino_status_mismatched);
}

TEST_CASE_METHOD(test::Headless_document, "Overlapping history pauses restore the pending command only when the last owner leaves", "[rhino][session]") {
    REQUIRE(ready());
    auto* history = RhinoHistoryManager(document);
    REQUIRE(history != nullptr);
    const auto depth = history->RecordSettingStackCount();
    const auto pending = history->RecordNextCommand();
    const auto restore = boost::scope::make_scope_exit([&] noexcept { history->SetRecordNextCommand(pending); });
    const bool next = GENERATE(false, true);
    history->SetRecordNextCommand(next);
    test::Library_session first;
    test::Library_session second{.product = first.product};
    REQUIRE(std::array{first.opened, second.opened} == std::array{rhino_status_done, rhino_status_done});
    const rhino_hold pause{.kind = rhino_hold_kind_history_recording, .data = {.document = ownership.get()}};
    rhino_handle earlier{};
    rhino_handle later{};
    REQUIRE(rhino_hold_add(first.ownership.get(), &pause, &earlier) == rhino_status_done);
    REQUIRE(rhino_hold_add(second.ownership.get(), &pause, &later) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK(rhino_release(first.ownership.get(), later) == rhino_status_mismatched);
    CHECK(rhino_hold_restore(first.ownership.get(), earlier) == rhino_status_mismatched);
    const bool newest = GENERATE(false, true);
    const auto& releasing = newest ? second : first;
    auto& remaining = newest ? first : second;
    REQUIRE(rhino_release(releasing.ownership.get(), newest ? later : earlier) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() > depth);
    CHECK_FALSE(history->RecordNextCommand());
    remaining.ownership.reset();
    CHECK(history->RecordSettingStackCount() == depth);
    CHECK(history->RecordNextCommand() == next);
}

TEST_CASE("A stale or off-thread release cannot retire the replacement display registration", "[rhino][session]") {
    ON::Begin();
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    rhino_display_list list{};
    list.scale = 1.0;
    const auto old = test::Display_list_registration::add(library.ownership.get(), list);
    REQUIRE(old.has_value());
    REQUIRE(rhino_release(library.ownership.get(), old->handle()) == rhino_status_done);
    const auto replacement = test::Display_list_registration::add(library.ownership.get(), list);
    REQUIRE(replacement.has_value());
    CHECK(rhino_release(library.ownership.get(), old->handle()) == rhino_status_missing);
    CHECK(test::off_main_thread([&] { return rhino_release(library.ownership.get(), replacement->handle()); }) == rhino_status_declined);
    CHECK(old->await_release() == 1U);
    CHECK(replacement->releases() == 0U);
    library.ownership.reset();
    CHECK(replacement->await_release() == 1U);
}

TEST_CASE("Reopening a product leaves its closed session and registrations retired", "[rhino][session]") {
    ON::Begin();
    test::Library_session first;
    REQUIRE(first.opened == rhino_status_done);
    auto* const closed = first.ownership.get();
    rhino_display_list list{};
    list.scale = 1.0;
    const auto retired = test::Display_list_registration::add(closed, list);
    REQUIRE(retired.has_value());
    first.ownership.reset();
    CHECK(retired->await_release() == 1U);

    test::Library_session reopened{.product = first.product};
    REQUIRE(reopened.opened == rhino_status_done);
    const auto current = test::Display_list_registration::add(reopened.ownership.get(), list);
    REQUIRE(current.has_value());
    CHECK(rhino_release(closed, current->handle()) == rhino_status_missing);
    CHECK(rhino_release(reopened.ownership.get(), retired->handle()) == rhino_status_mismatched);
    rhino_close(closed);
    CHECK(current->releases() == 0U);
    reopened.ownership.reset();
    CHECK(current->await_release() == 1U);
}
