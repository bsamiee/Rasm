#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <CoreFoundation/CFRunLoop.h>
#include <Foundation/NSArray.h>
#include <Foundation/NSException.h>
#include <Foundation/NSString.h>
#include <Foundation/NSValue.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <exception>
#include <expected>
#include <latch>
#include <memory>
#include <mutex>
#include <new>
#include <optional>
#include <ranges>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#include "catch2/matchers.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"

namespace {

using Catch::Matchers::UnorderedRangeEquals;
using rasm::test::expected_refusal;
using rasm::test::expected_value;
using rhino::values::boundary;
using rhino::values::contain;
using rhino::values::Protected_region;
using rhino::values::Registration;
using rhino::values::Rhino_error;

// --- [MODELS] --------------------------------------------------------------------------

struct Outcome {
    auto (*work)() -> std::expected<int, Rhino_error>;
    rasm_rhino_status status;
    int output;
    std::expected<int, Rhino_error> contained;
    int fallbacks;
};

struct Callbacks {
    void* context;
    rasm_rhino_status (*on)(void*, const int*);
    void (*released)(void*);
};

struct Callback_state {
    std::vector<int> events;
    std::optional<std::unique_ptr<Registration<Callbacks>>&> owner;
    int releases{};
    bool alive_in_callback{};
};

struct Retirement {
    std::mutex lock;
    std::vector<int> ids;
    bool on_main_thread{true};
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

auto held() -> std::expected<int, Rhino_error> { return 137; }

auto refused() -> std::expected<int, Rhino_error> { return std::unexpected{Rhino_error::mismatched}; }

[[noreturn]] auto allocation_failure() -> std::expected<int, Rhino_error> { std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{})); }

[[noreturn]] auto standard_failure() -> std::expected<int, Rhino_error> { std::rethrow_exception(std::make_exception_ptr(std::runtime_error{"foreign failure"})); }

[[noreturn]] auto unknown_failure() -> std::expected<int, Rhino_error> { std::rethrow_exception(std::make_exception_ptr(79)); }

auto objc_failure() -> std::expected<int, Rhino_error> { return [[NSArray<NSNumber*> array] objectAtIndex:1].intValue; }

auto callbacks(Callback_state& state) -> Callbacks {
    return {
        .context = &state,
        .on =
            [](void* context, const int* event) {
                auto& observed = *static_cast<Callback_state*>(context);
                observed.events.push_back(*event);
                std::ranges::for_each(observed.owner, [](auto& owner) { owner.reset(); });
                observed.alive_in_callback = observed.releases == 0;
                return rasm_rhino_status_declined;
            },
        .released = [](void* context) { ++static_cast<Callback_state*>(context)->releases; }
    };
}

auto prepare() -> void { REQUIRE(Protected_region::prepare().has_value()); }

auto drain_one() -> SInt32 { return CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, Boolean{1U}); }

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::array outcomes{
    Outcome{.work = held, .status = rasm_rhino_status_done, .output = 137, .contained = 137, .fallbacks = 0},
    Outcome{.work = refused, .status = rasm_rhino_status_mismatched, .output = 0, .contained = std::unexpected{Rhino_error::mismatched}, .fallbacks = 0},
    Outcome{.work = allocation_failure, .status = rasm_rhino_status_out_of_memory, .output = 0, .contained = 29, .fallbacks = 1},
    Outcome{.work = standard_failure, .status = rasm_rhino_status_failed, .output = 0, .contained = 29, .fallbacks = 1},
    Outcome{.work = unknown_failure, .status = rasm_rhino_status_failed, .output = 0, .contained = 29, .fallbacks = 1},
    Outcome{.work = objc_failure, .status = rasm_rhino_status_failed, .output = 0, .contained = 29, .fallbacks = 1}
};

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("boundary clears output before work, writes only a held value, and maps each foreign failure to its status", "[unit][abi]") {
    const auto row = GENERATE(from_range(outcomes));
    CAPTURE(row.status);
    int output = 529;
    int seen = -17;
    CHECK(boundary(std::optional<int&>{output}, [&] {
        seen = output;
        return row.work();
    }) == row.status);
    CHECK(seen == 0);
    CHECK(output == row.output);
}

