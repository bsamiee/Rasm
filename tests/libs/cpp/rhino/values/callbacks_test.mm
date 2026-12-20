#include <CoreFoundation/CFRunLoop.h>
#include <boost/scope/scope_exit.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <pthread.h>

#include <algorithm>
#include <array>
#include <cstddef>
#include <latch>
#include <memory>
#include <optional>
#include <ranges>
#include <stdexcept>
#include <thread>
#include <utility>
#include <vector>

#include "rhino/values/callbacks.hpp"

namespace rhino::values {

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

class Deliveries {
public:
    explicit Deliveries(std::size_t count)
        : expected_{count} {
        ids_.reserve(count);
    }

    auto record(int id) -> void {
        lock_.run([&] {
            on_main_thread_ = on_main_thread_ && pthread_main_np() != 0;
            ids_.push_back(id);
        });
    }

    auto empty() const -> bool {
        return lock_.run([this] { return ids_.empty(); });
    }

    auto await(const auto& matcher) const -> void {
        auto* const loop = CFRunLoopGetMain();
        auto* const observer = CFRunLoopObserverCreateWithHandler(kCFAllocatorDefault, kCFRunLoopBeforeSources | kCFRunLoopBeforeWaiting, Boolean{1U}, 0, ^(CFRunLoopObserverRef, CFRunLoopActivity) {
            const auto complete = lock_.run([this, loop] { return ids_.size() >= expected_ ? std::optional{loop} : std::nullopt; });
            std::ranges::for_each(complete, &CFRunLoopStop);
        });
        REQUIRE(observer != nullptr);
        const auto cleanup = boost::scope::make_scope_exit([observer] noexcept {
            CFRunLoopObserverInvalidate(observer);
            CFRelease(observer);
        });
        CFRunLoopAddObserver(loop, observer, kCFRunLoopDefaultMode);
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
        const auto [ids, on_main] = lock_.run([this] { return std::pair{ids_, on_main_thread_}; });
        CHECK_THAT(ids, matcher);
        CHECK(on_main);
    }

private:
    std::size_t expected_;
    std::vector<int> ids_;
    Unfair_lock lock_;
    bool on_main_thread_{true};
};

struct Retired : Protected_region::Retire_node {
    std::shared_ptr<Deliveries> observed;
    int id;

    Retired(std::shared_ptr<Deliveries> deliveries, int identity)
        : observed{std::move(deliveries)}, id{identity} {}

    ~Retired() { observed->record(id); }
};

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("Concurrent retirements survive a nested run loop and release every owner once on the main thread", "[rhino][concurrency]") {
    constexpr int producers = 4;
    constexpr int items = 32;
    constexpr auto expected = std::views::indices(producers * items);
    const auto observed = std::make_shared<Deliveries>(expected.size());
    {
        const Protected_region outer;
        {
            const Protected_region inner;
            REQUIRE(Protected_region::prepare().has_value());
            std::latch start{1};
            std::array<std::jthread, producers> workers;
            const auto ready = boost::scope::make_scope_exit([&start] noexcept { start.count_down(); });
            std::ranges::transform(std::views::indices(producers), workers.begin(), [&](int producer) {
                return std::jthread{[&start, observed, producer] {
                    start.wait();
                    std::ranges::for_each(std::views::indices(items), [&](int item) {
                        auto retired = std::make_shared<Retired>(observed, producer * items + item);
                        Protected_region::end(retired);
                        Protected_region::end(std::move(retired));
                    });
                }};
            });
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, Boolean{1U});
        CHECK(observed->empty());
    }
    observed->await(Catch::Matchers::UnorderedRangeEquals(expected));
}

TEST_CASE("A throwing main-loop task cannot strand the next posted task", "[rhino][concurrency]") {
    constexpr std::array expected{29, 137};
    const auto [first, second] = expected;
    const auto observed = std::make_shared<Deliveries>(expected.size());
    std::jthread worker{[observed, first, second] {
        post([observed, first] {
            observed->record(first);
            throw std::runtime_error{"foreign failure"};
        });
        post([observed, second] { observed->record(second); });
    }};
    worker.join();
    CHECK(observed->empty());
    observed->await(Catch::Matchers::RangeEquals(expected));
}

}
