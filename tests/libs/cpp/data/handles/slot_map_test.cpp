#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <array>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <filesystem>
#include <functional>
#include <limits>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <utility>

#include "catch2/corpus.hpp"
#include "catch2/string_makers.hpp"
#include "data/handles/slot_map.hpp"

namespace {

using data::handles::Handle;
using data::handles::Slot_error;
using data::handles::Slot_map;

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("two maps can issue the same slot and generation without sharing ownership") {
    Slot_map<std::unique_ptr<int>> first{0U};
    Slot_map<std::unique_ptr<int>> second{29U};
    const auto left = first.add([](Handle<>) { return std::make_unique<int>(31); });
    const auto right = second.add([](Handle<>) { return std::make_unique<int>(73); });
    REQUIRE(left.has_value());
    REQUIRE(right.has_value());
    REQUIRE(left->index == right->index);
    REQUIRE(left->generation == right->generation);
    CHECK(first.serial() == 0U);
    CHECK(second.serial() == 29U);
    CHECK(first.find(*right) == std::unexpected{Slot_error::mismatched});
    CHECK(second.take(*left) == std::unexpected{Slot_error::mismatched});
    CHECK(first.remove(*right) == std::unexpected{Slot_error::mismatched});
    const auto owned = first.take(*left);
    REQUIRE(owned.has_value());
    REQUIRE(*owned != nullptr);
    CHECK(**owned == 31);
    const auto other = second.find(*right);
    REQUIRE(other.has_value());
    REQUIRE(other->get() != nullptr);
    CHECK(*other->get() == 73);
}

TEST_CASE("a factory gets its own key and cannot publish it early or change the reservation") {
    Slot_map<int> slots{19U};
    std::optional<Handle<>> reserved;
    const auto added = slots.add([&](Handle<>&& key) {
        REQUIRE_FALSE(reserved.has_value());
        reserved = key;
        CHECK(key.pool == slots.serial());
        CHECK(slots.find(key) == std::unexpected{Slot_error::missing});
        CHECK(slots.take(key) == std::unexpected{Slot_error::missing});
        CHECK(slots.remove(key) == std::unexpected{Slot_error::missing});
        CHECK(std::ranges::empty(slots.entries()));
        key = {};
        return 71;
    });
    REQUIRE(added.has_value());
    REQUIRE(reserved.has_value());
    CHECK(*added == *reserved);
    CHECK(slots.take(*reserved) == 71);
}

TEST_CASE("a borrow survives nested growth from a new or recycled reservation") {
    const auto vacancies = GENERATE(0, 1);
    CAPTURE(vacancies);
    Slot_map<int> slots{0U};
    const auto first = slots.add([](Handle<>) { return 31; });
    REQUIRE(first.has_value());
    const auto held = slots.find(*first);
    REQUIRE(held.has_value());
    const auto* const address = std::addressof(held->get());
    held->get() = 53;
    std::ranges::for_each(std::views::indices(vacancies), [&](int) {
        const auto spare = slots.add([](Handle<>) { return 17; });
        REQUIRE(spare.has_value());
        REQUIRE(slots.remove(*spare).has_value());
    });
    const auto outer = slots.add([&](Handle<> reserved) {
        std::ranges::for_each(std::views::indices(512), [&](int index) {
            const auto nested = slots.add([index](Handle<>) { return index; });
            REQUIRE(nested.has_value());
            REQUIRE(nested->index != reserved.index);
        });
        CHECK(slots.find(reserved) == std::unexpected{Slot_error::missing});
        return 89;
    });
    REQUIRE(outer.has_value());
    const auto found = std::as_const(slots).find(*first);
    REQUIRE(found.has_value());
    REQUIRE(std::addressof(found->get()) == address);
    CHECK(found->get() == 53);
    CHECK(slots.take(*outer) == 89);
    CHECK(slots.remove(*first).has_value());
    CHECK(std::ranges::equal(slots.entries() | std::views::values, std::views::indices(512)));
}

TEST_CASE("lookup and enumeration borrow the stored binding even when the value is a reference wrapper") {
    int first = 17;
    int second = 41;
    Slot_map<std::reference_wrapper<int>> slots{11U};
    const auto added = slots.add([&](Handle<>) { return std::ref(first); });
    REQUIRE(added.has_value());
    const auto held = slots.find(*added);
    REQUIRE(held.has_value());
    held->get() = std::ref(second);
    auto bindings = slots.entries() | std::views::values;
    REQUIRE_FALSE(std::ranges::empty(bindings));
    CHECK(std::addressof(bindings.front()) == std::addressof(held->get()));
    CHECK(std::addressof(bindings.front().get()) == std::addressof(second));
    CHECK(first == 17);
}

TEST_CASE("a failed outer factory loses its key and its resource but keeps the nested owner") {
    Slot_map<std::shared_ptr<int>> slots{31U};
    std::optional<Handle<>> failed;
    std::optional<Handle<>> nested;
    std::weak_ptr<int> partial;
    const auto source = slots.add([&](Handle<>) {
        auto owner = std::make_shared<int>(23);
        partial = owner;
        return owner;
    });
    REQUIRE(source.has_value());
    const auto factory = [&](Handle<> key) {
        failed = key;
        auto owner = slots.take(*source);
        REQUIRE(owner.has_value());
        const auto added = slots.add([](Handle<>) { return std::make_shared<int>(41); });
        REQUIRE(added.has_value());
        nested = *added;
        return std::move(*owner);
    };
    SECTION("refusal") {
        const auto result = slots.add([&](Handle<> key) {
            const auto owner = factory(key);
            REQUIRE(*owner == 23);
            return std::unexpected{Slot_error::mismatched};
        });
        CHECK(result == std::unexpected{Slot_error::mismatched});
    }
    SECTION("exception") {
        const auto fail = [&] [[noreturn]] (Handle<> key) -> std::shared_ptr<int> {
            const auto owner = factory(key);
            REQUIRE(*owner == 23);
            std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{}));
        };
        REQUIRE_THROWS_AS(slots.add(fail), std::bad_alloc);
    }
    CHECK(partial.expired());
    CHECK(slots.take(*source) == std::unexpected{Slot_error::missing});
    REQUIRE(failed.has_value());
    REQUIRE(nested.has_value());
    const auto replacement = slots.add([](Handle<>) { return std::make_shared<int>(67); });
    REQUIRE(replacement.has_value());
    CHECK(replacement->index == failed->index);
    CHECK(replacement->generation != failed->generation);
    CHECK(slots.remove(*failed) == std::unexpected{Slot_error::missing});
    const auto kept = slots.take(*nested);
    REQUIRE(kept.has_value());
    REQUIRE(*kept != nullptr);
    CHECK(**kept == 41);
    const auto fresh = slots.take(*replacement);
    REQUIRE(fresh.has_value());
    REQUIRE(*fresh != nullptr);
    CHECK(**fresh == 67);
}

