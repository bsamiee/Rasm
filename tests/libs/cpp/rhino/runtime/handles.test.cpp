#include "rhino/runtime/handles.hpp"

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_adapters.hpp>
#include <catch2/generators/catch_generators_random.hpp>

#include <algorithm>
#include <array>
#include <atomic>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <latch>
#include <memory>
#include <optional>
#include <ranges>
#include <stdexcept>
#include <string>
#include <thread>
#include <utility>
#include <vector>

#include "model.hpp"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

namespace {

using rasm::rhino::Pool;
using rasm::rhino::Refusal;
using rasm::rhino::Registration;

// --- [MODELS] --------------------------------------------------------------------------

struct Event {
    int value;
};

struct Ledger;

struct Callbacks {
    void* context;
    RasmRhinoStatus (*on)(void* context, const Event* event);
    void (*released)(void* context);
};

struct Owner {
    Pool<Registration<Callbacks>> registrations;
};

struct Ledger {
    RasmRhinoStatus answer = RasmRhinoStatusDone;
    std::atomic<int> released{0};
    std::atomic<int> released_during_call{-1};
    std::vector<int> seen;
    std::shared_ptr<Owner> owner;
    RasmRhinoHandle removed{};
    std::latch* started = nullptr;
    std::latch* resumed = nullptr;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CALLBACKS]

auto answered(Ledger& ledger, const Event& event) -> RasmRhinoStatus {
    ledger.seen.push_back(event.value);
    if (ledger.owner != nullptr) {
        ledger.owner->registrations.release(ledger.removed);
        ledger.released_during_call = ledger.released.load();
    }
    if (ledger.started != nullptr) {
        ledger.started->count_down();
        ledger.resumed->wait();
        ledger.released_during_call = ledger.released.load();
    }
    return ledger.answer;
}

auto callbacks_of(Ledger& ledger) -> Callbacks {
    return {
        .context = &ledger,
        .on = [](void* context, const Event* event) -> RasmRhinoStatus { return answered(*static_cast<Ledger*>(context), *event); },
        .released = [](void* context) -> void { static_cast<Ledger*>(context)->released += 1; },
    };
}

auto read(const Owner& owner, RasmRhinoHandle handle) -> std::optional<Registration<Callbacks>> { return rasm::rhino::registration_of(owner.registrations, handle, std::identity{}); }

auto fields(RasmRhinoHandle handle) -> std::array<std::uint32_t, 2> { return {handle.index, handle.generation}; }

auto registered(Owner& owner, Ledger& ledger) -> RasmRhinoHandle {
    const std::expected<RasmRhinoHandle, Refusal> added = owner.registrations.add([&ledger](RasmRhinoHandle) { return Registration{callbacks_of(ledger)}; });
    REQUIRE(added.has_value());
    return *added;
}

// --- [POOL]

TEST_CASE("Pool stores the value its factory makes under the handle the factory receives, the first at generation 1", "[pool]") {
    Pool<int> pool;
    std::vector<RasmRhinoHandle> given;
    const std::expected<RasmRhinoHandle, Refusal> added = pool.add([&given](RasmRhinoHandle handle) {
        given.push_back(handle);
        return std::expected<int, Refusal>{41};
    });
    REQUIRE(added.has_value());
    REQUIRE(given.size() == 1UZ);
    CHECK(fields(*added) == fields(given.front()));
    CHECK(added->generation == 1U);
    CHECK(pool.find(*added).transform([](int value) { return value; }) == std::expected<int, Refusal>{41});
}

TEST_CASE("Pool passes a factory refusal through and the refused handle never resolves", "[pool]") {
    Pool<int> pool;
    std::vector<RasmRhinoHandle> given;
    const std::expected<RasmRhinoHandle, Refusal> refused = pool.add([&given](RasmRhinoHandle handle) {
        given.push_back(handle);
        return std::expected<int, Refusal>{std::unexpected{Refusal::Mismatched}};
    });
    REQUIRE(given.size() == 1UZ);
    CHECK(refused.error_or(Refusal::Declined) == Refusal::Mismatched);
    CHECK_FALSE(pool.contains(given.front()));
    CHECK(std::ranges::distance(pool.entries()) == 0);
}

TEST_CASE("Pool gives a slot a refusing factory held to the next add under an advanced generation", "[pool]") {
    Pool<int> pool;
    std::vector<RasmRhinoHandle> held;
    REQUIRE_FALSE(pool.add([&held](RasmRhinoHandle handle) {
                          held.push_back(handle);
                          return std::expected<int, Refusal>{std::unexpected{Refusal::Invalid}};
                      })
                      .has_value());
    const std::expected<RasmRhinoHandle, Refusal> next = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{7}; });
    REQUIRE(next.has_value());
    CHECK(next->index == held.front().index);
    CHECK(next->generation > held.front().generation);
    CHECK_FALSE(pool.contains(held.front()));
}

