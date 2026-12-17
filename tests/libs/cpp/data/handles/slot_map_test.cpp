#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <array>
#include <concepts>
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
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "catch2/corpus.hpp"
#include "catch2/string_makers.hpp"
#include "data/handles/slot_map.hpp"

namespace data::handles {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto violation(std::span<const std::uint8_t> bytes) -> std::optional<std::string>;

}

namespace {

using data::handles::Handle;
using data::handles::Slot_error;
using data::handles::Slot_map;

// --- [MODELS] --------------------------------------------------------------------------

template <std::invocable Work>
auto contain(Work work) noexcept -> std::optional<std::invoke_result_t<Work>> try {
    return std::invoke(work);
} catch (...) {
    return std::nullopt;
}

struct Bool_key {
    bool index{};
    std::uint32_t generation{};
    std::uint32_t pool{};
};

struct Char_key {
    std::uint32_t index{};
    char8_t generation{};
    std::uint32_t pool{};
};

struct Const_key {
    std::uint32_t index{};
    std::uint32_t generation{};
    const std::uint32_t pool{};
};

struct Pinned {
    std::shared_ptr<int> token{};
    int value{};

    Pinned(int number, std::shared_ptr<int> guard) noexcept
        : token{std::move(guard)}, value{number} {}

    explicit Pinned(int number)
        : value{number} {
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(number < 0)), [](std::size_t) static { std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{})); });
    }

    Pinned(Pinned&&) = delete;
    auto operator=(Pinned&&) -> Pinned& = delete;
};

struct Copy_only {
    int value{};
    bool fail{};

    Copy_only(int number, bool should_fail) noexcept
        : value{number}, fail{should_fail} {}

    Copy_only(const Copy_only& source)
        : value{source.value}, fail{source.fail} {
        std::ranges::for_each(std::views::indices(static_cast<std::size_t>(fail)), [](std::size_t) static { std::rethrow_exception(std::make_exception_ptr(std::bad_alloc{})); });
    }

    auto operator=(const Copy_only&) -> Copy_only& = delete;
};

struct Once_key {
    int value;

    auto operator()(Handle<>) && noexcept -> int { return value; }
};

struct Once_zero {
    int value;

    auto operator()() && noexcept -> int { return value; }
};

template <typename Word>
concept Valid_handle = requires { typename Handle<Word>; };

template <typename Value, typename Key = Handle<>>
concept Valid_map = requires { typename Slot_map<Value, Key>; };

template <typename Value>
concept Extractable = requires(Slot_map<Value>& map, Handle<> key) { map.take(key); };

template <typename Value, typename Factory>
concept Accepts_factory = requires(Slot_map<Value>& map, Factory&& factory) { map.add(std::forward<Factory>(factory)); };

template <typename Value>
concept Borrows_temporary = requires(Handle<> key) { Slot_map<Value>{1U}.find(key); } || requires { Slot_map<Value>{1U}.entries(); };