TEST_CASE("a taken owner outlives reuse and destruction of its map") {
    std::weak_ptr<int> lifetime;
    const auto taken = [&] {
        Slot_map<std::shared_ptr<int>> slots{9U};
        const auto first = slots.add([&](Handle<>) {
            auto owner = std::make_shared<int>(17);
            lifetime = owner;
            return owner;
        });
        REQUIRE(first.has_value());
        auto result = slots.take(*first);
        REQUIRE(result.has_value());
        const auto second = slots.add([](Handle<>) { return std::make_shared<int>(73); });
        REQUIRE(second.has_value());
        CHECK(second->index == first->index);
        CHECK(slots.take(*first) == std::unexpected{Slot_error::missing});
        CHECK(slots.remove(*first) == std::unexpected{Slot_error::missing});
        CHECK(slots.remove(*second).has_value());
        return result;
    }();
    REQUIRE(*taken != nullptr);
    CHECK(*taken == lifetime.lock());
    CHECK(lifetime.use_count() == 1);
    CHECK(**taken == 17);
}

TEST_CASE("a release cannot remove itself twice and can remove a peer once") {
    std::size_t releases{};
    std::optional<std::array<std::expected<void, Slot_error>, 3UZ>> observed;
    Slot_map<std::shared_ptr<int>> slots{5U};
    const auto peer = slots.add([](Handle<>) { return std::make_shared<int>(17); });
    REQUIRE(peer.has_value());
    int resource{};
    const auto added = slots.add([&, target = *peer](Handle<> key) {
        return std::shared_ptr<int>{&resource, [&, key, target](int*) noexcept {
                                        ++releases;
                                        observed = std::array{slots.find(key).transform([](const auto&) static noexcept {}), slots.remove(key), slots.remove(target)};
                                    }};
    });
    REQUIRE(added.has_value());
    REQUIRE(slots.remove(*added).has_value());
    REQUIRE(observed.has_value());
    const auto& [found, removed_self, removed_peer] = *observed;
    CHECK(found == std::unexpected{Slot_error::missing});
    CHECK(removed_self == std::unexpected{Slot_error::missing});
    CHECK(removed_peer.has_value());
    CHECK(releases == 1UZ);
    CHECK(std::ranges::empty(slots.entries()));
}

