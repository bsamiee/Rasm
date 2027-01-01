#include <algorithm>
#include <array>
#include <ranges>

#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include "rhino/document/documents.h"
#include "rhino/document/history.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino_host/headless_document.hxx"
#include "rhino_host/library_session.hxx"

#include "sessions.hxx"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Refusing a session clears the incoming pointer without consuming the previous owner", "[rhino][session]") {
    const auto product = test::new_uuid();
    const auto session = test::session(product);
    REQUIRE(session != nullptr);
    auto* incoming = session.get();
    SECTION("An anonymous product has no ownership identity") { CHECK(rhino_session_open({}, &incoming) == rhino_status_invalid); }
    SECTION("A worker cannot open a host session") { CHECK(test::off_main_thread(rhino_session_open, product, &incoming) == rhino_status_declined); }
    CHECK(incoming == nullptr);
    CHECK(rhino_session_release(session.get(), {}) == rhino_status_mismatched);
}

TEST_CASE_METHOD(test::Headless_document, "Overlapping history pauses restore the pending command only when the last owner leaves", test::Headless_document::tags) {
    REQUIRE(ready());
    auto* const history = RhinoHistoryManager(&*document());
    REQUIRE(history != nullptr);
    const auto depth = history->RecordSettingStackCount();
    const auto restore = boost::scope::make_scope_exit([history, pending = history->RecordNextCommand()] noexcept { history->SetRecordNextCommand(pending); });
    const bool next = GENERATE(false, true);
    history->SetRecordNextCommand(next);
    const auto product = test::new_uuid();
    std::array owners{test::session(product), test::session(product)};
    std::array<rhino_handle, 2> holds{};
    std::ranges::for_each(std::views::zip(owners, holds), [this](auto&& pair) {
        auto& [owner, hold] = pair;
        REQUIRE(rhino_history_recording_pause(owner.get(), serial(), &hold) == rhino_status_done);
    });
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK(rhino_session_release(owners[0].get(), holds[1]) == rhino_status_mismatched);
    CHECK(rhino_snapshot_temporary_restore(owners[0].get(), holds[0]) == rhino_status_mismatched);
    const auto leaving = GENERATE(0UZ, 1UZ);
    REQUIRE(rhino_session_release(owners[leaving].get(), holds[leaving]) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK_FALSE(history->RecordNextCommand());
    owners[1UZ - leaving].reset();
    CHECK(history->RecordSettingStackCount() == depth);
    CHECK(history->RecordNextCommand() == next);
}

TEST_CASE("A stale or off-thread release cannot retire the replacement display registration", "[rhino][session]") {
    auto session = test::session();
    const auto old = test::register_list(session);
    REQUIRE(rhino_session_release(session.get(), old.handle()) == rhino_status_done);
    const auto replacement = test::register_list(session);
    CHECK(rhino_session_release(session.get(), old.handle()) == rhino_status_missing);
    CHECK(test::off_main_thread(rhino_session_release, session.get(), replacement.handle()) == rhino_status_declined);
    CHECK(old.await_release() == 1U);
    CHECK(replacement.releases() == 0U);
    session.reset();
    CHECK(replacement.await_release() == 1U);
}

TEST_CASE("Reopening a product leaves its closed session and registrations retired", "[rhino][session]") {
    const auto product = test::new_uuid();
    auto first = test::session(product);
    const auto retired = test::register_list(first);
    auto* const closed = first.get();
    SECTION("Closing on the main thread finishes before the product reopens") {
        first.reset();
        CHECK(retired.await_release() == 1U);
    }
    SECTION("A worker invalidates the session before its registrations return to the main thread") {
        test::off_main_thread([&first] { first.reset(); });
        CHECK(retired.releases() == 0U);
        CHECK(rhino_session_release(closed, retired.handle()) == rhino_status_missing);
    }

    auto reopened = test::session(product);
    const auto current = test::register_list(reopened);
    CHECK(rhino_session_release(closed, current.handle()) == rhino_status_missing);
    CHECK(rhino_session_release(reopened.get(), retired.handle()) == rhino_status_mismatched);
    rhino_session_close(closed);
    CHECK(retired.await_release() == 1U);
    CHECK(current.releases() == 0U);
    reopened.reset();
    CHECK(current.await_release() == 1U);
}