TEST_CASE("Pool lets a throwing factory's exception leave and returns its slot under an advanced generation", "[pool]") {
    Pool<int> pool;
    std::vector<RasmRhinoHandle> held;
    const auto factory = [&held](RasmRhinoHandle handle) -> std::expected<int, Refusal> {
        held.push_back(handle);
        return std::expected<int, Refusal>{static_cast<int>(std::string{}.substr(1UZ).size())};
    };
    REQUIRE_THROWS_AS(pool.add(factory).has_value(), std::out_of_range);
    const std::expected<RasmRhinoHandle, Refusal> next = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{9}; });
    REQUIRE(next.has_value());
    CHECK(next->index == held.front().index);
    CHECK(next->generation > held.front().generation);
    CHECK_FALSE(pool.contains(held.front()));
}

TEST_CASE("Pool remove destroys the value and every later call on that handle answers Missing", "[pool]") {
    Pool<std::shared_ptr<const int>> pool;
    const auto value = std::make_shared<const int>(3);
    const std::weak_ptr<const int> watched = value;
    const std::expected<RasmRhinoHandle, Refusal> added = pool.add([value](RasmRhinoHandle) { return std::expected<std::shared_ptr<const int>, Refusal>{value}; });
    REQUIRE(added.has_value());
    REQUIRE(pool.remove(*added).has_value());
    CHECK(watched.use_count() == 1);
    CHECK(pool.find(*added).error_or(Refusal::Declined) == Refusal::Missing);
    CHECK(pool.remove(*added) == std::expected<void, Refusal>{std::unexpected{Refusal::Missing}});
    CHECK_FALSE(pool.contains(*added));
}

TEST_CASE("Pool reuses a removed slot under a new generation and the old handle stays Missing", "[pool]") {
    Pool<int> pool;
    const std::expected<RasmRhinoHandle, Refusal> first = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{11}; });
    REQUIRE(first.has_value());
    REQUIRE(pool.remove(*first).has_value());
    const std::expected<RasmRhinoHandle, Refusal> second = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{13}; });
    REQUIRE(second.has_value());
    CHECK(second->index == first->index);
    CHECK(second->generation != first->generation);
    CHECK(pool.find(*first).error_or(Refusal::Declined) == Refusal::Missing);
    CHECK(pool.find(*second).transform([](int value) { return value; }) == std::expected<int, Refusal>{13});
}

TEST_CASE("Pool refuses handles it never issued", "[pool]") {
    Pool<int> pool;
    const std::expected<RasmRhinoHandle, Refusal> added = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{5}; });
    REQUIRE(added.has_value());
    const RasmRhinoHandle forged = GENERATE_COPY(RasmRhinoHandle{.index = added->index, .generation = 0U},
                                                 RasmRhinoHandle{.index = added->index, .generation = added->generation + 1U},
                                                 RasmRhinoHandle{.index = added->index + 1U, .generation = added->generation});
    CAPTURE(fields(forged));
    CHECK(pool.find(forged).error_or(Refusal::Declined) == Refusal::Missing);
    CHECK(pool.remove(forged) == std::expected<void, Refusal>{std::unexpected{Refusal::Missing}});
    CHECK(pool.contains(*added));
}

TEST_CASE("Pool release of a stale handle leaves every live value in place", "[pool]") {
    Pool<int> pool;
    const std::expected<RasmRhinoHandle, Refusal> gone = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{1}; });
    const std::expected<RasmRhinoHandle, Refusal> kept = pool.add([](RasmRhinoHandle) { return std::expected<int, Refusal>{2}; });
    REQUIRE((gone.has_value() && kept.has_value()));
    pool.release(*gone);
    pool.release(*gone);
    CHECK(pool.find(*kept).transform([](int value) { return value; }) == std::expected<int, Refusal>{2});
    CHECK(std::ranges::distance(pool.entries()) == 1);
}

