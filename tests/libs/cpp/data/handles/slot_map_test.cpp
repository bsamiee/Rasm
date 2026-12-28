#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>
#include <catch2/generators/catch_generators_range.hpp>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <functional>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "data/handles/slot_map.hpp"
#include "slot_map_fuzzer.hpp"
#include "testing/corpus.hpp"
#include "testing/string_makers.hpp"

namespace data::handles {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

template <typename Word>
concept Valid_handle = requires { typename Handle<Word>; };

template <typename Value, typename Key = Handle<>>
concept Valid_map = requires { typename Slot_map<Value, Key>; };

template <typename Value>
concept Extractable = requires(Slot_map<Value>& map, Handle<> key) { map.take(key); };

template <typename Value, typename Factory>
concept Accepts_factory = requires(Slot_map<Value>& map, Factory&& factory) { map.add(std::forward<Factory>(factory)); };

template <typename Value>
concept Finds_in_temporary = requires(Handle<> key) { Slot_map<Value>{1U}.find(key); };

template <typename Value>
concept Lists_temporary = requires { Slot_map<Value>{1U}.entries(); };

// --- [FIXTURES] ------------------------------------------------------------------------

template <typename Index, typename Generation>
struct Key {
    Index index{};
    Generation generation{};
    std::uint32_t pool{};
};

struct Pinned {
    std::shared_ptr<Handle<>> token;
    int value;

    Pinned(int number, std::shared_ptr<Handle<>> guard) noexcept
        : token{std::move(guard)}, value{number} {}

    Pinned(Pinned&&) = delete;
    auto operator=(Pinned&&) -> Pinned& = delete;
};

struct Copy_only {
    int value{};
    bool fail{};

    Copy_only(int number, bool should_fail) noexcept
        : value{number}, fail{should_fail} {}

    Copy_only(const Copy_only& source)
        : value{source.value}, fail{source.fail ? throw std::bad_alloc{} : source.fail} {}

    auto operator=(const Copy_only&) -> Copy_only& = delete;
};

template <typename... Args>
struct Once {
    int value;

    auto operator()(Args...) const&& noexcept -> int { return value; }
};

struct Closing {
    std::expected<Handle<>, Slot_error> added;
    std::expected<Handle<>, Slot_error> emplaced;
    std::size_t size;
    bool listed;
    std::expected<void, Slot_error> removed;
};

}

// --- [TESTS] ---------------------------------------------------------------------------

static_assert(Valid_handle<std::uint64_t>);
static_assert(!Valid_handle<bool>);
static_assert(!Valid_handle<char8_t>);
static_assert(!Valid_handle<int>);
static_assert(!Valid_handle<const std::uint32_t>);
static_assert(Valid_map<int, Handle<std::uint8_t>>);
static_assert(!Valid_map<int&>);
static_assert(!Valid_map<const int>);
static_assert(!Valid_map<void>);
static_assert(!Valid_map<int, Key<bool, std::uint32_t>>);
static_assert(!Valid_map<int, Key<std::uint32_t, char8_t>>);
static_assert(Extractable<int>);
static_assert(!Extractable<Pinned>);
static_assert(!Extractable<Copy_only>);
static_assert(!Accepts_factory<Pinned, decltype([](Handle<>) static { return std::expected<Pinned, Slot_error>{std::in_place, 1, nullptr}; })>);
static_assert(!Accepts_factory<int, Once<Handle<>>&>);
static_assert(!Finds_in_temporary<int>);
static_assert(!Lists_temporary<int>);

TEST_CASE("add stores what each factory shape returns and passes on a factory's refusal") {
    Slot_map<int> slots{41U};
    const auto plain = slots.add([] static noexcept { return 13; });
    const auto expected = slots.add([] static noexcept -> std::expected<int, Slot_error> { return 29; });
    const auto refused = slots.add([] static noexcept -> std::expected<int, Slot_error> { return std::unexpected{Slot_error::mismatched}; });
    const auto once_key = slots.add(Once<Handle<>>{43});
    const auto once_zero = slots.add(Once<>{53});
    CHECK(refused == std::unexpected{Slot_error::mismatched});
    std::ranges::for_each(std::array{std::pair{plain, 13}, std::pair{expected, 29}, std::pair{once_key, 43}, std::pair{once_zero, 53}}, [&](const auto& row) {
        const auto& [added, value] = row;
        CAPTURE(value);
        REQUIRE(added.has_value());
        CHECK(slots.take(*added) == value);
    });
}

