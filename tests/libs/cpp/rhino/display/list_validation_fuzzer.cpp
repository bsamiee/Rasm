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

using rasm::rhino::Pool;
using rasm::rhino::Refusal;
using rasm::rhino::scene::prepare_list_parts;
using rasm::rhino::scene::Rows;
using rasm::rhino::scene::text_of;
using rasm::rhino::scene::validate_list_rows;
using rasm::rhino::viewport::Image;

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

// --- [OPERATIONS] ----------------------------------------------------------------------

auto validate(const rasm_rhino_display_list& list) -> std::expected<Rows, Refusal> {
    const Pool<Image> images{17U};
    return validate_list_rows(images, list, std::nullopt);
}

auto require(bool matched, std::string_view scenario) -> void {
    if (!matched) {
        std::println(stderr, "Display list oracle failed: {}", scenario);
        std::abort();
    }
}

auto spans(FuzzedDataProvider& input) -> void {
    const auto pools = magic_enum::enum_values<rasm_rhino_display_pool>();
    const auto pool = pools[input.ConsumeIntegralInRange<std::size_t>(0U, pools.size() - 1U)];
    const auto absent = input.ConsumeBool();
    rasm_rhino_display_list list{};
    list.scale = 3.25;
    std::span{list.pools}[static_cast<std::size_t>(pool)] = {.data = nullptr, .count = absent ? 0U : 1U};
    const auto actual = validate(list);
    require(absent ? (actual.has_value() && actual->scale == 3.25) : actual == std::unexpected{Refusal::invalid}, magic_enum::enum_name(pool));
}

auto characters(FuzzedDataProvider& input) -> void {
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
    require(fits ? actual.has_value() : actual == std::unexpected{Refusal::out_of_range}, "character range validation");
    if (fits) {
        const auto& decoded = text_of(*actual, list.singular);
        require(count == 0U ? decoded.IsEmpty() : std::wstring_view{static_cast<const wchar_t*>(decoded)} == expected.substr(first, count), "character range content");
    }
}

constexpr auto parse = [](this const auto& self, std::span<const Token> tokens) -> std::optional<Parsed> {
    if (tokens.empty()) {
        return std::nullopt;
    }
    const auto rest = tokens.first(tokens.size() - 1U);
    switch (tokens.back()) {
    case Token::literal:
        return Parsed{.unused = rest.size(), .stack = 1U};
    case Token::unknown:
        return std::nullopt;
    case Token::add:
        return self(rest).and_then(
            [&](Parsed right) { return self(rest.first(right.unused)).transform([right](Parsed left) { return Parsed{.unused = left.unused, .stack = std::max(left.stack, 1U + right.stack)}; }); });
    }
    std::unreachable();
};

auto programs(FuzzedDataProvider& input) -> void {
    const auto tokens = input.ConsumeBytes<std::uint8_t>(std::min(input.remaining_bytes(), std::size_t{64}))
                        | std::views::transform([](std::uint8_t value) { return static_cast<Token>(value % 3U); })
                        | std::ranges::to<std::vector>();
    const auto operations =
        tokens
        | std::views::transform([](Token token) {
              const auto kind = token == Token::literal ? rasm_rhino_operation_kind_constant : token == Token::add ? rasm_rhino_operation_kind_add : std::bit_cast<rasm_rhino_operation_kind>(99U);
              return rasm_rhino_operation{.constant = 7.0, .component = 0U, .axis = 0U, .kind = kind, .reserved = 0U};
          })
        | std::ranges::to<std::vector>();
    const std::array scalars{rasm_rhino_scalar{.constant = -3.5, .program = {.first = 0U, .count = static_cast<std::uint32_t>(operations.size())}}};
    rasm_rhino_display_list list{};
    list.scale = 1.0;
    list.pools[rasm_rhino_display_pool_operations] = {.data = operations.data(), .count = operations.size()};
    list.pools[rasm_rhino_display_pool_scalars] = {.data = scalars.data(), .count = scalars.size()};
    const auto actual = validate(list).and_then(prepare_list_parts);
    const auto tree = tokens.empty() ? std::optional{Parsed{.unused = 0U, .stack = 0U}} : parse(tokens);
    const bool fits = tree && tree->unused == 0U;
    require(fits ? actual.has_value() : actual == std::unexpected{Refusal::invalid}, "postfix grammar");
    if (fits) {
        require(actual->stack == tree->stack && actual->programs.size() == (tokens.empty() ? 0U : 1U), "postfix maximum stack and deduplication");
    }
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t*, std::size_t);

extern "C" int LLVMFuzzerTestOneInput(const std::uint8_t* bytes, std::size_t length) {
    FuzzedDataProvider input{bytes, length};
    @autoreleasepool {
        if (ON::LibraryStatus() == 0U) {
            ON::Begin();
        }
        const auto scenario = input.ConsumeIntegralInRange<std::uint8_t>(0U, 2U);
        switch (static_cast<Scenario>(scenario)) {
        case Scenario::span:
            spans(input);
            break;
        case Scenario::characters:
            characters(input);
            break;
        case Scenario::postfix:
            programs(input);
            break;
        }
    }
    return 0;
}
