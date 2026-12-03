#include <catch2/catch_test_macros.hpp>
#include <catch2/catch_tostring.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_range_equals.hpp>
#include <magic_enum/magic_enum.hpp>

#include <array>
#include <cstddef>
#include <expected>
#include <format>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/runtime.h"
#include "rhino/runtime/status.hpp"

// --- [TYPES] ---------------------------------------------------------------------------

using Found = std::expected<std::string, rasm::rhino::Refusal>;
using Ended = std::optional<std::expected<void, rasm::rhino::Refusal>>;

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Listed {
    RasmRhinoHandle handle;
    std::string value;

    friend auto operator==(const Listed&, const Listed&) -> bool = default;
};

}

template <>
struct Catch::StringMaker<RasmRhinoHandle> {
    static auto convert(RasmRhinoHandle handle) -> std::string { return std::format("handle {}:{}:{}", handle.index, handle.generation, handle.pool); }
};

template <>
struct Catch::StringMaker<Listed> {
    static auto convert(const Listed& listed) -> std::string { return std::format("{} holding {}", Catch::Detail::stringify(listed.handle), listed.value); }
};

template <>
struct Catch::StringMaker<std::unexpected<rasm::rhino::Refusal>> {
    static auto convert(const std::unexpected<rasm::rhino::Refusal>& refusal) -> std::string { return std::format("refusal {}", magic_enum::enum_name(refusal.error())); }
};

template <typename Value>
struct Catch::StringMaker<std::expected<Value, rasm::rhino::Refusal>> {
    static auto convert(const std::expected<Value, rasm::rhino::Refusal>& outcome) -> std::string {
        if constexpr (std::is_void_v<Value>) {
            return outcome ? std::string{"done"} : Catch::Detail::stringify(std::unexpected{outcome.error()});
        } else {
            return outcome ? Catch::Detail::stringify(*outcome) : Catch::Detail::stringify(std::unexpected{outcome.error()});
        }
    }
};

template <>
struct Catch::StringMaker<Ended> {
    static auto convert(const Ended& ended) -> std::string { return ended ? Catch::Detail::stringify(*ended) : std::string{"never ended"}; }
};

namespace {

using rasm::rhino::Pool;
using rasm::rhino::Refusal;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto found(const Pool<std::string>& pool, RasmRhinoHandle handle) -> Found {
    return pool.find(handle).transform([](const std::string& value) { return value; });
}

auto issued(Pool<std::string>& pool, std::string value) -> RasmRhinoHandle {
    const std::expected<RasmRhinoHandle, Refusal> added = pool.add([&value](RasmRhinoHandle) { return Found{std::move(value)}; });
    REQUIRE(added.has_value());
    return *added;
}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a handle of another pool is refused as mismatched, past its slots or not") {
    Pool<std::string> pool{7U};
    const RasmRhinoHandle live = issued(pool, "live");
    CHECK(std::unexpected{Refusal::Mismatched} == found(pool, {.index = live.index, .generation = live.generation, .pool = 8U}));
    CHECK(std::unexpected{Refusal::Mismatched} == found(pool, {.index = 40U, .generation = 1U, .pool = 8U}));
}

TEST_CASE("a handle past every slot of its pool is refused as missing") {
    Pool<std::string> pool{7U};
    const RasmRhinoHandle live = issued(pool, "live");
    CHECK(std::unexpected{Refusal::Missing} == found(pool, {.index = live.index + 1U, .generation = live.generation, .pool = 7U}));
}

TEST_CASE("a removed handle stays refused once the pool holds a later value") {
    Pool<std::string> pool{7U};
    const RasmRhinoHandle first = issued(pool, "first");
    REQUIRE(pool.remove(first).has_value());
    const RasmRhinoHandle second = issued(pool, "second");
    REQUIRE(first.index == second.index);
    CHECK(std::unexpected{Refusal::Missing} == found(pool, first));
    CHECK(std::string{"second"} == found(pool, second));
    CHECK(std::unexpected{Refusal::Missing} == pool.remove(first));
}

TEST_CASE("a refusing factory's refusal returns, and the handle it was given never resolves") {
    Pool<std::string> pool{7U};
    RasmRhinoHandle given{};
    const std::expected<RasmRhinoHandle, Refusal> refused = pool.add([&given](RasmRhinoHandle handle) {
        given = handle;
        return Found{std::unexpect, Refusal::Declined};
    });
    CHECK(std::unexpected{Refusal::Declined} == refused);
    const RasmRhinoHandle later = issued(pool, "later");
    REQUIRE(given.index == later.index);
    CHECK(std::unexpected{Refusal::Missing} == found(pool, given));
    CHECK(std::string{"later"} == found(pool, later));
}

TEST_CASE("take returns the stored value once and retires its handle") {
    Pool<std::string> pool{7U};
    const RasmRhinoHandle kept = issued(pool, "kept");
    CHECK(std::string{"kept"} == pool.take(kept));
    CHECK(std::unexpected{Refusal::Missing} == pool.take(kept));
}

TEST_CASE("a value ending in remove finds its own handle refused") {
    Pool<std::shared_ptr<void>> pool{7U};
    Ended ended;
    const std::expected<RasmRhinoHandle, Refusal> added = pool.add([&pool, &ended](RasmRhinoHandle handle) {
        return std::expected<std::shared_ptr<void>, Refusal>{
            std::shared_ptr<void>{nullptr, [&pool, &ended, handle](std::nullptr_t) noexcept { ended = pool.find(handle).transform([](const std::shared_ptr<void>&) noexcept {}); }}};
    });
    REQUIRE(added.has_value());
    REQUIRE(pool.remove(*added).has_value());
    CHECK(Ended{std::expected<void, Refusal>{std::unexpect, Refusal::Missing}} == ended);
}

TEST_CASE("entries list each live value under the handle add issued, a reused slot in and a vacated one out") {
    Pool<std::string> pool{7U};
    const RasmRhinoHandle first = issued(pool, "first");
    const RasmRhinoHandle second = issued(pool, "second");
    const RasmRhinoHandle last = issued(pool, "last");
    REQUIRE(pool.remove(first).has_value());
    const RasmRhinoHandle third = issued(pool, "third");
    REQUIRE(pool.remove(last).has_value());
    REQUIRE(first.index == third.index);
    const std::vector<Listed> listed =
        pool.entries() | std::views::transform([](const auto entry) { return Listed{.handle = entry.handle, .value = entry.value.get()}; }) | std::ranges::to<std::vector>();
    CHECK_THAT(listed, Catch::Matchers::UnorderedRangeEquals(std::array{Listed{.handle = second, .value = "second"}, Listed{.handle = third, .value = "third"}}));
}

}