TEST_CASE("Pool entries list each live value with its own handle", "[pool]") {
    Pool<int> pool;
    const std::vector<RasmRhinoHandle> handles = std::array{21, 22, 23}
                                                 | std::views::transform([&pool](int value) { return *pool.add([value](RasmRhinoHandle) { return std::expected<int, Refusal>{value}; }); })
                                                 | std::ranges::to<std::vector>();
    REQUIRE(pool.remove(handles[1]).has_value());
    std::vector<std::array<std::uint32_t, 3>> listed =
        pool.entries() | std::views::transform([](const auto& entry) { return std::array{entry.handle.index, entry.handle.generation, static_cast<std::uint32_t>(entry.value.get())}; })
        | std::ranges::to<std::vector>();
    std::ranges::sort(listed);
    std::vector<std::array<std::uint32_t, 3>> expected{{handles[0].index, handles[0].generation, 21U}, {handles[2].index, handles[2].generation, 23U}};
    std::ranges::sort(expected);
    CHECK(listed == expected);
}

TEST_CASE("Pool destroys every live value when it ends", "[pool]") {
    auto pool = std::make_unique<Pool<std::shared_ptr<const int>>>();
    auto value = std::make_shared<const int>(17);
    const std::weak_ptr<const int> watched = value;
    REQUIRE(pool->add([&value](RasmRhinoHandle) { return std::expected<std::shared_ptr<const int>, Refusal>{std::move(value)}; }).has_value());
    pool.reset();
    CHECK(watched.expired());
}

TEST_CASE("Pool agrees with a model of issued handles over generated programs", "[pool][model]") {
    const std::vector<int> program = GENERATE(take(200, chunk(96, random(0, 255))));
    CAPTURE(program);
    CHECK(rasm::rhino::tests::replayed(program | std::views::transform([](int byte) { return static_cast<std::uint8_t>(byte); }) | std::ranges::to<std::vector>()) == std::nullopt);
}

// --- [REGISTRATIONS]

TEST_CASE("Registration releases its context once, when the last copy ends", "[registration]") {
    Ledger ledger;
    std::optional<Registration<Callbacks>> original{Registration{callbacks_of(ledger)}};
    std::optional<Registration<Callbacks>> copy = original;
    original.reset();
    CHECK(ledger.released == 0);
    copy.reset();
    CHECK(ledger.released == 1);
}

TEST_CASE("Registration ask returns the status its callback answers and notify delivers the event", "[registration]") {
    Ledger ledger;
    ledger.answer = RasmRhinoStatusDeclined;
    const Registration<Callbacks> registration{callbacks_of(ledger)};
    CHECK(registration.ask(Event{.value = 4}) == RasmRhinoStatusDeclined);
    registration.notify(Event{.value = 6});
    CHECK(ledger.seen == std::vector{4, 6});
}

TEST_CASE("ask answers Missing for a gone owner or a stale handle without calling back", "[registration]") {
    Ledger ledger;
    auto owner = std::make_shared<Owner>();
    const RasmRhinoHandle handle = registered(*owner, ledger);
    const std::weak_ptr<Owner> weak = owner;
    SECTION("stale handle") {
        REQUIRE(owner->registrations.remove(handle).has_value());
        CHECK(rasm::rhino::ask(weak, read, handle, Event{.value = 1}) == RasmRhinoStatusMissing);
    }
    SECTION("owner gone") {
        owner.reset();
        CHECK(rasm::rhino::ask(weak, read, handle, Event{.value = 1}) == RasmRhinoStatusMissing);
    }
    CHECK(ledger.seen.empty());
}

TEST_CASE("ask passes a live callback's answer through", "[registration]") {
    Ledger ledger;
    ledger.answer = RasmRhinoStatusOutside;
    const auto owner = std::make_shared<Owner>();
    const RasmRhinoHandle handle = registered(*owner, ledger);
    CHECK(rasm::rhino::ask(std::weak_ptr<Owner>{owner}, read, handle, Event{.value = 8}) == RasmRhinoStatusOutside);
    CHECK(ledger.seen == std::vector{8});
}

