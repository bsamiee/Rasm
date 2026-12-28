#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <utility>

#include "rhino/document/documents.h"
#include "rhino/document/history.h"
#include "rhino/errors.h"
#include "rhino/identities.h"
#include "rhino/session.h"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino_host/headless_document.hpp"
#include "rhino_host/library_session.hpp"

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

auto register_list(const test::Library_session& library) -> test::Display_list_registration {
    REQUIRE(library.opened == rhino_status_done);
    auto added =
        test::Display_list_registration::add(library.ownership, {.pools = {}, .scale = 1.0, .singular = {}, .plural = {}, .frame = {}, .presence = rhino_presence_flags_none, .alternate = 0U});
    REQUIRE(added.has_value());
    return *std::move(added);
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Refusing a session clears the incoming pointer without consuming the previous owner", "[rhino][session]") {
    ON::Begin();
    const test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    REQUIRE(library.ownership != nullptr);
    auto* incoming = library.ownership.get();
    SECTION("An anonymous product has no ownership identity") { CHECK(rhino_session_open({}, &incoming) == rhino_status_invalid); }
    SECTION("A worker cannot open a host session") { CHECK(test::off_main_thread(rhino_session_open, library.product, &incoming) == rhino_status_declined); }
    CHECK(incoming == nullptr);
    CHECK(rhino_session_release(library.ownership.get(), {}) == rhino_status_mismatched);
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
    std::array owners{test::Library_session{.product = product}, test::Library_session{.product = product}};
    REQUIRE(std::ranges::all_of(owners, [](const auto& owner) static { return owner.opened == rhino_status_done; }));
    std::array<rhino_handle, 2> holds{};
    std::ranges::for_each(std::views::zip(owners, holds), [this](auto&& pair) {
        auto& [owner, hold] = pair;
        REQUIRE(rhino_history_recording_pause(owner.ownership.get(), serial(), &hold) == rhino_status_done);
    });
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK(rhino_session_release(owners[0].ownership.get(), holds[1]) == rhino_status_mismatched);
    CHECK(rhino_snapshot_temporary_restore(owners[0].ownership.get(), holds[0]) == rhino_status_mismatched);
    const auto leaving = GENERATE(0UZ, 1UZ);
    REQUIRE(rhino_session_release(owners[leaving].ownership.get(), holds[leaving]) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK_FALSE(history->RecordNextCommand());
    owners[1UZ - leaving].ownership.reset();
    CHECK(history->RecordSettingStackCount() == depth);
    CHECK(history->RecordNextCommand() == next);
}

TEST_CASE("A stale or off-thread release cannot retire the replacement display registration", "[rhino][session]") {
    ON::Begin();
    test::Library_session library;
    const auto old = register_list(library);
    REQUIRE(rhino_session_release(library.ownership.get(), old.handle()) == rhino_status_done);
    const auto replacement = register_list(library);
    CHECK(rhino_session_release(library.ownership.get(), old.handle()) == rhino_status_missing);
    CHECK(test::off_main_thread(rhino_session_release, library.ownership.get(), replacement.handle()) == rhino_status_declined);
    CHECK(old.await_release() == 1U);
    CHECK(replacement.releases() == 0U);
    library.ownership.reset();
    CHECK(replacement.await_release() == 1U);
}

TEST_CASE("Reopening a product leaves its closed session and registrations retired", "[rhino][session]") {
    ON::Begin();
    test::Library_session first;
    const auto retired = register_list(first);
    auto* const closed = first.ownership.get();
    first.ownership.reset();
    CHECK(retired.await_release() == 1U);

    test::Library_session reopened{.product = first.product};
    const auto current = register_list(reopened);
    CHECK(rhino_session_release(closed, current.handle()) == rhino_status_missing);
    CHECK(rhino_session_release(reopened.ownership.get(), retired.handle()) == rhino_status_mismatched);
    rhino_session_close(closed);
    CHECK(current.releases() == 0U);
    reopened.ownership.reset();
    CHECK(current.await_release() == 1U);
}