TEST_CASE("boundary refuses an absent output or lent argument as invalid without running work", "[unit][abi]") {
    bool entered = false;
    CHECK(boundary(std::optional<int&>{}, [&entered] -> std::expected<int, Rhino_error> {
        entered = true;
        return 137;
    }) == rasm_rhino_status_invalid);
    CHECK(boundary(
              [&entered](int&) -> std::expected<void, Rhino_error> {
                  entered = true;
                  return {};
              },
              std::optional<int&>{})
          == rasm_rhino_status_invalid);
    CHECK_FALSE(entered);
}

TEST_CASE("contain substitutes a value or callable fallback only when work throws", "[unit][abi]") {
    const auto row = GENERATE(from_range(outcomes));
    CAPTURE(row.status);
    int fallbacks = 0;
    CHECK_THAT(contain(29, row.work), expected_value(row.contained));
    CHECK_THAT(contain(
                   [&fallbacks] {
                       ++fallbacks;
                       return 29;
                   },
                   row.work),
        expected_value(row.contained));
    CHECK(fallbacks == row.fallbacks);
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

TEST_CASE("unregistering inside a callback keeps the adopted context alive until ask returns", "[unit]") {
    Callback_state state;
    auto owner = std::make_unique<Registration<Callbacks>>(callbacks(state));
    state.owner = owner;
    owner->adopt();

    CHECK_THAT(owner->ask(137), expected_refusal(Rhino_error::declined));

    CHECK(owner == nullptr);
    CHECK(state.events == std::vector{137});
    CHECK(state.alive_in_callback);
    CHECK(state.releases == 1);
}

TEST_CASE("retirements queued before run-loop preparation wake and drain after preparation", "[unit][concurrency]") {
    const auto observed = std::make_shared<Retirement>();
    std::jthread worker{[observed] { Protected_region::end(std::make_shared<Retired>(observed, 137)); }};
    worker.join();
    CHECK(observed->ids.empty());
    prepare();
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
}

TEST_CASE("concurrent preparation and worker retirement cannot lose a wake", "[unit][concurrency]") {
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
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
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
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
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
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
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
    std::ranges::transform(std::views::indices(producers), workers.begin(), [&](std::size_t producer) {
        return std::jthread{[&, producer] {
            const Protected_region region;
            start.arrive_and_wait();
            std::ranges::for_each(std::views::indices(items), [&](int item) { Protected_region::end(std::make_shared<Retired>(observed, (static_cast<int>(producer) * items) + item)); });
        }};
    });
    std::ranges::for_each(workers, &std::jthread::join);

    CHECK(observed->ids.empty());
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    const auto expected = std::views::indices(static_cast<int>(producers) * items) | std::ranges::to<std::vector>();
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
        rhino::values::post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(29);
            std::rethrow_exception(std::make_exception_ptr(std::runtime_error{"foreign failure"}));
        });
        rhino::values::post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = observed->on_main_thread && CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(137);
        });
    }};
    worker.join();
    CHECK(observed->ids.empty());
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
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
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    CHECK_THAT(observed->ids, UnorderedRangeEquals(std::array{137, 29}));
    CHECK(observed->on_main_thread);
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
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    CHECK(observed->ids.empty());
    CHECK_FALSE(weak.expired());

    std::jthread worker{[](std::shared_ptr<Retired> held) { Protected_region::end(std::move(held)); }, std::move(shared)};
    worker.join();
    CHECK(observed->ids.empty());
    CHECK_FALSE(weak.expired());
    CHECK(drain_one() == kCFRunLoopRunHandledSource);
    CHECK(observed->ids == std::vector{137});
    CHECK(observed->on_main_thread);
    CHECK(weak.expired());
}

}
