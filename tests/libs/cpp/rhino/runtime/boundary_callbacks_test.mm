#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFRunLoop.h>
#include <Foundation/NSBundle.h>
#include <Foundation/NSException.h>
#include <Foundation/NSString.h>
#include <Foundation/NSTask.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <array>
#include <cstddef>
#include <expected>
#include <latch>
#include <memory>
#include <mutex>
#include <new>
#include <numeric>
#include <optional>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/runtime/boundary.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using rasm::rhino::boundary;
using rasm::rhino::contain;
using rasm::rhino::Protected_region;
using rasm::rhino::Refusal;
using rasm::rhino::Registration;
using rasm::rhino::void_boundary;
using rasm::test::ExpectedRefusal;

// --- [TYPES] ----------------------------------------------------------------------------

using Failure = void (*)();
using Answer = std::expected<void, Refusal>;
using Value = std::expected<int, Refusal>;

// --- [MODELS] --------------------------------------------------------------------------

struct Callback_state {
    int releases{};
    std::vector<int> events;
    bool alive_in_callback{};
    void (*_Nullable unregister)(void*){};
    void* _Nullable owner{};
};

struct Callbacks {
    void* context;
    rasm_rhino_status (*on)(void*, const int*);
    void (*released)(void*);
};

struct Retirement {
    std::mutex lock;
    std::vector<int> ids;
    bool on_main_thread{true};
};

struct Snapshot : Protected_region::Retire_node {
    int value;
};

struct Retired : Protected_region::Retire_node {
    std::shared_ptr<Retirement> record;
    int id;

    Retired(std::shared_ptr<Retirement> observed, int identity)
        : record{std::move(observed)}, id{identity} {}

    ~Retired() {
        const std::scoped_lock guard{record->lock};
        record->on_main_thread = record->on_main_thread && CFRunLoopGetCurrent() == CFRunLoopGetMain();
        record->ids.push_back(id);
    }
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto callbacks(Callback_state& state) -> Callbacks {
    return {
        .context = &state,
        .on =
            [](void* context, const int* event) {
                auto& observed = *static_cast<Callback_state*>(context);
                observed.events.push_back(*event);
                if (observed.unregister != nullptr) {
                    observed.unregister(observed.owner);
                }
                observed.alive_in_callback = observed.releases == 0;
                return rasm_rhino_status_declined;
            },
        .released = [](void* context) { ++static_cast<Callback_state*>(context)->releases; },
    };
}

auto prepare() -> void { REQUIRE(Protected_region::prepare().has_value()); }

auto drain_one() -> SInt32 { return CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.05, true); }

[[noreturn]] auto allocation_failure() -> void { throw std::bad_alloc{}; }

[[noreturn]] auto standard_failure() -> void { throw std::runtime_error{"foreign failure"}; }

[[noreturn]] auto unknown_failure() -> void { throw 79; }

[[noreturn]] auto objc_failure() -> void { @throw [NSException exceptionWithName:@"TestFailure" reason:@"foreign failure" userInfo:nil]; }

auto isolated_case(NSString* name) -> void {
    @autoreleasepool {
        NSTask* task = [[NSTask alloc] init];
        task.executableURL = NSBundle.mainBundle.executableURL;
        task.arguments = @[ name, @"--warn", @"NoAssertions", @"--warn", @"UnmatchedTestSpec" ];
        NSError* error = nil;
        REQUIRE([task launchAndReturnError:&error]);
        [task waitUntilExit];
        CAPTURE(task.terminationReason, task.terminationStatus);
        CHECK(task.terminationReason == NSTaskTerminationReasonExit);
        CHECK(task.terminationStatus == 0);
    }
}

// --- [TESTS] ----------------------------------------------------------------------------

