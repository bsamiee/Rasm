#include "program.h"

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <exception>
#include <expected>
#include <functional>
#include <limits>
#include <memory>
#include <new>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include <exprtk.hpp>

#include "data/expressions/interface_digest.h"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::Overloaded;
using data::outcomes::require;
using data::outcomes::text_of;

namespace data::expressions {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FAILURES]

struct Diagnostic {
    expression_fault fault{expression_fault_unknown};
    std::size_t offset{};
    std::size_t line{};
    std::size_t column{};
    std::string token{};
    std::string message{};
};

struct Failure {
    expression_status status{expression_status_failed};
    std::vector<Diagnostic> diagnostics{};
};

// --- [SETTINGS]

struct Compile_option {
    expression_feature_flags feature;
    std::size_t option;
    bool enables;
};

struct Grammar_group {
    expression_feature_flags feature;
    exprtk::parser<double>::settings_store& (exprtk::parser<double>::settings_store::*disable)();
};

// --- [SYMBOLS]

struct Symbol {
    std::string name;
    expression_kind kind;
    std::size_t extent{};
    bool assigned{};
    std::variant<std::monostate, std::reference_wrapper<double>, std::reference_wrapper<std::string>, std::span<double>> slot{};
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr expression_symbol_table empty_table{};

constexpr std::array compile_options{
    Compile_option{.feature = expression_feature_flags_replacer, .option = exprtk::parser<double>::settings_store::e_replacer, .enables = true},
    Compile_option{.feature = expression_feature_flags_joiner, .option = exprtk::parser<double>::settings_store::e_joiner, .enables = true},
    Compile_option{.feature = expression_feature_flags_numeric_check, .option = exprtk::parser<double>::settings_store::e_numeric_check, .enables = true},
    Compile_option{.feature = expression_feature_flags_bracket_check, .option = exprtk::parser<double>::settings_store::e_bracket_check, .enables = true},
    Compile_option{.feature = expression_feature_flags_sequence_check, .option = exprtk::parser<double>::settings_store::e_sequence_check, .enables = true},
    Compile_option{.feature = expression_feature_flags_commutative_check, .option = exprtk::parser<double>::settings_store::e_commutative_check, .enables = true},
    Compile_option{.feature = expression_feature_flags_strength_reduction, .option = exprtk::parser<double>::settings_store::e_strength_reduction, .enables = true},
    Compile_option{.feature = expression_feature_flags_local_variables, .option = exprtk::parser<double>::settings_store::e_disable_vardef, .enables = false},
    Compile_option{.feature = expression_feature_flags_bare_return, .option = exprtk::parser<double>::settings_store::e_disable_zero_return, .enables = false},
    Compile_option{.feature = expression_feature_flags_reserved_resolution, .option = exprtk::parser<double>::settings_store::e_disable_usr_on_rsrvd, .enables = false}
};

constexpr std::array<std::size_t, 3> collection_options{
    exprtk::parser<double>::settings_store::e_collect_vars, exprtk::parser<double>::settings_store::e_collect_funcs, exprtk::parser<double>::settings_store::e_collect_assings
};

constexpr std::array grammar_groups{
    Grammar_group{.feature = expression_feature_flags_base_functions, .disable = &exprtk::parser<double>::settings_store::disable_all_base_functions},
    Grammar_group{.feature = expression_feature_flags_control_structures, .disable = &exprtk::parser<double>::settings_store::disable_all_control_structures},
    Grammar_group{.feature = expression_feature_flags_logic_operators, .disable = &exprtk::parser<double>::settings_store::disable_all_logic_ops},
    Grammar_group{.feature = expression_feature_flags_arithmetic_operators, .disable = &exprtk::parser<double>::settings_store::disable_all_arithmetic_ops},
    Grammar_group{.feature = expression_feature_flags_assignment_operators, .disable = &exprtk::parser<double>::settings_store::disable_all_assignment_ops},
    Grammar_group{.feature = expression_feature_flags_inequality_operators, .disable = &exprtk::parser<double>::settings_store::disable_all_inequality_ops}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [OUTCOMES]

template <typename Pointer>
constexpr auto filled(Pointer _Nullable found) noexcept -> std::optional<Pointer> {
    return found != nullptr ? std::optional<Pointer>{found} : std::nullopt;
}

template <typename Value>
constexpr auto when(bool holds, Value& value [[clang::lifetimebound]]) noexcept -> std::optional<Value&> {
    return holds ? std::optional<Value&>{value} : std::nullopt;
}

auto refusal(expression_status status, std::string_view token, std::string_view message) -> std::unexpected<Failure> {
    return std::unexpected{Failure{.status = status, .diagnostics = {Diagnostic{.token = std::string{token}, .message = std::string{message}}}}};
}

template <std::invocable Work, std::invocable<std::string_view> Refuse>
auto contained(Work work, Refuse refuse) noexcept -> std::invoke_result_t<Work> try {
    return std::invoke(std::move(work));
} catch (const std::bad_alloc&) {
    return std::unexpected{Failure{.status = expression_status_out_of_memory}};
} catch (const std::exception& caught) {
    return std::unexpected{std::invoke(refuse, std::string_view{caught.what()})};
} catch (...) {
    return std::unexpected{std::invoke(refuse, std::string_view{})};
}

// --- [DIAGNOSTICS]

constexpr auto fault_of(exprtk::parser_error::error_mode mode) noexcept -> expression_fault {
    switch (mode) {
    case exprtk::parser_error::e_unknown:
        return expression_fault_unknown;
    case exprtk::parser_error::e_syntax:
        return expression_fault_syntax;
    case exprtk::parser_error::e_token:
        return expression_fault_token;
    case exprtk::parser_error::e_numeric:
        return expression_fault_numeric;
    case exprtk::parser_error::e_symtab:
        return expression_fault_symbol;
    case exprtk::parser_error::e_lexer:
        return expression_fault_lexer;
    case exprtk::parser_error::e_synthesis:
        return expression_fault_synthesis;
    case exprtk::parser_error::e_helper:
        return expression_fault_helper;
    case exprtk::parser_error::e_parser:
        return expression_fault_parser;
    }
    __builtin_verbose_trap("expressions", "the compiler reported an error class outside its enumeration");
}

auto diagnostic_of(exprtk::parser_error::type error, const std::string& source) -> Diagnostic {
    const bool placed = exprtk::parser_error::update_error(error, source);
    return {
        .fault = fault_of(error.mode),
        .offset = placed ? error.token.position : source.size(),
        .line = error.line_no,
        .column = error.column_no,
        .token = std::move(error.token.value),
        .message = std::move(error.diagnostic)
    };
}

auto diagnostic_of(const exprtk::assert_check::assert_context& context, const std::string& source) -> Diagnostic {
    exprtk::parser_error::type error;
    error.token.position = context.offet;
    error.token.value = context.condition;
    error.diagnostic = context.message;
    return diagnostic_of(std::move(error), source);
}

// --- [SETTINGS]

constexpr auto options_of(std::uint32_t features) noexcept -> std::size_t {
    return std::ranges::fold_left(compile_options, std::ranges::fold_left(collection_options, 0UZ, std::bit_or{}), [=](std::size_t word, const Compile_option& row) {
        return ((features & row.feature) != 0U) == row.enables ? word | row.option : word;
    });
}

// --- [FRAMES]

auto returned_value(const exprtk::type_store<double>& store, std::size_t place) -> expression_value {
    switch (store.type) {
    case exprtk::type_store<double>::e_unknown:
        return {.symbol = place, .kind = expression_kind_none};
    case exprtk::type_store<double>::e_scalar:
        return {.symbol = place, .scalar = exprtk::type_store<double>::scalar_view{store}(), .kind = expression_kind_scalar};
    case exprtk::type_store<double>::e_vector:
        return {.symbol = place, .elements = store.vec_data, .count = store.size, .kind = expression_kind_vector};
    case exprtk::type_store<double>::e_string:
        return {.symbol = place, .bytes = store.data, .size = store.size, .kind = expression_kind_string};
    }
    __builtin_verbose_trap("expressions", "a return statement gave a value outside the kinds the language has");
}

auto held_value(const Symbol& symbol, std::size_t place) -> std::expected<expression_value, Failure> {
    return symbol.slot.visit(Overloaded{
        [&](std::monostate) -> std::expected<expression_value, Failure> { return refusal(expression_status_invalid, symbol.name, "a constant or function holds no value to read"); },
        [&](std::reference_wrapper<double> scalar) -> std::expected<expression_value, Failure> { return expression_value{.symbol = place, .scalar = scalar.get(), .kind = expression_kind_scalar}; },
        [&](std::reference_wrapper<std::string> text) -> std::expected<expression_value, Failure> {
            return expression_value{.symbol = place, .bytes = text.get().data(), .size = text.get().size(), .kind = expression_kind_string};
        },
        [&](std::span<double> row) -> std::expected<expression_value, Failure> {
            return expression_value{.symbol = place, .elements = row.data(), .count = row.size(), .kind = expression_kind_vector};
        }
    });
}

auto given_value(const Symbol& symbol, const expression_value& value) -> std::expected<void, Failure> {
    const auto refuse = [&] { return refusal(expression_status_invalid, symbol.name, "the value is of another kind or length than its symbol"); };
    return symbol.slot.visit(Overloaded{
        [&](std::monostate) -> std::expected<void, Failure> { return refuse(); },
        [&](std::reference_wrapper<double> scalar) { return require(value.kind == expression_kind_scalar, refuse).transform([&] { scalar.get() = value.scalar; }); },
        [&](std::reference_wrapper<std::string> text) {
            return require(value.kind == expression_kind_string && (value.bytes != nullptr || value.size == 0U), refuse).transform([&] {
                text.get().assign_range(borrowed(static_cast<const char*>(value.bytes), value.size));
            });
        },
        [&](std::span<double> row) {
            return require(value.kind == expression_kind_vector && value.elements != nullptr && value.count == row.size(), refuse).transform([&] {
                std::ranges::copy(borrowed(value.elements, value.count), row.begin());
            });
        }
    });
}

// --- [CHECKS]

struct Loop_check final : exprtk::loop_runtime_check {
    bool raised{};

    auto handle_runtime_violation(const violation_context& context) -> void override {
        raised = true;
        exprtk::loop_runtime_check::handle_runtime_violation(context);
    }
};

struct Bounds_check final : exprtk::vector_access_runtime_check {
    bool raised{};

    auto handle_runtime_violation(violation_context& context) -> bool override {
        raised = true;
        return exprtk::vector_access_runtime_check::handle_runtime_violation(context);
    }
};

struct Assert_check final : exprtk::assert_check {
    std::vector<assert_context> failed{};

    auto handle_assert(const assert_context& context) -> void override {
        std::ranges::for_each(when(failed.empty(), failed), [&](std::vector<assert_context>& first) { first.push_back(context); });
    }
};

struct Compilation_budget final : exprtk::compilation_check {
    explicit Compilation_budget(std::size_t steps)
        : left{steps} {}

    std::size_t left;

    auto continue_compilation(compilation_context& context) -> bool override {
        const bool more = left != 0U;
        left -= more ? 1U : 0U;
        context.error_message = more ? std::string{} : std::string{"the source holds more subexpressions than its settings allow"};
        return more;
    }
};

// --- [SYMBOL_SOURCES]

class Resolver final : public exprtk::parser<double>::unknown_symbol_resolver {
public:
    explicit Resolver(const expression_symbol_table& table)
        : unknown_symbol_resolver{e_usrmode_extended}, table_{table} {}

    using unknown_symbol_resolver::process;

    auto process(const std::string& name, exprtk::symbol_table<double>& symbols, std::string&) -> bool override {
        const auto asked = [&](expression_kind (*resolve)(void* _Nullable, const char*)) { return resolve(table_.context, name.c_str()); };
        const auto kind = filled(table_.resolve).transform(asked).value_or(expression_kind_none);
        return kind == expression_kind_scalar ? symbols.create_variable(name) : kind == expression_kind_string && symbols.create_stringvar(name);
    }

private:
    expression_symbol_table table_;
};

class Function final : public exprtk::ivararg_function<double> {
public:
    explicit Function(const expression_function& row)
        : row_{row} {
        min_num_args() = row.least;
        max_num_args() = row.most;
        allow_zero_parameters() = row.least == 0U;
        has_side_effects() = row.pure == 0U;
    }

    Function(Function&&) = delete("the compiled tree holds its address");

    ~Function() override {
        std::ranges::for_each(filled(row_.released), [&](void (*release)(void* _Nullable)) { release(row_.context); });
    }

    auto name() const -> std::string { return std::string{text_of(row_.name)}; }

    auto operator()(const std::vector<double>& arguments) -> double override { return row_.on(row_.context, arguments.data(), arguments.size()); }

private:
    expression_function row_;
};

// --- [PROGRAMS]

class Program {
public:
    Program(std::string source, std::span<const expression_function> functions, const expression_settings& settings)
        : source_{std::move(source)},
          settings_{settings},
          functions_(functions | std::views::transform([](const expression_function& row) static { return std::make_unique<Function>(row); }) | std::ranges::to<std::vector>()) {
        loops_.loop_set = exprtk::loop_runtime_check::e_all_loops;
        loops_.max_loop_iterations = settings.iterations != 0U ? settings.iterations : std::numeric_limits<std::uint64_t>::max();
    }

    Program(Program&&) = delete("the compiled tree holds the addresses of its checks, functions and vectors");

    auto compile(const expression_symbol_table& table) -> std::expected<void, Failure> {
        return declare(table).and_then([&] { return parse(table); });
    }

    auto symbols() const noexcept [[clang::lifetimebound]] -> std::span<const expression_symbol> { return listed_; }

    auto evaluate(std::span<const expression_value> frame) -> std::expected<expression_result, Failure> {
        const auto give = [&](const expression_value& value) -> std::expected<void, Failure> { return value.symbol < symbols_.size() ? given_value(symbols_[value.symbol], value) : unlisted(); };
        return each(frame, give).and_then([&] { return run(); });
    }

    auto read(std::span<expression_value> values) const -> std::expected<void, Failure> {
        const auto take = [&](expression_value& value) -> std::expected<void, Failure> {
            const std::expected<expression_value, Failure> found = value.symbol < symbols_.size() ? held_value(symbols_[value.symbol], value.symbol) : unlisted();
            return found.transform([&](const expression_value& held) { value = held; });
        };
        return each(values, take);
    }

private:
    static auto unlisted() -> std::unexpected<Failure> { return refusal(expression_status_invalid, {}, "a value names no symbol the program lists"); }

    auto has(expression_feature_flags feature) const noexcept -> bool { return (settings_.features & feature) != 0U; }

    auto declare(const expression_symbol_table& table) -> std::expected<void, Failure> {
        struct Declaration {
            expression_kind kind;
            bool (*create)(Program&, const expression_symbol&);
        };

        constexpr std::array declarations{
            Declaration{.kind = expression_kind_scalar, .create = [](Program& program, const expression_symbol& row) static { return program.names_.create_variable(row.name); }},
            Declaration{.kind = expression_kind_string, .create = [](Program& program, const expression_symbol& row) static { return program.names_.create_stringvar(row.name); }},
            Declaration{.kind = expression_kind_vector, .create = [](Program& program, const expression_symbol& row) static {
                            return row.extent != 0U && program.names_.add_vector(row.name, program.vectors_.emplace_back(row.extent).data(), row.extent);
                        }}
        };
        const auto declared = [](bool done, std::string_view name) static {
            return require(done, [&] { return refusal(expression_status_invalid, name, "the name is malformed, reserved by the language, declared twice or of a kind no caller declares"); });
        };
        const auto variable = [&](const expression_symbol& row) {
            const bool created = data::outcomes::find(declarations, row.kind, &Declaration::kind).transform([&](const Declaration& how) { return how.create(*this, row); }).value_or(false);
            return declared(created, text_of(row.name));
        };
        const auto constant = [&](const expression_constant& row) { return declared(names_.add_constant(row.name, row.value), text_of(row.name)); };
        const auto function = [&](const std::unique_ptr<Function>& made) { return declared(names_.add_function(made->name(), *made), made->name()); };
        return declared(!has(expression_feature_flags_constants) || names_.add_constants(), "pi")
            .and_then([&] { return each(borrowed(table.constants, table.constant_count), constant); })
            .and_then([&] { return each(borrowed(table.symbols, table.symbol_count), variable); })
            .and_then([&] { return each(functions_, function); });
    }

    auto parse(const expression_symbol_table& table) -> std::expected<void, Failure> {
        exprtk::parser<double>::settings_store store{options_of(settings_.features)};
        std::ranges::for_each(
            grammar_groups | std::views::filter([&](const Grammar_group& group) { return !has(group.feature); }), [&](const Grammar_group& group) { std::invoke(group.disable, store); });
        store.set_max_stack_depth(settings_.stack_depth != 0U ? settings_.stack_depth : store.max_stack_depth());
        store.set_max_node_depth(settings_.node_depth != 0U ? settings_.node_depth : store.max_node_depth());
        store.set_max_local_vector_size(settings_.vector_size != 0U ? settings_.vector_size : store.max_local_vector_size());
        exprtk::parser<double> parser{store};
        Resolver resolver{table};
        Compilation_budget budget{settings_.compilation};
        parser.register_loop_runtime_check(loops_);
        std::ranges::for_each(when(has(expression_feature_flags_vector_bounds), bounds_), [&](Bounds_check& check) { parser.register_vector_access_runtime_check(check); });
        std::ranges::for_each(when(has(expression_feature_flags_assertions), asserts_), [&](Assert_check& check) { parser.register_assert_check(check); });
        std::ranges::for_each(when(table.resolve != nullptr, resolver), [&](Resolver& found) { parser.enable_unknown_symbol_resolver(found); });
        std::ranges::for_each(when(settings_.compilation != 0U, budget), [&](Compilation_budget& check) { parser.register_compilation_timeout_check(check); });
        const auto refused = [&] {
            return std::unexpected{Failure{.status = expression_status_malformed, .diagnostics = std::views::indices(parser.error_count()) | std::views::transform([&](std::size_t index) {
                                               return diagnostic_of(parser.get_error(index), source_);
                                           }) | std::ranges::to<std::vector>()}};
        };
        return require(tree_.register_symbol_table(names_) && parser.compile(source_, tree_), refused).transform([&] { list(parser.dec()); });
    }

    auto list(exprtk::parser<double>::dependent_entity_collector& found) -> void {
        std::vector<exprtk::parser<double>::dependent_entity_collector::symbol_t> used;
        std::vector<exprtk::parser<double>::dependent_entity_collector::symbol_t> written;
        found.symbols(used);
        found.assignment_symbols(written);
        returns_ = found.return_present();
        symbols_ = used
                   | std::views::transform([&](const auto& entry) { return symbol_of(entry.first, entry.second, std::ranges::contains(written, entry)); })
                   | std::views::join
                   | std::ranges::to<std::vector>();
        listed_ = symbols_ | std::views::transform([](const Symbol& symbol) static {
            return expression_symbol{.name = symbol.name.c_str(), .extent = symbol.extent, .kind = symbol.kind, .assigned = symbol.assigned ? 1U : 0U};
        }) | std::ranges::to<std::vector>();
    }

    auto symbol_of(const std::string& name, exprtk::parser<double>::symbol_type type, bool assigned) -> std::optional<Symbol> {
        const auto fixed = [&](expression_kind kind) { return Symbol{.name = name, .kind = kind, .assigned = assigned}; };
        const auto row = [&](std::span<double> elements) { return Symbol{.name = name, .kind = expression_kind_vector, .extent = elements.size(), .assigned = assigned, .slot = elements}; };
        switch (type) {
        case exprtk::parser<double>::e_st_variable:
            return names_.is_constant_node(name) ? fixed(expression_kind_constant)
                                                 : Symbol{.name = name, .kind = expression_kind_scalar, .assigned = assigned, .slot = std::ref(names_.variable_ref(name))};
        case exprtk::parser<double>::e_st_string:
            return Symbol{.name = name, .kind = expression_kind_string, .assigned = assigned, .slot = std::ref(names_.stringvar_ref(name))};
        case exprtk::parser<double>::e_st_vector:
            return borrowed(names_.get_vector(name)).transform([&](const auto& holder) { return row(borrowed(holder.data(), holder.size())); });
        case exprtk::parser<double>::e_st_function:
            return fixed(expression_kind_function);
        case exprtk::parser<double>::e_st_unknown:
        case exprtk::parser<double>::e_st_vecelem:
        case exprtk::parser<double>::e_st_local_variable:
        case exprtk::parser<double>::e_st_local_vector:
        case exprtk::parser<double>::e_st_local_string:
            return std::nullopt;
        }
        __builtin_verbose_trap("expressions", "the compiler listed a symbol of a type outside its enumeration");
    }

    auto run() -> std::expected<expression_result, Failure> {
        loops_.raised = false;
        bounds_.raised = false;
        asserts_.failed.clear();
        const auto raised = [&](std::string_view said) {
            const auto status = loops_.raised ? expression_status_limited : bounds_.raised ? expression_status_out_of_range : expression_status_failed;
            return Failure{.status = status, .diagnostics = {Diagnostic{.offset = source_.size(), .message = std::string{said}}}};
        };
        const auto asserted = [&] {
            return std::unexpected{Failure{.status = expression_status_asserted, .diagnostics = asserts_.failed | std::views::transform([&](const exprtk::assert_check::assert_context& context) {
                                               return diagnostic_of(context, source_);
                                           }) | std::ranges::to<std::vector>()}};
        };
        return contained([&] -> std::expected<double, Failure> { return tree_.value(); }, raised).and_then([&](double value) {
            return require(asserts_.failed.empty(), asserted).transform([&] { return collected(value); });
        });
    }

    auto collected(double value) -> expression_result {
        const auto& results = tree_.results();
        returned_.assign_range(std::views::indices(results.count()) | std::views::transform([&](std::size_t place) { return returned_value(results[place], place); }));
        return {.values = returned_.data(), .count = returned_.size(), .value = value, .returned = returns_ && tree_.return_invoked() ? 1U : 0U};
    }

    std::string source_;
    expression_settings settings_;
    std::vector<std::unique_ptr<Function>> functions_;
    std::vector<std::vector<double>> vectors_{};
    Loop_check loops_{};
    Bounds_check bounds_{};
    Assert_check asserts_{};
    exprtk::symbol_table<double> names_{};
    exprtk::expression<double> tree_{};
    std::vector<Symbol> symbols_{};
    std::vector<expression_symbol> listed_{};
    std::vector<expression_value> returned_{};
    bool returns_{};
};

}

}

