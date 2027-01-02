#include <algorithm>
#include <array>
#include <cmath>
#include <cstddef>
#include <functional>
#include <iterator>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <catch2/catch_test_macros.hpp>
#include <catch2/matchers/catch_matchers.hpp>
#include <catch2/matchers/catch_matchers_floating_point.hpp>

#include "data/expressions/interface_digest.h"
#include "data/expressions/program.h"
#include "data/outcomes/borrowed.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

struct Refusal {
    expression_fault fault;
    std::size_t offset;
    std::size_t line;
    std::size_t column;
    std::string token;
    std::string message;
};

struct Compiled {
    expression_status status;
    std::unique_ptr<expression_program, std::constant_wrapper<expression_program_destroy>> program;
    std::vector<Refusal> refusals;
};

struct Evaluated {
    expression_status status;
    double value;
    bool returned;
    std::vector<double> numbers;
    std::vector<std::string> texts;
};

// --- [FIXTURES] ------------------------------------------------------------------------

constexpr expression_settings guarded{
    .iterations = 100U, .features = static_cast<expression_feature_flags>(expression_feature_flags_language | expression_feature_flags_constants | expression_feature_flags_vector_bounds)
};

constexpr auto suffixed = [](void* _Nullable, const char* name) static -> expression_kind { return std::string_view{name}.ends_with("_string") ? expression_kind_string : expression_kind_scalar; };

constexpr expression_symbol_table resolving{.resolve = suffixed};

auto compiled(std::string_view source, const expression_symbol_table& table = resolving, const expression_settings& settings = guarded) -> Compiled {
    std::unique_ptr<expression_program, std::constant_wrapper<expression_program_destroy>> program;
    std::unique_ptr<expression_error, std::constant_wrapper<expression_error_destroy>> error;
    const auto status = expression_program_create(source.data(), source.size(), &table, &settings, std::out_ptr(program), std::out_ptr(error));
    const auto read = [&] {
        const expression_diagnostic* rows{};
        std::size_t count{};
        expression_error_diagnostics_read(error.get(), &rows, &count);
        return borrowed(rows, count) | std::views::transform([](const expression_diagnostic& row) static {
            return Refusal{.fault = row.fault, .offset = row.offset, .line = row.line, .column = row.column, .token = row.token, .message = row.message};
        }) | std::ranges::to<std::vector>();
    };
    auto refusals = error ? read() : std::vector<Refusal>{};
    return {.status = status, .program = std::move(program), .refusals = std::move(refusals)};
}

auto listed(const Compiled& made) -> std::span<const expression_symbol> {
    const expression_symbol* rows{};
    std::size_t count{};
    expression_program_symbols_read(made.program.get(), &rows, &count);
    return borrowed(rows, count);
}

auto place(const Compiled& made, std::string_view name) -> std::size_t {
    const auto rows = listed(made);
    return static_cast<std::size_t>(std::ranges::distance(rows.begin(), std::ranges::find(rows, name, [](const expression_symbol& row) static { return std::string_view{row.name}; })));
}

auto number(const Compiled& made, std::string_view name, double value) -> expression_value { return {.symbol = place(made, name), .scalar = value, .kind = expression_kind_scalar}; }

auto text(const Compiled& made, std::string_view name, std::string_view value) -> expression_value {
    return {.symbol = place(made, name), .bytes = value.data(), .size = value.size(), .kind = expression_kind_string};
}

auto row(const Compiled& made, std::string_view name, std::span<const double> values) -> expression_value {
    return {.symbol = place(made, name), .elements = values.data(), .count = values.size(), .kind = expression_kind_vector};
}

auto evaluated(const Compiled& made, std::span<const expression_value> frame = {}) -> Evaluated {
    expression_result result{};
    const auto status = expression_program_evaluate(made.program.get(), frame.data(), frame.size(), &result, nullptr);
    const auto values = borrowed(result.values, result.count);
    const auto of = [](expression_kind kind) { return std::views::filter([kind](const expression_value& value) { return value.kind == kind; }); };
    return {
        .status = status,
        .value = result.value,
        .returned = result.returned != 0U,
        .numbers = values | of(expression_kind_scalar) | std::views::transform([](const expression_value& value) static { return value.scalar; }) | std::ranges::to<std::vector>(),
        .texts = values | of(expression_kind_string) | std::views::transform([](const expression_value& value) static {
            return std::string{std::from_range, borrowed(static_cast<const char*>(value.bytes), value.size)};
        }) | std::ranges::to<std::vector>()
    };
}

}

// --- [TESTS] ---------------------------------------------------------------------------