TEST_CASE("boundary translates foreign failures to precise statuses and clears output before work", "[unit][abi]") {
    const auto [failure, expected] = GENERATE(Catch::Generators::table<Failure, rasm_rhino_status>({
        {allocation_failure, rasm_rhino_status_out_of_memory},
        {standard_failure, rasm_rhino_status_failed},
        {unknown_failure, rasm_rhino_status_failed},
        {objc_failure, rasm_rhino_status_failed},
    }));
    CAPTURE(expected);

    int calls = 0;
    CHECK(boundary([&] -> Answer {
              ++calls;
              failure();
              return {};
          })
          == expected);
    CHECK(calls == 1);

    int output = 529;
    int observed = -17;
    CHECK(boundary(std::optional<int&>{output},
                   [&] -> Value {
                       observed = output;
                       failure();
                       return 31;
                   })
          == expected);
    CHECK(observed == 0);
    CHECK(output == 0);
}

TEST_CASE("boundary initializes writable output before work and writes only successful values", "[unit][abi]") {
    const auto [refusal, expected_status, expected_output] = GENERATE(Catch::Generators::table<std::optional<Refusal>, rasm_rhino_status, int>({
        {Refusal::mismatched, rasm_rhino_status_mismatched, 0},
        {std::nullopt, rasm_rhino_status_done, 137},
    }));
    const auto result = refusal ? Value{std::unexpect, *refusal} : Value{137};
    CAPTURE(result);
    int output = 529;
    int observed = -17;
    CHECK(boundary(std::optional<int&>{output},
                   [&] {
                       observed = output;
                       return result;
                   })
          == expected_status);
    CHECK(observed == 0);
    CHECK(output == expected_output);
}

TEST_CASE("boundary clears a dirty pointer output before returning refusal", "[unit][abi]") {
    int sentinel = 529;
    int* output = &sentinel;
    bool cleared = false;
    const auto status = boundary(std::optional<int*&>{output}, [&] -> std::expected<int*, Refusal> {
        cleared = output == nullptr;
        return std::unexpected{Refusal::missing};
    });
    CHECK(status == rasm_rhino_status_missing);
    CHECK(cleared);
    CHECK(output == nullptr);
}

TEST_CASE("boundary rejects absent output without calling work", "[unit][abi]") {
    bool entered = false;
    const auto status = boundary(std::optional<int&>{}, [&] -> Value {
        entered = true;
        return 137;
    });
    CHECK(status == rasm_rhino_status_invalid);
    CHECK_FALSE(entered);
}

TEST_CASE("contain invokes a callable fallback only after failure and keeps subsequent work usable", "[unit][abi]") {
    const auto failure = GENERATE(static_cast<Failure>(allocation_failure), static_cast<Failure>(standard_failure), static_cast<Failure>(unknown_failure), static_cast<Failure>(objc_failure));
    int calls = 0;
    contain([&] {
        ++calls;
        failure();
    });
    void_boundary([&] {
        ++calls;
        failure();
    });
    CHECK(calls == 2);

    const auto operation = [&] -> int {
        ++calls;
        failure();
        return 137;
    };
    CHECK(contain(-17, operation) == -17);

    int fallback_calls = 0;
    const auto fallback = [&] {
        ++fallback_calls;
        return 29;
    };
    CHECK(contain(fallback, operation) == 29);
    CHECK(calls == 4);
    CHECK(fallback_calls == 1);
    CHECK(contain(-17, [] { return 137; }) == 137);
    CHECK(contain(fallback, [] { return 137; }) == 137);
    CHECK(fallback_calls == 1);
}

TEST_CASE("only accepted registrations release their callback context exactly once", "[unit]") {
    Callback_state state;
    SECTION("refused registration retains external ownership") {
        {
            const Registration registration{callbacks(state)};
        }
        CHECK(state.releases == 0);
    }
    SECTION("accepted registration releases exactly once when destroyed") {
        {
            Registration registration{callbacks(state)};
            registration.adopt();
            CHECK(state.releases == 0);
        }
        CHECK(state.releases == 1);
    }
}

TEST_CASE("callback unregistration keeps the adopted context alive through ask and notify", "[unit]") {
    using Entry = Registration<Callbacks>;
    Callback_state state;
    auto owner = std::make_unique<Entry>(callbacks(state));
    state.owner = &owner;
    state.unregister = [](void* context) { static_cast<std::unique_ptr<Entry>*>(context)->reset(); };
    owner->adopt();

    const auto invoke = GENERATE(+[](Entry& entry) { CHECK_THAT(entry.ask(137), ExpectedRefusal(Refusal::declined)); }, +[](Entry& entry) { entry.notify(137); });
    invoke(*owner);

    CHECK(owner == nullptr);
    CHECK(state.events == std::vector{137});
    CHECK(state.alive_in_callback);
    CHECK(state.releases == 1);
}

