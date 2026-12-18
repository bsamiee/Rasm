#include <CoreFoundation/CFRunLoop.h>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <functional>
#include <latch>
#include <memory>
#include <mutex>
#include <ranges>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/values/callbacks.hpp"

namespace rhino::values {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto stop_main_loop() noexcept -> void { CFRunLoopStop(CFRunLoopGetMain()); }

auto keep_main_loop() noexcept -> void {}

// --- [MODELS] --------------------------------------------------------------------------

struct Retirement {
    std::mutex lock;
    std::vector<int> ids;
    std::size_t expected{};
    bool on_main_thread{true};
};

// --- [SERVICES] ------------------------------------------------------------------------

struct Retired : Protected_region::Retire_node {
    std::shared_ptr<Retirement> record;
    int id;

    Retired(std::shared_ptr<Retirement> observed, int identity)
        : record{std::move(observed)}, id{identity} {}

    ~Retired() {
        const std::scoped_lock guard{record->lock};
        record->on_main_thread = record->on_main_thread && CFRunLoopGetCurrent() == CFRunLoopGetMain();
        record->ids.push_back(id);
        std::invoke(record->ids.size() == record->expected ? &stop_main_loop : &keep_main_loop);
    }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Concurrent retirements survive a nested run loop and release every owner once on the main thread", "[rhino][concurrency]") {
    const auto observed = std::make_shared<Retirement>();
    constexpr int producers = 4;
    constexpr int items = 32;
    observed->expected = std::size_t{producers} * items;
    observed->ids.reserve(observed->expected);
    {
        const Protected_region outer;
        {
            const Protected_region inner;
            std::latch start{producers + 1};
            std::array<std::jthread, producers> workers;
            std::ranges::transform(std::views::indices(producers), workers.begin(), [&](int producer) {
                return std::jthread{[&, producer] {
                    start.arrive_and_wait();
                    std::ranges::for_each(std::views::indices(items), [&](int item) {
                        auto shared = std::make_shared<Retired>(observed, producer * items + item);
                        Protected_region::end(shared);
                        Protected_region::end(std::move(shared));
                    });
                }};
            });
            start.arrive_and_wait();
            REQUIRE(Protected_region::prepare().has_value());
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, Boolean{1U});
        CHECK(observed->ids.empty());
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    const auto expected = std::views::indices(producers * items) | std::ranges::to<std::vector>();
    CHECK_THAT(observed->ids, Catch::Matchers::UnorderedRangeEquals(expected));
    CHECK(observed->on_main_thread);
}

TEST_CASE("A throwing main-loop task cannot strand the next posted task", "[rhino][concurrency]") {
    const auto observed = std::make_shared<Retirement>();
    std::jthread worker{[observed] {
        post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(29);
            throw std::runtime_error{"foreign failure"};
        });
        post([observed] {
            const std::scoped_lock guard{observed->lock};
            observed->on_main_thread = observed->on_main_thread && CFRunLoopGetCurrent() == CFRunLoopGetMain();
            observed->ids.push_back(137);
            CFRunLoopStop(CFRunLoopGetMain());
        });
    }};
    worker.join();
    CHECK(observed->ids.empty());
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    CHECK(observed->ids == std::vector{29, 137});
    CHECK(observed->on_main_thread);
}

}
