#include <CoreFoundation/CFRunLoop.h>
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

#include "rhino/threads.hpp"

namespace rhino::values {

// --- [FIXTURES] ------------------------------------------------------------------------

namespace {

class Deliveries {
public:
    explicit Deliveries(std::size_t count)
        : expected_{count} {
        ids_.reserve(count);
    }

    auto record(int id) -> void {
        const bool complete = lock_.run([&] {
            on_main_thread_ = on_main_thread_ && pthread_main_np() != 0;
            ids_.push_back(id);
            return ids_.size() == expected_;
        });
        std::ranges::for_each(complete ? std::optional{CFRunLoopGetMain()} : std::nullopt, &CFRunLoopStop);
    }

    auto seen() const -> std::pair<std::vector<int>, bool> {
        return lock_.run([this] { return std::pair{ids_, on_main_thread_}; });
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
            std::latch start{producers};
            std::array<std::jthread, producers> workers;
            std::ranges::transform(std::views::indices(producers), workers.begin(), [&](int producer) {
                return std::jthread{[&start, observed, producer] {
                    start.arrive_and_wait();
                    std::ranges::for_each(std::views::indices(items), [&](int item) {
                        auto retired = std::make_shared<Retired>(observed, producer * items + item);
                        Protected_region::retire(retired);
                        Protected_region::retire(std::move(retired));
                    });
                }};
            });
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.0, Boolean{1U});
        CHECK(observed->seen().first.empty());
    }
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    const auto [ids, on_main_thread] = observed->seen();
    CHECK_THAT(ids, Catch::Matchers::UnorderedRangeEquals(expected));
    CHECK(on_main_thread);
}

TEST_CASE("A task that throws on the main loop leaves the next one to run", "[rhino][concurrency]") {
    const auto observed = std::make_shared<Deliveries>(2UZ);
    post([observed] {
        observed->record(29);
        throw std::runtime_error{"foreign failure"};
    });
    post([observed] { observed->record(137); });
    CFRunLoopRunInMode(kCFRunLoopDefaultMode, 5.0, Boolean{0U});
    CHECK(observed->seen() == std::pair{std::vector{29, 137}, true});
}

}