TEST_CASE("retirements queued before run-loop preparation wake and drain after preparation", "[unit][concurrency]") { isolated_case(@"retirement before prepare in fresh process"); }

TEST_CASE("retirement before prepare in fresh process", "[.]") {
    const auto observed = std::make_shared<Retirement>();
    std::jthread worker{[observed] { Protected_region::end(std::make_shared<Retired>(observed, 137)); }};
    worker.join();
    CHECK(observed->ids.empty());
    prepare();
    drain_one();
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
}

TEST_CASE("concurrent preparation and worker retirement cannot lose a wake", "[unit][concurrency]") { isolated_case(@"concurrent preparation in fresh process"); }

TEST_CASE("concurrent preparation in fresh process", "[.]") {
    const auto observed = std::make_shared<Retirement>();
    std::latch start{2};
    std::jthread worker{[&] {
        start.arrive_and_wait();
        Protected_region::end(std::make_shared<Retired>(observed, 137));
    }};
    start.arrive_and_wait();
    prepare();
    worker.join();
    CHECK(observed->ids.empty());
    drain_one();
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
}

TEST_CASE("nested protected regions defer queued retirements until the outer region exits", "[unit][concurrency]") {
    prepare();
    const auto observed = std::make_shared<Retirement>();
    {
        const Protected_region outer;
        Protected_region::end(std::make_shared<Retired>(observed, 137));
        {
            const Protected_region inner;
            Protected_region::end(std::make_shared<Retired>(observed, 29));
        }
        Protected_region::end(std::make_shared<Retired>(observed, 53));
        CHECK(observed->ids.empty());
    }
    drain_one();
    CHECK_THAT(observed->ids, UnorderedRangeEquals(std::array{137, 29, 53}));
    CHECK(observed->on_main_thread);
}

TEST_CASE("worker publications during a protected main frame drain after that frame exits", "[unit][concurrency]") {
    prepare();
    const auto observed = std::make_shared<Retirement>();
    {
        const Protected_region outer;
        std::jthread worker{[observed] {
            const Protected_region region;
            Protected_region::end(std::make_shared<Retired>(observed, 43));
        }};
        worker.join();
        CHECK(observed->ids.empty());
        CHECK(drain_one() == kCFRunLoopRunHandledSource);
        CHECK(observed->ids.empty());
    }
    drain_one();
    CHECK(observed->ids == std::vector{43});
    CHECK(observed->on_main_thread);
}

TEST_CASE("concurrent worker publications conserve every distinct retirement exactly once", "[unit][concurrency]") {
    prepare();
    constexpr std::size_t producers = 4;
    constexpr int items = 64;
    const auto observed = std::make_shared<Retirement>();
    std::latch start{static_cast<std::ptrdiff_t>(producers)};
    std::array<std::jthread, producers> workers;
    for (std::size_t producer = 0; producer < producers; ++producer) {
        workers[producer] = std::jthread{[&, producer] {
            const Protected_region region;
            start.arrive_and_wait();
            for (int item = 0; item < items; ++item) {
                Protected_region::end(std::make_shared<Retired>(observed, static_cast<int>(producer) * items + item));
            }
        }};
    }
    for (auto& worker : workers) {
        worker.join();
    }

    CHECK(observed->ids.empty());
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    std::vector<int> expected(producers * static_cast<std::size_t>(items));
    std::iota(expected.begin(), expected.end(), 0);
    CHECK_THAT(observed->ids, UnorderedRangeEquals(expected));
    CHECK(observed->on_main_thread);
}

TEST_CASE("a main-thread owner outside a protected region retires immediately", "[unit]") {
    const auto observed = std::make_shared<Retirement>();
    Protected_region::end(std::make_shared<Retired>(observed, 137));
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
}