TEST_CASE("a source compiles once and answers for each frame of values", "[expressions]") {
    const auto made = compiled("cos(radian) * delta_magnitude");
    REQUIRE(made.status == expression_status_done);
    const auto names = listed(made) | std::views::transform([](const expression_symbol& symbol) static { return std::string_view{symbol.name}; }) | std::ranges::to<std::vector>();
    const auto kinds = listed(made) | std::views::transform([](const expression_symbol& symbol) static { return symbol.kind; }) | std::ranges::to<std::vector>();
    CHECK(names == std::vector<std::string_view>{"cos", "delta_magnitude", "radian"});
    CHECK(kinds == std::vector{expression_kind_function, expression_kind_scalar, expression_kind_scalar});
    const std::array first{number(made, "radian", 0.78539816339), number(made, "delta_magnitude", 3.5)};
    const std::array second{number(made, "delta_magnitude", 7.0)};
    CHECK_THAT(evaluated(made, first).value, Catch::Matchers::WithinAbs(2.47487, 1.0e-5));
    CHECK_THAT(evaluated(made, second).value, Catch::Matchers::WithinAbs(4.94975, 1.0e-5));
}

TEST_CASE("a name the table lacks is undefined without a resolver and a variable at zero with one", "[expressions]") {
    const auto refused = compiled("x + 2", expression_symbol_table{});
    REQUIRE(refused.status == expression_status_malformed);
    REQUIRE(refused.program == nullptr);
    REQUIRE(!refused.refusals.empty());
    CHECK(refused.refusals.front().fault == expression_fault_syntax);
    CHECK(refused.refusals.front().offset == 0U);
    CHECK(refused.refusals.front().token == "x");
    CHECK(refused.refusals.front().message.contains("Undefined symbol"));
    CHECK_THAT(evaluated(compiled("x + 2")).value, Catch::Matchers::WithinAbs(2.0, 0.0));
}

TEST_CASE("a resolver decides which names are text, and text compares by wildcard", "[expressions]") {
    const auto made = compiled("example_string like 'hello*'");
    REQUIRE(made.status == expression_status_done);
    CHECK(listed(made)[place(made, "example_string")].kind == expression_kind_string);
    const std::array greeted{text(made, "example_string", "hello world")};
    const std::array cleared{text(made, "example_string", "")};
    CHECK_THAT(evaluated(made).value, Catch::Matchers::WithinAbs(0.0, 0.0));
    CHECK_THAT(evaluated(made, greeted).value, Catch::Matchers::WithinAbs(1.0, 0.0));
    CHECK_THAT(evaluated(made, cleared).value, Catch::Matchers::WithinAbs(0.0, 0.0));
    const std::array mistyped{number(made, "example_string", 1.0)};
    CHECK(evaluated(made, mistyped).status == expression_status_invalid);
}

TEST_CASE("a malformed source is refused at the token that breaks it", "[expressions]") {
    const auto open = compiled("cos(");
    CHECK(open.status == expression_status_malformed);
    CHECK(!open.refusals.empty());
    const auto doubled = compiled("var m := 3;\nm * * 2");
    REQUIRE(doubled.status == expression_status_malformed);
    REQUIRE(!doubled.refusals.empty());
    CHECK(doubled.refusals.front().fault == expression_fault_token);
    CHECK(doubled.refusals.front().offset == 14U);
    CHECK(doubled.refusals.front().line == 1U);
    CHECK(doubled.refusals.front().column == 2U);
    CHECK(doubled.refusals.front().token == "*");
    CHECK(compiled("").status == expression_status_malformed);
}

TEST_CASE("statements, variables of the expression itself and conditions give the value of the last statement", "[expressions]") {
    CHECK_THAT(evaluated(compiled("var m := 3; m * 2")).value, Catch::Matchers::WithinAbs(6.0, 0.0));
    const auto formula =
        compiled("var m := 0; if (abs(cos(radian)) < abs(sin(radian))) { if (continued_movement == false) { m := delta_magnitude; } else { m := absolute_magnitude * 0.1; }; }; sin(radian) * m;");
    REQUIRE(formula.status == expression_status_done);
    CHECK_THAT(evaluated(formula).value, Catch::Matchers::WithinAbs(0.0, 0.0));
    const std::array tilted{number(formula, "radian", 1.5707963267948966), number(formula, "delta_magnitude", 4.0)};
    CHECK_THAT(evaluated(formula, tilted).value, Catch::Matchers::WithinAbs(4.0, 1.0e-9));
}

TEST_CASE("a loop past its iterations ends the run, and an expression with no real value gives no number", "[expressions]") {
    const auto endless = compiled("var x := 0; while (x < 1) { x -= 1; }; x;");
    REQUIRE(endless.status == expression_status_done);
    CHECK(evaluated(endless).status == expression_status_limited);
    const auto counted = compiled("var x := 0; while (x < 100) { x += 1; }; x;");
    CHECK_THAT(evaluated(counted).value, Catch::Matchers::WithinAbs(100.0, 0.0));
    const auto undefined = evaluated(compiled("0 / 0"));
    CHECK(undefined.status == expression_status_done);
    CHECK(std::isnan(undefined.value));
}

TEST_CASE("constants are fixed when the program is compiled and take no value", "[expressions]") {
    constexpr std::array rows{expression_constant{.name = "dozen", .value = 12.0}};
    const auto made = compiled("pi * 2 + dozen", expression_symbol_table{.constants = rows.data(), .constant_count = rows.size()});
    REQUIRE(made.status == expression_status_done);
    CHECK(listed(made)[place(made, "pi")].kind == expression_kind_constant);
    CHECK_THAT(evaluated(made).value, Catch::Matchers::WithinAbs(18.283185307179586, 1.0e-12));
    const std::array changed{number(made, "pi", 3.0)};
    CHECK(evaluated(made, changed).status == expression_status_invalid);
    CHECK(compiled("pi", expression_symbol_table{}, expression_settings_language).status == expression_status_malformed);
}