static_assert(Valid_handle<std::uint8_t>);
static_assert(Valid_handle<std::uint16_t>);
static_assert(Valid_handle<std::uint32_t>);
static_assert(Valid_handle<std::uint64_t>);
static_assert(!Valid_handle<bool>);
static_assert(!Valid_handle<char>);
static_assert(!Valid_handle<char8_t>);
static_assert(!Valid_handle<char16_t>);
static_assert(!Valid_handle<char32_t>);
static_assert(!Valid_handle<int>);
static_assert(!Valid_handle<const std::uint32_t>);
static_assert(!Valid_map<int&>);
static_assert(!Valid_map<const int>);
static_assert(!Valid_map<void>);
static_assert(!Valid_map<int, Bool_key>);
static_assert(!Valid_map<int, Char_key>);
static_assert(!Valid_map<int, Const_key>);
static_assert(Valid_map<Pinned>);
static_assert(Valid_map<Copy_only>);
static_assert(requires(Slot_map<Pinned>& map, Handle<> key) {
    map.emplace(1);
    map.find(key);
    map.remove(key);
    map.entries();
    map.size();
    map.empty();
});
static_assert(!Extractable<Pinned>);
static_assert(!Accepts_factory<Pinned, decltype([](Handle<>) static { return Pinned{1}; })>);
static_assert(requires(Slot_map<Copy_only>& map, Handle<> key) {
    map.emplace(1, false);
    map.add([](Handle<>) static { return Copy_only{1, false}; });
    map.remove(key);
});
static_assert(!Extractable<Copy_only>);
static_assert(!Borrows_temporary<int>);
static_assert(!Accepts_factory<int, Once_key&>);
static_assert(Accepts_factory<int, Once_key>);
static_assert(Accepts_factory<int, Once_zero>);

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("two maps can issue the same slot and generation without sharing ownership") {
    Slot_map<std::unique_ptr<int>> first{0U};
    Slot_map<std::unique_ptr<int>> second{29U};
    CHECK(first.empty());
    CHECK(first.size() == 0UZ);
    const auto left = first.add([](Handle<>) { return std::make_unique<int>(31); });
    const auto right = second.add([](Handle<>) { return std::make_unique<int>(73); });
    REQUIRE(left.has_value());
    REQUIRE(right.has_value());
    REQUIRE(left->index == right->index);
    REQUIRE(left->generation == right->generation);
    CHECK(first.serial() == 0U);
    CHECK(second.serial() == 29U);
    CHECK(first.size() == 1UZ);
    CHECK_FALSE(first.empty());
    CHECK(first.find(Handle<>{}) == std::unexpected{Slot_error::missing});
    CHECK(second.find(Handle<>{}) == std::unexpected{Slot_error::mismatched});
    CHECK(first.find(*right) == std::unexpected{Slot_error::mismatched});
    CHECK(second.take(*left) == std::unexpected{Slot_error::mismatched});
    CHECK(first.remove(*right) == std::unexpected{Slot_error::mismatched});
    const auto owned = first.take(*left);
    REQUIRE(owned.has_value());
    REQUIRE(*owned != nullptr);
    CHECK(**owned == 31);
    CHECK(first.empty());
    CHECK(first.size() == 0UZ);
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
        CHECK(slots.empty());
        CHECK(slots.size() == 0UZ);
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
    CHECK(slots.size() == 1UZ);
    CHECK(slots.take(*reserved) == 71);
    CHECK(slots.empty());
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
    CHECK(slots.size() == 514UZ);
    CHECK(slots.take(*outer) == 89);
    CHECK(slots.remove(*first).has_value());
    CHECK(slots.size() == 512UZ);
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

TEST_CASE("entries lend mutable values on a mutable map and read-only values on a const map") {
    Slot_map<int> slots{23U};
    const auto first = slots.emplace(10);
    const auto middle = slots.emplace(20);
    const auto last = slots.emplace(30);
    REQUIRE(first.has_value());
    REQUIRE(middle.has_value());
    REQUIRE(last.has_value());
    REQUIRE(slots.remove(*middle).has_value());
    CHECK(slots.size() == 2UZ);
    std::ranges::for_each(slots.entries() | std::views::values, [](int& value) static noexcept { value *= 3; });
    static_assert(std::same_as<std::ranges::range_reference_t<decltype(std::as_const(slots).entries())>, std::pair<Handle<>, const int&>>);
    static_assert(std::same_as<std::ranges::range_reference_t<decltype(slots.entries())>, std::pair<Handle<>, int&>>);
    CHECK(std::ranges::equal(std::as_const(slots).entries() | std::views::values, std::array{30, 90}));
    CHECK(std::ranges::equal(std::as_const(slots).entries() | std::views::keys, std::array{*first, *last}));
    REQUIRE(slots.remove(*first).has_value());
    REQUIRE(slots.remove(*last).has_value());
    CHECK(slots.empty());
    CHECK(std::ranges::empty(std::as_const(slots).entries()));
}

TEST_CASE("emplace constructs immovable values in place and destroys them safely under reentrancy") {
    Slot_map<Pinned> slots{17U};
    const auto anchor = slots.emplace(11);
    REQUIRE(anchor.has_value());
    const auto anchor_found = slots.find(*anchor);
    REQUIRE(anchor_found.has_value());
    const auto* const anchor_address = std::addressof(anchor_found->get());
    REQUIRE_THROWS_AS(slots.emplace(-1), std::bad_alloc);
    CHECK(slots.size() == 1UZ);
    const auto peer = slots.emplace(29);
    REQUIRE(peer.has_value());
    CHECK(peer->index != anchor->index);
    CHECK(peer->generation == 2U);
    int resource{};
    std::size_t releases{};
    std::optional<std::expected<Handle<>, Slot_error>> inserted;
    std::optional<std::array<std::expected<void, Slot_error>, 3UZ>> observed;
    std::optional<Handle<>> reentrant;
    auto guard = std::shared_ptr<int>{&resource, [&, target = *peer](int*) noexcept {
                                          ++releases;
                                          const auto self = reentrant.value_or(Handle<>{});
                                          observed = std::array{slots.find(self).transform([](const auto&) static noexcept {}), slots.remove(self), slots.remove(target)};
                                          inserted = contain([&] { return slots.emplace(97); });
                                      }};
    const auto placed = slots.emplace(53, std::move(guard));
    REQUIRE(placed.has_value());
    reentrant = *placed;
    CHECK(slots.size() == 3UZ);
    REQUIRE(slots.remove(*reentrant).has_value());
    CHECK(releases == 1UZ);
    REQUIRE(observed.has_value());
    const auto& [found_self, removed_self, removed_peer] = *observed;
    CHECK(found_self == std::unexpected{Slot_error::missing});
    CHECK(removed_self == std::unexpected{Slot_error::missing});
    CHECK(removed_peer.has_value());
    REQUIRE(inserted.has_value());
    REQUIRE(inserted->has_value());
    CHECK((*inserted)->index != reentrant->index);
    CHECK(slots.size() == 2UZ);
    const auto kept = std::as_const(slots).find(*anchor);
    REQUIRE(kept.has_value());
    CHECK(std::addressof(kept->get()) == anchor_address);
    CHECK(kept->get().value == 11);
    const auto added = slots.find(**inserted);
    REQUIRE(added.has_value());
    CHECK(added->get().value == 97);
}

TEST_CASE("add accepts key-ignoring and rvalue-only factories and rolls back throwing moves") {
    Slot_map<int> slots{41U};
    const auto plain = slots.add([]() static noexcept { return 13; });
    const auto expected = slots.add([]() static noexcept -> std::expected<int, Slot_error> { return 29; });
    const auto refused = slots.add([]() static noexcept -> std::expected<int, Slot_error> { return std::unexpected{Slot_error::mismatched}; });
    const auto once_key = slots.add(Once_key{43});
    const auto once_zero = slots.add(Once_zero{53});
    REQUIRE(plain.has_value());
    REQUIRE(expected.has_value());
    CHECK(refused == std::unexpected{Slot_error::mismatched});
    REQUIRE(once_key.has_value());
    REQUIRE(once_zero.has_value());
    CHECK(once_key->generation == 2U);
    CHECK(slots.size() == 4UZ);
    CHECK(slots.take(*plain) == 13);
    CHECK(slots.take(*expected) == 29);
    CHECK(slots.take(*once_key) == 43);
    CHECK(slots.take(*once_zero) == 53);
    CHECK(slots.empty());

    Slot_map<Copy_only> copies{47U};
    const auto emplaced = copies.emplace(7, true);
    REQUIRE(emplaced.has_value());
    REQUIRE_THROWS_AS(copies.add([]() static { return std::expected<Copy_only, Slot_error>{std::in_place, 9, true}; }), std::bad_alloc);
    CHECK(copies.size() == 1UZ);
    const auto stored = copies.add([]() static { return std::expected<Copy_only, Slot_error>{std::in_place, 11, false}; });
    REQUIRE(stored.has_value());
    CHECK(stored->generation == 2U);
    CHECK(copies.size() == 2UZ);
    CHECK(copies.remove(*emplaced).has_value());
    CHECK(copies.remove(*stored).has_value());
    CHECK(copies.empty());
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
    CHECK(slots.empty());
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
                                                const auto added_during = contain([&] { return slots.add([](Handle<>) { return std::make_shared<int>(); }); });
                                                const auto emplaced_during = contain([&] { return slots.emplace(); });
                                                closed += static_cast<std::size_t>(added_during && *added_during == std::unexpected{Slot_error::out_of_range} && emplaced_during
                                                                                   && *emplaced_during == std::unexpected{Slot_error::out_of_range} && slots.empty() && slots.size() == 0UZ
                                                                                   && std::ranges::empty(slots.entries()) && slots.remove(key) == std::unexpected{Slot_error::missing});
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
    std::ranges::for_each(std::views::iota(2, int{std::numeric_limits<std::uint8_t>::max()} + 1), [&](int generation) {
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
    std::array<Handle<std::uint8_t>, std::size_t{std::numeric_limits<std::uint8_t>::max()} + 1UZ> keys{};
    std::ranges::generate(keys, [&] {
        const auto added = slots.add([](auto key) { return int{key.index}; });
        REQUIRE(added.has_value());
        return *added;
    });
    CHECK(slots.size() == keys.size());
    std::size_t calls{};
    const auto add = [&](auto) {
        ++calls;
        return 59;
    };
    const auto add_zero = [&] {
        ++calls;
        return 61;
    };
    CHECK(slots.add(add) == std::unexpected{Slot_error::out_of_range});
    CHECK(slots.add(add_zero) == std::unexpected{Slot_error::out_of_range});
    CHECK(slots.emplace(67) == std::unexpected{Slot_error::out_of_range});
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

// --- [COMPOSITION] ---------------------------------------------------------------------

TEST_CASE("the ownership model agrees after each command", "[replay]") {
    const auto path = GENERATE(Catch::Generators::from_range(test::seeds_of(SEED_CORPUS)));
    CAPTURE(path.string());
    const auto bytes = test::bytes_of(path);
    REQUIRE_FALSE(bytes.empty());
    const auto failure = data::handles::violation(bytes);
    CAPTURE(failure);
    CHECK_FALSE(failure.has_value());
}

}
