#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <algorithm>
#include <array>
#include <ranges>
#include <utility>

#include "rhino/document/history.h"
#include "rhino/document/snapshots.h"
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
    std::array<rhino_handle, 2> holds{};
    std::ranges::for_each(std::views::zip(owners, holds), [this](auto&& pair) {
        auto& [owner, hold] = pair;
        REQUIRE(owner.opened == rhino_status_done);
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

TEST_CASE("A registration ends once, by its own release or with its session, and no stale handle or closed session reaches a later one", "[rhino][session]") {
    ON::Begin();
    test::Library_session first;
    const auto released = register_list(first);
    REQUIRE(rhino_session_release(first.ownership.get(), released.handle()) == rhino_status_done);
    const auto held = register_list(first);
    CHECK(rhino_session_release(first.ownership.get(), released.handle()) == rhino_status_missing);
    CHECK(test::off_main_thread(rhino_session_release, first.ownership.get(), held.handle()) == rhino_status_declined);
    CHECK(released.await_release() == 1U);
    CHECK(held.releases() == 0U);
    auto* const closed = first.ownership.get();
    first.ownership.reset();
    CHECK(held.await_release() == 1U);

    const test::Library_session reopened{.product = first.product};
    const auto current = register_list(reopened);
    CHECK(rhino_session_release(closed, current.handle()) == rhino_status_missing);
    CHECK(rhino_session_release(reopened.ownership.get(), held.handle()) == rhino_status_mismatched);
    rhino_session_close(closed);
    CHECK(current.releases() == 0U);
}