TEST_CASE("a value that throws while entering its slot frees the reservation for the next value") {
    Slot_map<Copy_only> copies{47U};
    const Copy_only failing{9, true};
    const auto anchor = copies.emplace(7, false);
    REQUIRE(anchor.has_value());
    SECTION("emplace copying the value") { REQUIRE_THROWS_AS(copies.emplace(failing), std::bad_alloc); }
    SECTION("add moving the factory's value") {
        REQUIRE_THROWS_AS(copies.add([] static { return std::expected<Copy_only, Slot_error>{std::in_place, 9, true}; }), std::bad_alloc);
    }
    const auto next = copies.emplace(11, false);
    REQUIRE(next.has_value());
    CHECK(*next == Handle<>{.index = 1U, .generation = 2U, .pool = 47U});
    CHECK(copies.size() == 2UZ);
    const auto number = [](const Copy_only& copy) static { return copy.value; };
    CHECK(copies.find(*anchor).transform(number) == 7);
    CHECK(copies.find(*next).transform(number) == 11);
}

TEST_CASE("a value's destructor finds its own entry gone and inserts without reusing its slot") {
    Handle<> doomed{};
    std::expected<void, Slot_error> removed_during{};
    std::expected<Handle<>, Slot_error> inserted_during{std::unexpect, Slot_error::out_of_range};
    Slot_map<Pinned> slots{17U};
    REQUIRE(slots.emplace(11, nullptr).has_value());
    const auto release = [&](const Handle<>* key) {
        removed_during = slots.remove(*key);
        inserted_during = slots.emplace(97, nullptr);
    };
    const auto placed = slots.add([&](Handle<> key) {
        doomed = key;
        return Pinned{53, std::shared_ptr<Handle<>>{&doomed, release}};
    });
    REQUIRE(placed.has_value());
    int consumed{};
    REQUIRE(slots.consume(*placed, [&](const Pinned& pinned) noexcept { consumed = pinned.value; }).has_value());
    CHECK(consumed == 53);
    CHECK(removed_during == std::unexpected{Slot_error::missing});
    REQUIRE(inserted_during.has_value());
    CHECK(*inserted_during == Handle<>{.index = 2U, .generation = 1U, .pool = 17U});
    CHECK(slots.find(*inserted_during).transform([](const Pinned& pinned) static { return pinned.value; }) == 97);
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
    const auto binding = bindings.begin();
    REQUIRE(binding != bindings.end());
    CHECK(std::addressof(*binding) == std::addressof(held->get()));
    CHECK(std::addressof((*binding).get()) == std::addressof(second));
    CHECK(first == 17);
}

TEST_CASE("entries lend mutable values on a mutable map and read-only values on a const map") {
    Slot_map<int> slots{23U};
    const auto first = slots.emplace(10);
    const auto last = slots.emplace(30);
    REQUIRE(first.has_value());
    REQUIRE(last.has_value());
    static_assert(std::same_as<std::ranges::range_reference_t<decltype(std::as_const(slots).entries())>, std::pair<Handle<>, const int&>>);
    static_assert(std::same_as<std::ranges::range_reference_t<decltype(slots.entries())>, std::pair<Handle<>, int&>>);
    std::ranges::for_each(slots.entries() | std::views::values, [](int& value) static noexcept { value *= 3; });
    CHECK(slots.find(*first) == 30);
    CHECK(slots.find(*last) == 90);
}

TEST_CASE("teardown closes the map before the first value is destroyed") {
    std::array<int, 2UZ> resources{};
    std::vector<Closing> seen;
    seen.reserve(resources.size());
    {
        Slot_map<std::shared_ptr<int>> slots{13U};
        const auto observe = [&](Handle<> key) {
            auto entries = slots.entries();
            seen.push_back(
                {.added = slots.add([] static { return std::make_shared<int>(); }),
                    .emplaced = slots.emplace(),
                    .size = slots.size(),
                    .listed = entries.begin() != entries.end(),
                    .removed = slots.remove(key)});
        };
        std::ranges::for_each(resources, [&](int& resource) {
            const auto added = slots.add([&](Handle<> key) { return std::shared_ptr<int>{&resource, [observe, key](int*) { observe(key); }}; });
            REQUIRE(added.has_value());
        });
    }
    REQUIRE(seen.size() == resources.size());
    std::ranges::for_each(seen, [](const Closing& closing) {
        CHECK(closing.added == std::unexpected{Slot_error::out_of_range});
        CHECK(closing.emplaced == std::unexpected{Slot_error::out_of_range});
        CHECK(closing.size == 0UZ);
        CHECK_FALSE(closing.listed);
        CHECK(closing.removed == std::unexpected{Slot_error::missing});
    });
}

TEST_CASE("the ownership model agrees after each command", "[replay]") {
    const auto path = GENERATE(Catch::Generators::from_range(test::seeds_of("slot_map_fuzzer_seed_corpus")));
    const auto bytes = test::bytes_of(path);
    INFO("Seed " << (path.u8string() | std::ranges::to<std::string>()));
    REQUIRE_FALSE(bytes.empty());
    CHECK(violation(bytes) == std::nullopt);
}

}