TEST_CASE("a return statement ends the run and gives its values in order", "[expressions]") {
    const auto made = compiled("if (x > 0) { return [x + 1, 'above']; }; x - 1");
    REQUIRE(made.status == expression_status_done);
    const auto below = evaluated(made);
    CHECK(!below.returned);
    CHECK_THAT(below.value, Catch::Matchers::WithinAbs(-1.0, 0.0));
    const std::array raised{number(made, "x", 2.0)};
    const auto above = evaluated(made, raised);
    CHECK(above.returned);
    CHECK(std::isnan(above.value));
    CHECK(above.numbers == std::vector{3.0});
    CHECK(above.texts == std::vector<std::string>{"above"});
}

TEST_CASE("a function of the caller takes the arguments of each call and is released with its program", "[expressions]") {
    int released{};
    const std::array functions{expression_function{
        .on = [](void* _Nullable, const double* _Nullable arguments, std::size_t count) static { return 2.0 * std::ranges::fold_left(borrowed(arguments, count), 0.0, std::plus{}); },
        .released = [](void* _Nullable context) static { std::ranges::for_each(borrowed(static_cast<int*>(context)), [](int& count) static { count += 1; }); },
        .context = &released,
        .name = "twice",
        .least = 1U,
        .most = 2U
    }};
    const expression_symbol_table table{.functions = functions.data(), .function_count = functions.size()};
    {
        const auto made = compiled("twice(4) + twice(1, 2)", table);
        REQUIRE(made.status == expression_status_done);
        CHECK_THAT(evaluated(made).value, Catch::Matchers::WithinAbs(14.0, 0.0));
        CHECK(released == 0);
    }
    CHECK(released == 1);
    CHECK(compiled("twice(1, 2, 3)", table).status == expression_status_malformed);
    CHECK(released == 2);
}

TEST_CASE("a vector takes as many numbers as it has elements, and an index outside it ends the run", "[expressions]") {
    constexpr std::array symbols{expression_symbol{.name = "v", .extent = 3U, .kind = expression_kind_vector}, expression_symbol{.name = "i", .kind = expression_kind_scalar}};
    const auto made = compiled("v[i]", expression_symbol_table{.symbols = symbols.data(), .symbol_count = symbols.size()});
    REQUIRE(made.status == expression_status_done);
    constexpr std::array held{1.0, 2.0, 3.0};
    const std::array inside{row(made, "v", held), number(made, "i", 1.0)};
    const std::array outside{number(made, "i", 5.0)};
    const std::array shorter{row(made, "v", std::span{held}.first(2UZ))};
    CHECK_THAT(evaluated(made, inside).value, Catch::Matchers::WithinAbs(2.0, 0.0));
    CHECK(evaluated(made, outside).status == expression_status_out_of_range);
    CHECK(evaluated(made, shorter).status == expression_status_invalid);
}

TEST_CASE("a declared symbol of a kind no caller declares is refused, whatever integer states it", "[expressions]") {
    constexpr std::array kinds{expression_kind_none, expression_kind_constant, expression_kind_function, static_cast<expression_kind>(99U)};
    CHECK(std::ranges::all_of(kinds, [](expression_kind kind) static {
        const std::array symbols{expression_symbol{.name = "x", .kind = kind}};
        return compiled("x", expression_symbol_table{.symbols = symbols.data(), .symbol_count = symbols.size()}).status == expression_status_invalid;
    }));
}

TEST_CASE("an assignment of the source stays in its symbol until a frame gives another value", "[expressions]") {
    const auto made = compiled("count := count + 1");
    REQUIRE(made.status == expression_status_done);
    CHECK(listed(made)[place(made, "count")].assigned == 1U);
    CHECK_THAT(evaluated(made).value, Catch::Matchers::WithinAbs(1.0, 0.0));
    CHECK_THAT(evaluated(made).value, Catch::Matchers::WithinAbs(2.0, 0.0));
    std::array read{expression_value{.symbol = place(made, "count")}};
    REQUIRE(expression_program_values_read(made.program.get(), read.data(), read.size()) == expression_status_done);
    CHECK_THAT(read.front().scalar, Catch::Matchers::WithinAbs(2.0, 0.0));
    const std::array reset{number(made, "count", 10.0)};
    CHECK_THAT(evaluated(made, reset).value, Catch::Matchers::WithinAbs(11.0, 0.0));
}

TEST_CASE("the library answers for the digest of the headers it was built from", "[expressions]") {
    CHECK(expression_interface_verify(expressions_interface_digest) == expression_status_done);
    CHECK(expression_interface_verify(expressions_interface_digest ^ 1U) == expression_status_unsupported);
    CHECK(expression_interface_read()->program_create == &expression_program_create);
}

#pragma clang assume_nonnull end