// --- [INTERFACE]

struct expression_error {
    explicit expression_error(data::expressions::Failure failure)
        : held{std::move(failure)}, rows{held.diagnostics | std::views::transform([](const data::expressions::Diagnostic& found) static {
              return expression_diagnostic{.fault = found.fault, .offset = found.offset, .line = found.line, .column = found.column, .token = found.token.c_str(), .message = found.message.c_str()};
          }) | std::ranges::to<std::vector>()} {}

    expression_error(expression_error&&) = delete("its rows point into the diagnostics it holds");

    data::expressions::Failure held;
    std::vector<expression_diagnostic> rows;
};

struct expression_program {
    expression_program(std::string source, std::span<const expression_function> functions, const expression_settings& settings)
        : held{std::move(source), functions, settings} {}

    data::expressions::Program held;
};

namespace {

template <std::invocable Operation>
auto answered(expression_error* _Nullable* _Nullable error, Operation operation) noexcept -> expression_status {
    const auto failed = [](std::string_view said) static {
        return data::expressions::Failure{.status = expression_status_failed, .diagnostics = {data::expressions::Diagnostic{.message = std::string{said}}}};
    };
    const auto kept = [&](data::expressions::Failure failure) {
        const auto status = failure.status;
        const auto keep = [&] -> std::expected<expression_status, data::expressions::Failure> {
            std::ranges::for_each(borrowed(error), [&](expression_error* _Nullable& slot) { slot = std::make_unique<expression_error>(std::move(failure)).release(); });
            return status;
        };
        return data::expressions::contained(keep, failed).value_or(expression_status_out_of_memory);
    };
    std::ranges::for_each(borrowed(error), [](expression_error* _Nullable& slot) static { slot = nullptr; });
    return data::expressions::contained(std::move(operation), failed).transform_error(kept).error_or(expression_status_done);
}

}