TEST_CASE("ask answers Missing once the callback removed its own slot, releasing the context after the call", "[registration]") {
    Ledger ledger;
    const auto owner = std::make_shared<Owner>();
    const RasmRhinoHandle handle = registered(*owner, ledger);
    ledger.owner = owner;
    ledger.removed = handle;
    CHECK(rasm::rhino::ask(std::weak_ptr<Owner>{owner}, read, handle, Event{.value = 2}) == RasmRhinoStatusMissing);
    CHECK(ledger.released_during_call == 0);
    CHECK(ledger.released == 1);
    ledger.owner.reset();
}

TEST_CASE("notify delivers to a live handle and drops a stale one", "[registration]") {
    Ledger ledger;
    const auto owner = std::make_shared<Owner>();
    const RasmRhinoHandle handle = registered(*owner, ledger);
    const std::weak_ptr<Owner> weak = owner;
    rasm::rhino::notify(weak, read, handle, Event{.value = 3});
    REQUIRE(owner->registrations.remove(handle).has_value());
    rasm::rhino::notify(weak, read, handle, Event{.value = 5});
    CHECK(ledger.seen == std::vector{3});
}

TEST_CASE("Registration held by a call on another thread keeps its context until that call returns", "[registration][threads]") {
    std::latch started{1};
    std::latch resumed{1};
    Ledger ledger;
    ledger.started = &started;
    ledger.resumed = &resumed;
    const auto owner = std::make_shared<Owner>();
    const RasmRhinoHandle handle = registered(*owner, ledger);
    std::atomic<RasmRhinoStatus> answered_status{RasmRhinoStatusDone};
    {
        const std::jthread caller{[weak = std::weak_ptr<Owner>{owner}, handle, &answered_status] { answered_status = rasm::rhino::ask(weak, read, handle, Event{.value = 9}); }};
        started.wait();
        REQUIRE(owner->registrations.remove(handle).has_value());
        resumed.count_down();
    }
    CHECK(answered_status.load() == RasmRhinoStatusMissing);
    CHECK(ledger.released_during_call == 0);
    CHECK(ledger.released == 1);
}

// --- [STATUS]

TEST_CASE("status_of answers Done for success and the status of the same name for each refusal", "[status]") {
    const auto [refusal, status] = GENERATE(table<Refusal, RasmRhinoStatus>({
        {Refusal::Declined, RasmRhinoStatusDeclined},
        {Refusal::Missing, RasmRhinoStatusMissing},
        {Refusal::Invalid, RasmRhinoStatusInvalid},
        {Refusal::Outside, RasmRhinoStatusOutside},
        {Refusal::Mismatched, RasmRhinoStatusMismatched},
        {Refusal::Unsupported, RasmRhinoStatusUnsupported},
    }));
    CAPTURE(refusal);
    CHECK(rasm::rhino::status_of(std::expected<void, Refusal>{std::unexpected{refusal}}) == status);
    CHECK(rasm::rhino::status_of(std::expected<void, Refusal>{}) == RasmRhinoStatusDone);
}

TEST_CASE("status_of writes a value out on success alone", "[status]") {
    RasmRhinoHandle out{.index = 70U, .generation = 71U};
    CHECK(rasm::rhino::status_of(std::expected<RasmRhinoHandle, Refusal>{std::unexpected{Refusal::Outside}}, out) == RasmRhinoStatusOutside);
    CHECK(fields(out) == std::array<std::uint32_t, 2>{70U, 71U});
    CHECK(rasm::rhino::status_of(std::expected<RasmRhinoHandle, Refusal>{RasmRhinoHandle{.index = 2U, .generation = 5U}}, out) == RasmRhinoStatusDone);
    CHECK(fields(out) == std::array<std::uint32_t, 2>{2U, 5U});
}

TEST_CASE("status_of hands an owned object out on success alone", "[status]") {
    const int sentinel = 0;
    const int* out = &sentinel;
    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<const int>, Refusal>{std::unexpected{Refusal::Invalid}}, out) == RasmRhinoStatusInvalid);
    CHECK(out == &sentinel);
    CHECK(rasm::rhino::status_of(std::expected<std::unique_ptr<const int>, Refusal>{std::make_unique<const int>(12)}, out) == RasmRhinoStatusDone);
    REQUIRE(out != &sentinel);
    const std::unique_ptr<const int> adopted{out};
    CHECK(*adopted == 12);
}

}
