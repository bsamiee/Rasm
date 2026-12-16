#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <memory>
#include <thread>

#include "rhino/headless_document.hpp"
#include "rhino/session/display.h"
#include "rhino/session/library.h"

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Refusing a session clears the incoming pointer without consuming the previous owner", "[rhino][session]") {
    ON::Begin();
    const auto product = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::unique_ptr<rhino_session, decltype(&rhino_close)> owner{nullptr, rhino_close};
    REQUIRE(rhino_open(product, std::out_ptr(owner)) == rhino_status_done);
    REQUIRE(owner != nullptr);
    auto* incoming = owner.get();
    SECTION("An anonymous product has no ownership identity") {
        CHECK(rhino_open({}, &incoming) == rhino_status_invalid);
    }
    SECTION("A worker cannot open a host session") {
        auto result = rhino_status_done;
        std::jthread{[&] { result = rhino_open(product, &incoming); }}.join();
        CHECK(result == rhino_status_declined);
    }
    CHECK(incoming == nullptr);
    CHECK(rhino_release(owner.get(), {}) == rhino_status_mismatched);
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
    const auto product = std::bit_cast<rhino_uuid>(ON_CreateId());
    std::unique_ptr<rhino_session, decltype(&rhino_close)> first{nullptr, rhino_close};
    std::unique_ptr<rhino_session, decltype(&rhino_close)> second{nullptr, rhino_close};
    REQUIRE(rhino_open(product, std::out_ptr(first)) == rhino_status_done);
    REQUIRE(rhino_open(product, std::out_ptr(second)) == rhino_status_done);
    const rhino_hold pause{.kind = rhino_hold_kind_history_recording, .data = {.document = ownership.get()}};
    rhino_handle earlier{};
    rhino_handle later{};
    REQUIRE(rhino_hold_add(first.get(), &pause, &earlier) == rhino_status_done);
    REQUIRE(rhino_hold_add(second.get(), &pause, &later) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() == depth + 1);
    CHECK(rhino_release(first.get(), later) == rhino_status_mismatched);
    CHECK(rhino_hold_restore(first.get(), earlier) == rhino_status_mismatched);
    const bool newest = GENERATE(false, true);
    auto& releasing = newest ? second : first;
    auto& remaining = newest ? first : second;
    REQUIRE(rhino_release(releasing.get(), newest ? later : earlier) == rhino_status_done);
    CHECK(history->RecordSettingStackCount() > depth);
    CHECK_FALSE(history->RecordNextCommand());
    remaining.reset();
    CHECK(history->RecordSettingStackCount() == depth);
    CHECK(history->RecordNextCommand() == next);
}

TEST_CASE("A stale or off-thread release cannot retire the replacement display registration", "[rhino][session]") {
    ON::Begin();
    std::array released{0U, 0U};
    std::unique_ptr<rhino_session, decltype(&rhino_close)> owner{nullptr, rhino_close};
    REQUIRE(rhino_open(std::bit_cast<rhino_uuid>(ON_CreateId()), std::out_ptr(owner)) == rhino_status_done);
    rhino_display_list list{};
    list.scale = 1.0;
    rhino_display_callbacks callbacks{
        .on = [](void*, const rhino_display_event*) { return rhino_status_done; }, .released = [](void* context) { ++*static_cast<unsigned*>(context); }, .context = &released.front()
    };
    rhino_handle old{};
    REQUIRE(rhino_display_list_add(owner.get(), &list, callbacks, &old) == rhino_status_done);
    REQUIRE(rhino_release(owner.get(), old) == rhino_status_done);
    callbacks.context = &released.back();
    rhino_handle replacement{};
    REQUIRE(rhino_display_list_add(owner.get(), &list, callbacks, &replacement) == rhino_status_done);
    CHECK(rhino_release(owner.get(), old) == rhino_status_missing);
    auto result = rhino_status_done;
    std::jthread{[&] { result = rhino_release(owner.get(), replacement); }}.join();
    CHECK(result == rhino_status_declined);
    CHECK(released == std::array{1U, 0U});
    owner.reset();
    CHECK(released == std::array{1U, 1U});
}