auto expression_error_diagnostics_read(const expression_error* error, const expression_diagnostic* _Nullable* _Nonnull diagnostics, size_t* count) noexcept -> void {
    *diagnostics = error->rows.data();
    *count = error->rows.size();
}

auto expression_error_destroy(expression_error* _Nullable error) noexcept -> void { const std::unique_ptr<expression_error> owned{error}; }

auto expression_program_create(const void* _Nullable text [[clang::noescape]],
    size_t size,
    const expression_symbol_table* _Nullable table,
    const expression_settings* settings,
    expression_program* _Nullable* _Nonnull program,
    expression_error* _Nullable* _Nullable error) noexcept -> expression_status {
    *program = nullptr;
    return answered(error, [&] {
        const auto& names = table != nullptr ? *table : data::expressions::empty_table;
        auto made = std::make_unique<expression_program>(std::string{std::from_range, borrowed(static_cast<const char*>(text), size)}, borrowed(names.functions, names.function_count), *settings);
        return made->held.compile(names).transform([&] { *program = made.release(); });
    });
}

auto expression_program_symbols_read(const expression_program* program, const expression_symbol* _Nullable* _Nonnull symbols, size_t* count) noexcept -> void {
    const auto listed = program->held.symbols();
    *symbols = listed.data();
    *count = listed.size();
}

auto expression_program_evaluate(
    expression_program* program, const expression_value* _Nullable values [[clang::noescape]], size_t count, expression_result* result, expression_error* _Nullable* _Nullable error) noexcept
    -> expression_status {
    return answered(error, [&] { return program->held.evaluate(borrowed(values, count)).transform([&](const expression_result& found) { *result = found; }); });
}

auto expression_program_values_read(expression_program* program, expression_value* _Nullable values [[clang::noescape]], size_t count) noexcept -> expression_status {
    return answered(nullptr, [&] { return program->held.read(borrowed(values, count)); });
}

auto expression_program_destroy(expression_program* _Nullable program) noexcept -> void { const std::unique_ptr<expression_program> owned{program}; }

auto expression_interface_verify(std::uint64_t digest) noexcept -> expression_status { return digest == expressions_interface_digest ? expression_status_done : expression_status_unsupported; }

auto expression_interface_read() noexcept -> const expression_interface* {
#define EXPRESSION_ADDRESS(name) .name = expression_##name,
    static constexpr expression_interface functions{EXPRESSION_OPERATIONS(EXPRESSION_ADDRESS)};
#undef EXPRESSION_ADDRESS
    return &functions;
}

#pragma clang assume_nonnull end
