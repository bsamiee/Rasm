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

#include "rhino/interactive/scene/model.hpp"

namespace {

using rasm::rhino::Refusal;
using rasm::rhino::scene::indexed;
using rasm::rhino::scene::prepare_list_parts;
using rasm::rhino::scene::Program;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::text_of;
using rasm::rhino::scene::validate_list_rows;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Scenario : std::uint8_t {
    span,
    characters,
    postfix,
};

enum class Token : std::uint8_t {
    literal,
    add,
    unknown,
};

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
    Token_row{.token = Token::unknown, .kind = std::bit_cast<rasm_rhino_operation_kind>(99U)},
};
static_assert(indexed(token_rows, &Token_row::token));

// --- [OPERATIONS] ----------------------------------------------------------------------

auto validate(const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    const decltype(rasm::rhino::viewport::State::images) images{17U};
    return validate_list_rows(images, list, std::nullopt);
}

auto spans(FuzzedDataProvider& input) -> std::optional<std::string_view> {
    const auto pool = input.PickValueInArray(magic_enum::enum_values<rasm_rhino_display_pool>());
    const auto absent = input.ConsumeBool();
    rasm_rhino_display_list list{};
    list.scale = 3.25;
    std::span{list.pools}[static_cast<std::size_t>(pool)] = {.data = nullptr, .count = absent ? 0U : 1U};
    const auto actual = validate(list);
    const bool matches = absent ? actual.has_value() && actual->scale == 3.25 : actual == std::unexpected{Refusal::invalid};
    return matches ? std::nullopt : std::optional{magic_enum::enum_name(pool)};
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
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{Refusal::out_of_range};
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
    const auto actual = validate(list).and_then(prepare_list_parts);
    const auto tree = tokens.empty() ? std::optional{Parsed{.unused = 0U, .stack = 0U}} : parse(tokens);
    const bool fits = tree && tree->unused == 0U;
    const bool valid = fits ? actual.has_value() : actual == std::unexpected{Refusal::invalid};
    const bool stack_matches = !fits || (actual && actual->stack == tree->stack && std::ranges::count(actual->programs, Program::shared) == (tokens.empty() ? 0 : 1));
    return valid ? (stack_matches ? std::nullopt : std::optional<std::string_view>{"postfix maximum stack and deduplication"}) : std::optional<std::string_view>{"postfix grammar"};
}

constexpr std::array scenarios{
    Scenario_row{.scenario = Scenario::span, .run = &spans},
    Scenario_row{.scenario = Scenario::characters, .run = &characters},
    Scenario_row{.scenario = Scenario::postfix, .run = &programs},
};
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
