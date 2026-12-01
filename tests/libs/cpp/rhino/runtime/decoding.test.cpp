#include "rhino/runtime/decoding.hpp"

#include <catch2/catch_message.hpp>
#include <catch2/catch_test_macros.hpp>
#include <catch2/generators/catch_generators.hpp>

#include <array>
#include <bit>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <limits>
#include <span>
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/runtime/handles.hpp"

namespace {

using rasm::rhino::Refusal;

// --- [TYPES] ---------------------------------------------------------------------------

enum class Toggle : std::uint8_t {
    Off = 3U,
    On = 5U,
    Other = 9U,
};

enum class Flag : std::uint8_t {
    Near = 0x1U,
    Far = 0x4U,
    Outside = 0x10U,
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ELEMENTS]

TEST_CASE("elements_of reads a pointer and count as one view, and refuses a null pointer with elements", "[elements]") {
    constexpr std::array values{2.5, 3.5, 4.5};
    const std::expected<std::span<const double>, Refusal> viewed = rasm::rhino::elements_of(values.data(), values.size());
    REQUIRE(viewed.has_value());
    CHECK(viewed->data() == values.data());
    CHECK(viewed->size() == 3UZ);
    CHECK(rasm::rhino::elements_of<double>(nullptr, 0UZ).transform([](std::span<const double> empty) { return empty.size(); }) == std::expected<std::size_t, Refusal>{0UZ});
    CHECK(rasm::rhino::elements_of<double>(nullptr, 1UZ).error_or(Refusal::Declined) == Refusal::Invalid);
}

TEST_CASE("decode_each keeps every decoded value in order", "[elements]") {
    constexpr std::array inputs{4, 9, 16};
    const auto decoded = rasm::rhino::decode_each(std::span<const int>{inputs}, [](int input) { return std::expected<int, Refusal>{input + 1}; });
    CHECK(decoded == std::expected<std::vector<int>, Refusal>{std::vector{5, 10, 17}});
}

TEST_CASE("decode_each stops at the first refusal and decodes nothing after it", "[elements]") {
    constexpr std::array inputs{1, -2, -3, 4};
    std::vector<int> visited;
    const auto decoded = rasm::rhino::decode_each(std::span<const int>{inputs}, [&visited](int input) {
        visited.push_back(input);
        return input == -2   ? std::expected<int, Refusal>{std::unexpected{Refusal::Outside}}
               : input == -3 ? std::expected<int, Refusal>{std::unexpected{Refusal::Invalid}}
                             : std::expected<int, Refusal>{input};
    });
    CHECK(decoded.error_or(Refusal::Declined) == Refusal::Outside);
    CHECK(visited == std::vector{1, -2});
}

TEST_CASE("decode_each over no elements gives no values", "[elements]") {
    const auto decoded = rasm::rhino::decode_each(std::span<const int>{}, [](int input) { return std::expected<int, Refusal>{input}; });
    CHECK(decoded == std::expected<std::vector<int>, Refusal>{std::vector<int>{}});
}

TEST_CASE("build_from applies its builder to every part in argument order", "[elements]") {
    const auto built = rasm::rhino::build_from(
        [](int first, double second, char third) { return std::tuple{first, second, third}; }, std::expected<int, Refusal>{7}, std::expected<double, Refusal>{0.25}, std::expected<char, Refusal>{'q'});
    CHECK(built == std::expected<std::tuple<int, double, char>, Refusal>{std::tuple{7, 0.25, 'q'}});
}

TEST_CASE("build_from answers the leftmost refusal and never builds", "[elements]") {
    int builds = 0;
    const auto built = rasm::rhino::build_from(
        [&builds](int first, int second, int third) {
            builds += 1;
            return first + second + third;
        },
        std::expected<int, Refusal>{1},
        std::expected<int, Refusal>{std::unexpected{Refusal::Mismatched}},
        std::expected<int, Refusal>{std::unexpected{Refusal::Outside}});
    CHECK(built.error_or(Refusal::Declined) == Refusal::Mismatched);
    CHECK(builds == 0);
}

// --- [ENUMERATIONS]

TEST_CASE("boolean_of reads the false and true enumerators and refuses every other value", "[enumerations]") {
    CHECK(rasm::rhino::boolean_of<Toggle::Off, Toggle::On>(Toggle::Off) == std::expected<bool, Refusal>{false});
    CHECK(rasm::rhino::boolean_of<Toggle::Off, Toggle::On>(Toggle::On) == std::expected<bool, Refusal>{true});
    const auto other = std::bit_cast<Toggle>(static_cast<std::uint8_t>(GENERATE(0, 4, 9, 255)));
    CAPTURE(std::to_underlying(other));
    CHECK(rasm::rhino::boolean_of<Toggle::Off, Toggle::On>(other).error_or(Refusal::Declined) == Refusal::Invalid);
}

TEST_CASE("flag_set_of keeps a mask made of its flags alone", "[enumerations]") {
    const auto kept = static_cast<std::uint8_t>(GENERATE(0x0, 0x1, 0x4, 0x5));
    CAPTURE(int{kept});
    CHECK(rasm::rhino::flag_set_of<Flag::Near, Flag::Far>(kept) == std::expected<std::uint8_t, Refusal>{kept});
}

TEST_CASE("flag_set_of refuses a mask holding any bit outside its flags", "[enumerations]") {
    const auto foreign = static_cast<std::uint8_t>(GENERATE(0x2, 0x10, 0x15, 0xFF));
    CAPTURE(int{foreign});
    CHECK(rasm::rhino::flag_set_of<Flag::Near, Flag::Far>(foreign).error_or(Refusal::Declined) == Refusal::Invalid);
}

TEST_CASE("has_flag reads one flag of a mask and flag_of writes it", "[enumerations]") {
    CHECK(rasm::rhino::has_flag(std::uint8_t{0x14U}, Flag::Far));
    CHECK_FALSE(rasm::rhino::has_flag(std::uint8_t{0x14U}, Flag::Near));
    CHECK(rasm::rhino::flag_of(true, Flag::Outside) == 0x10U);
    CHECK(rasm::rhino::flag_of(false, Flag::Outside) == 0x0U);
}

// --- [SCALARS]

TEST_CASE("positive keeps finite values above zero", "[scalars]") {
    const double kept = GENERATE(std::numeric_limits<double>::denorm_min(), 1e-300, 0.5, 1.0, std::numeric_limits<double>::max());
    CAPTURE(kept);
    CHECK(rasm::rhino::positive(kept) == std::expected<double, Refusal>{kept});
}

TEST_CASE("positive refuses zero and below as Outside and non-finite values as Invalid", "[scalars]") {
    const auto [value, refusal] = GENERATE(table<double, Refusal>({
        {0.0, Refusal::Outside},
        {-0.0, Refusal::Outside},
        {-std::numeric_limits<double>::denorm_min(), Refusal::Outside},
        {-3.0, Refusal::Outside},
        {std::numeric_limits<double>::infinity(), Refusal::Invalid},
        {-std::numeric_limits<double>::infinity(), Refusal::Invalid},
        {std::numeric_limits<double>::quiet_NaN(), Refusal::Invalid},
    }));
    CAPTURE(value);
    CHECK(rasm::rhino::positive(value).error_or(Refusal::Declined) == refusal);
}

}
