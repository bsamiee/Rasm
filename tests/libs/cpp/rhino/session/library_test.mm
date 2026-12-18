#include <CoreFoundation/CFRunLoop.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <memory>

#include "rhino/headless_document.hpp"
#include "rhino/library_session.hpp"
#include "rhino/session/display.h"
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
        CHECK(test::off_main_thread([&] { return rhino_open(library.product, &incoming); }) == rhino_status_declined);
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
    struct Receipt {
        unsigned count{};
        bool awaiting{};
    };
    const auto older = std::make_shared<Receipt>();
    const auto newer = std::make_shared<Receipt>();
    test::Library_session library;
    REQUIRE(library.opened == rhino_status_done);
    rhino_display_list list{};
    list.scale = 1.0;
    const auto register_list = [&](const std::shared_ptr<Receipt>& receipt) {
        auto retained = std::make_unique<std::shared_ptr<Receipt>>(receipt);
        const rhino_display_callbacks callbacks{
            .on = [](void*, const rhino_display_event*) static { return rhino_status_done; },
            .released = [](void* context) static {
                const std::unique_ptr<std::shared_ptr<Receipt>> owner{static_cast<std::shared_ptr<Receipt>*>(context)};
                auto& received = **owner;
                ++received.count;
                if (received.awaiting) {
                    CFRunLoopStop(CFRunLoopGetMain());
                }
            },
            .context = retained.get()
        };
        rhino_handle handle{};
        REQUIRE(rhino_display_list_add(library.ownership.get(), &list, callbacks, &handle) == rhino_status_done);
        static_cast<void>(retained.release());
        return handle;
    };
    const auto await_release = [](Receipt& receipt) static {
        if (receipt.count == 0U) {
            receipt.awaiting = true;
            CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, false);
            receipt.awaiting = false;
        }
    };
    const auto old = register_list(older);
    REQUIRE(rhino_release(library.ownership.get(), old) == rhino_status_done);
    const auto replacement = register_list(newer);
    CHECK(rhino_release(library.ownership.get(), old) == rhino_status_missing);
    CHECK(test::off_main_thread([&] { return rhino_release(library.ownership.get(), replacement); }) == rhino_status_declined);
    await_release(*older);
    CHECK(std::array{older->count, newer->count} == std::array{1U, 0U});
    library.ownership.reset();
    await_release(*newer);
    CHECK(newer->count == 1U);
}

TEST_CASE("Reopening a product leaves its closed session and registrations retired", "[rhino][session]") {
    ON::Begin();
    std::array released{0U, 0U};
    test::Library_session first;
    REQUIRE(first.opened == rhino_status_done);
    auto* const closed = first.ownership.get();
    rhino_display_list list{};
    list.scale = 1.0;
    rhino_display_callbacks callbacks{
        .on = [](void*, const rhino_display_event*) static { return rhino_status_done; },
        .released = [](void* context) static { ++*static_cast<unsigned*>(context); },
        .context = &released.front()
    };
    rhino_handle retired{};
    REQUIRE(rhino_display_list_add(closed, &list, callbacks, &retired) == rhino_status_done);
    first.ownership.reset();
    CHECK(released == std::array{1U, 0U});

    test::Library_session reopened{.product = first.product};
    REQUIRE(reopened.opened == rhino_status_done);
    callbacks.context = &released.back();
    rhino_handle current{};
    REQUIRE(rhino_display_list_add(reopened.ownership.get(), &list, callbacks, &current) == rhino_status_done);
    CHECK(rhino_release(closed, current) == rhino_status_missing);
    CHECK(rhino_release(reopened.ownership.get(), retired) == rhino_status_mismatched);
    rhino_close(closed);
    CHECK(released == std::array{1U, 0U});
    reopened.ownership.reset();
    CHECK(released == std::array{1U, 1U});
}