TEST_CASE("teardown closes the map before the first owner is released") {
    std::array<int, 2UZ> resources{};
    std::size_t released{};
    std::size_t closed{};
    {
        Slot_map<std::shared_ptr<int>> slots{13U};
        std::ranges::for_each(resources, [&](int& resource) {
            const auto added = slots.add([&](Handle<> key) {
                return std::shared_ptr<int>{&resource, [&, key](int*) noexcept {
                                                ++released;
                                                const auto result = slots.add([](Handle<>) { return std::make_shared<int>(); });
                                                closed += static_cast<std::size_t>(result == std::unexpected{Slot_error::out_of_range} && std::ranges::empty(slots.entries()) &&
                                                                                  slots.remove(key) == std::unexpected{Slot_error::missing});
                                            }};
            });
            REQUIRE(added.has_value());
        });
    }
    CHECK(released == resources.size());
    CHECK(closed == released);
}

TEST_CASE("a retired generation never wraps back onto a leaked key") {
    Slot_map<int, Handle<std::uint8_t>> slots{1U};
    const auto first = slots.add([](auto) { return 11; });
    REQUIRE(first.has_value());
    REQUIRE(slots.remove(*first).has_value());
    std::ranges::for_each(std::views::iota(2, int{std::numeric_limits<std::uint8_t>::max()}), [&](int generation) {
        const auto refused = slots.add([&](auto key) {
            REQUIRE(key.index == first->index);
            REQUIRE(key.generation == generation);
            return std::unexpected{Slot_error::missing};
        });
        REQUIRE(refused == std::unexpected{Slot_error::missing});
    });
    const auto next = slots.add([](auto) { return 37; });
    REQUIRE(next.has_value());
    CHECK(next->index != first->index);
    CHECK(slots.find(*first) == std::unexpected{Slot_error::missing});
    CHECK(slots.take(*next) == 37);
}

TEST_CASE("index exhaustion skips the factory and still admits a returned slot") {
    Slot_map<int, Handle<std::uint8_t>> slots{3U};
    std::array<Handle<std::uint8_t>, std::numeric_limits<std::uint8_t>::max()> keys{};
    std::ranges::generate(keys, [&] {
        const auto added = slots.add([](auto key) { return int{key.index}; });
        REQUIRE(added.has_value());
        return *added;
    });
    std::size_t calls{};
    const auto add = [&](auto) {
        ++calls;
        return 59;
    };
    CHECK(slots.add(add) == std::unexpected{Slot_error::out_of_range});
    CHECK(calls == 0UZ);
    REQUIRE(slots.remove(keys.front()).has_value());
    const auto reused = slots.add(add);
    REQUIRE(reused.has_value());
    CHECK(calls == 1UZ);
    CHECK(reused->index == keys.front().index);
    CHECK(slots.take(keys.front()) == std::unexpected{Slot_error::missing});
    CHECK(slots.take(*reused) == 59);
    CHECK(slots.take(keys.back()) == int{keys.back().index});
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* data, std::size_t size);

TEST_CASE("the ownership model agrees after each command", "[replay]") {
    const auto path = GENERATE(Catch::Generators::from_range(test::seeds_of(SEED_CORPUS)));
    CAPTURE(path.string());
    const auto bytes = test::bytes_of(path);
    REQUIRE_FALSE(bytes.empty());
    static_cast<void>(LLVMFuzzerTestOneInput(bytes.data(), bytes.size()));
}