TEST_CASE("posted work runs on the main loop in order even when an earlier task throws", "[unit][concurrency]") {
    const auto observed = std::make_shared<Retirement>();
    std::jthread worker{[observed] {
        rasm::rhino::post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(29);
            standard_failure();
        });
        rasm::rhino::post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = observed->on_main_thread && CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(137);
            CFRunLoopStop(CFRunLoopGetMain());
        });
    }};
    worker.join();
    CHECK(observed->ids.empty());
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 1.0, false);
    CHECK(observed->ids == std::vector{29, 137});
    CHECK(observed->on_main_thread);
}

TEST_CASE("retiring two owners of the same queued object releases it once and does not lose other retirements", "[unit][concurrency]") {
    prepare();
    const auto observed = std::make_shared<Retirement>();
    auto shared = std::make_shared<Retired>(observed, 137);
    {
        const Protected_region region;
        Protected_region::end(shared);
        Protected_region::end(std::make_shared<Retired>(observed, 29));
        Protected_region::end(std::move(shared));
        CHECK(observed->ids.empty());
    }
    drain_one();
    CHECK_THAT(observed->ids, UnorderedRangeEquals(std::array{137, 29}));
    CHECK(observed->on_main_thread);
}

TEST_CASE("concurrent retirements of shared owners still release each object once on the main loop", "[unit][concurrency]") {
    prepare();
    constexpr std::size_t producers = 4;
    constexpr int items = 32;
    const auto observed = std::make_shared<Retirement>();
    std::vector<std::shared_ptr<Retired>> owners;
    for (int item = 0; item < items; ++item) {
        owners.push_back(std::make_shared<Retired>(observed, item));
    }

    std::latch start{static_cast<std::ptrdiff_t>(producers + 1U)};
    std::array<std::jthread, producers> workers;
    for (auto& worker : workers) {
        worker = std::jthread{[owners, &start] mutable {
            start.arrive_and_wait();
            for (auto& owner : owners) {
                Protected_region::end(std::move(owner));
            }
        }};
    }
    owners.clear();
    start.arrive_and_wait();
    drain_one();
    for (auto& worker : workers) {
        worker.join();
    }
    drain_one();

    std::vector<int> expected(static_cast<std::size_t>(items));
    std::iota(expected.begin(), expected.end(), 0);
    CHECK_THAT(observed->ids, UnorderedRangeEquals(expected));
    CHECK(observed->on_main_thread);
}

TEST_CASE("copying or assigning a value snapshot never transfers its retirement state", "[unit][concurrency]") {
    prepare();
    auto original = std::make_shared<Snapshot>(Snapshot{.value = 137});
    const std::weak_ptr<const Snapshot> original_lifetime = original;
    std::weak_ptr<const Snapshot> copied_lifetime;
    std::weak_ptr<const Snapshot> moved_lifetime;
    {
        const Protected_region region;
        Protected_region::end(original);

        auto copied = std::make_shared<Snapshot>(*original);
        copied_lifetime = copied;
        Protected_region::end(std::move(copied));

        auto moved = std::make_shared<Snapshot>(Snapshot{.value = 29});
        moved_lifetime = moved;
        Protected_region::end(std::move(moved));

        *original = Snapshot{.value = 53};
        original.reset();
        CHECK_FALSE(original_lifetime.expired());
        CHECK_FALSE(copied_lifetime.expired());
        CHECK_FALSE(moved_lifetime.expired());
    }
    drain_one();
    CHECK(original_lifetime.expired());
    CHECK(copied_lifetime.expired());
    CHECK(moved_lifetime.expired());
}

TEST_CASE("a still-live owner can retire its object again after an earlier retirement drains", "[unit][concurrency]") {
    prepare();
    const auto observed = std::make_shared<Retirement>();
    auto shared = std::make_shared<Retired>(observed, 137);
    const std::weak_ptr<const Retired> weak = shared;
    {
        const Protected_region region;
        Protected_region::end(shared);
    }
    drain_one();
    CHECK(observed->ids.empty());
    CHECK_FALSE(weak.expired());

    std::jthread worker{[held = std::move(shared)] mutable { Protected_region::end(std::move(held)); }};
    worker.join();
    CHECK(observed->ids.empty());
    CHECK_FALSE(weak.expired());
    drain_one();
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
    CHECK(weak.expired());
}

}
