#if !__has_feature(objc_arc)
#error "The SDK fuzz entry compiles as Objective-C++ with -fobjc-arc"
#endif

#include <fuzzer/FuzzedDataProvider.h>
#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <expected>
#include <optional>
#include <print>
#include <ranges>
#include <span>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/viewport/state.hpp"

namespace {

using rhino::interactive::scene::error_of;
using rhino::interactive::scene::indexed;
using rhino::interactive::scene::prepare_list_parts;
using rhino::interactive::scene::Program;
using rhino::interactive::scene::Rows;
using rhino::interactive::scene::text_of;
using rhino::interactive::scene::validate_list_rows;
using rhino::values::Rhino_error;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Scenario : std::uint8_t { characters, postfix };

enum class Token : std::uint8_t { literal, add, unknown };

// --- [MODELS] --------------------------------------------------------------------------

struct Parsed {
    std::size_t unused;
    std::size_t stack;
};

struct Token_row {
    Token token;
    rasm_rhino_operation_kind kind;
};

struct Scenario_row {
    Scenario scenario;
    auto (*run)(FuzzedDataProvider& input) -> std::optional<std::string_view>;
};

// --- [TABLES] --------------------------------------------------------------------------

constexpr std::array token_rows{
    Token_row{.token = Token::literal, .kind = rasm_rhino_operation_kind_constant},
    Token_row{.token = Token::add, .kind = rasm_rhino_operation_kind_add},
    Token_row{.token = Token::unknown, .kind = std::bit_cast<rasm_rhino_operation_kind>(99U)}
};
static_assert(indexed(token_rows, &Token_row::token));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto validate(const rasm_rhino_display_list& list) -> std::expected<Rows, Rhino_error> {
    const decltype(rhino::viewport::State::drawings) drawings{17U};
    return validate_list_rows(drawings, list, std::nullopt).transform_error(error_of);
}

auto characters(FuzzedDataProvider& input) -> std::optional<std::string_view> {
    constexpr std::array<std::uint16_t, 5> characters{'K', 'a', '8', 'q', 'Z'};
    constexpr std::wstring_view expected = L"Ka8qZ";
    const auto bounded = input.ConsumeBool();
    const auto first = bounded ? input.ConsumeIntegralInRange<std::uint32_t>(0U, 6U) : input.ConsumeIntegral<std::uint32_t>();
    const auto count = bounded ? input.ConsumeIntegralInRange<std::uint32_t>(0U, 6U) : input.ConsumeIntegral<std::uint32_t>();
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    list.singular = {.first = first, .count = count};
    list.pools[rasm_rhino_display_pool_characters] = {.data = characters.data(), .count = characters.size()};
    const auto actual = validate(list);
    const bool fits = std::uint64_t{first} + count <= expected.size();
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{Rhino_error::out_of_range};
    const bool content_matches = !fits || (actual && [&] {
        const auto& decoded = text_of(*actual, list.singular);
        return count == 0U ? decoded.IsEmpty() : std::wstring_view{static_cast<const wchar_t*>(decoded)} == expected.substr(first, count);
    }());
    return valid ? (content_matches ? std::nullopt : std::optional<std::string_view>{"character range content"}) : std::optional<std::string_view>{"character range validation"};
}

constexpr auto parse = [](this const auto& self, std::span<const Token> tokens) -> std::optional<Parsed> {
    const auto last = tokens.empty() ? std::nullopt : std::optional{tokens.back()};
    return last.and_then([&](Token token) -> std::optional<Parsed> {
        const auto rest = tokens.first(tokens.size() - 1U);
        const auto added = [&] {
            return self(rest).and_then([&](Parsed right) {
                return self(rest.first(right.unused)).transform([right](Parsed left) { return Parsed{.unused = left.unused, .stack = std::max(left.stack, 1U + right.stack)}; });
            });
        };
        switch (token) {
        case Token::literal:
            return std::optional{Parsed{.unused = rest.size(), .stack = 1U}};
        case Token::add:
            return added();
        case Token::unknown:
            return std::nullopt;
        }
    });
};

auto programs(FuzzedDataProvider& input) -> std::optional<std::string_view> {
    const auto tokens = input.ConsumeBytes<std::uint8_t>(64UZ) | std::views::transform([](std::uint8_t value) { return static_cast<Token>(value % 3U); }) | std::ranges::to<std::vector>();
    const auto operations = tokens | std::views::transform([](Token token) {
        return rasm_rhino_operation{.constant = 7.0, .component = 0U, .axis = 0U, .kind = token_rows[std::to_underlying(token)].kind, .reserved = 0U};
    }) | std::ranges::to<std::vector>();
    const std::array scalars{rasm_rhino_scalar{.constant = -3.5, .program = {.first = 0U, .count = static_cast<std::uint32_t>(operations.size())}}};
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    list.pools[rasm_rhino_display_pool_operations] = {.data = operations.data(), .count = operations.size()};
    list.pools[rasm_rhino_display_pool_scalars] = {.data = scalars.data(), .count = scalars.size()};
    const auto actual = validate(list).and_then([](Rows rows) { return prepare_list_parts(std::move(rows)).transform_error(error_of); });
    const auto tree = tokens.empty() ? std::optional{Parsed{.unused = 0U, .stack = 0U}} : parse(tokens);
    const bool fits = tree && tree->unused == 0U;
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{Rhino_error::invalid};
    const bool stack_matches = !fits || (actual && actual->stack == tree->stack && std::ranges::count(actual->programs, Program::shared) == (tokens.empty() ? 0 : 1));
    return valid ? (stack_matches ? std::nullopt : std::optional<std::string_view>{"postfix maximum stack and deduplication"}) : std::optional<std::string_view>{"postfix grammar"};
}

constexpr std::array scenarios{Scenario_row{.scenario = Scenario::characters, .run = &characters}, Scenario_row{.scenario = Scenario::postfix, .run = &programs}};
static_assert(indexed(scenarios, &Scenario_row::scenario));

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    FuzzedDataProvider input{bytes, length};
    @autoreleasepool {
        ON::Begin();
        const auto scenario = input.PickValueInArray(magic_enum::enum_values<Scenario>());
        std::ranges::for_each(scenarios[std::to_underlying(scenario)].run(input), [](std::string_view failure) static {
            std::println(stderr, "Display list oracle failed: {}", failure);
            std::abort();
        });
    }
    return 0;
}
