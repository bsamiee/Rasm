#pragma once

#include <stddef.h>
#include <stdint.h>

#include "data/parameters/parameter.h"

#ifdef __cplusplus
extern "C" {
#endif

#pragma clang assume_nonnull begin

// --- [TYPES] ---------------------------------------------------------------------------

// --- [OUTCOMES]

typedef enum __attribute__((enum_extensibility(closed))) expression_status : uint32_t {
    expression_status_done,
    expression_status_invalid MEANING("An argument lies outside what the call accepts, as a name the language reserves, a name declared twice or a value of another kind than its symbol"),
    expression_status_malformed MEANING("The source does not compile. The error lists what the compiler found, in the order it found it"),
    expression_status_limited MEANING("A loop ran past the iterations its program allows"),
    expression_status_out_of_range MEANING("An index lies outside its vector"),
    expression_status_asserted MEANING("An assert statement found its condition false. The error states where it stands and what it says"),
    expression_status_out_of_memory,
    expression_status_failed MEANING("The work ended on an exception, as one a function of the caller raised"),
    expression_status_unsupported MEANING("The library was built from other headers than its caller")
} expression_status;

typedef enum __attribute__((enum_extensibility(closed))) expression_fault : uint32_t {
    expression_fault_unknown MEANING("No class the compiler names, as a fault found while the program runs"),
    expression_fault_syntax MEANING("Statements, operators or calls out of place"),
    expression_fault_token MEANING("Brackets that do not pair, a malformed number or neighbors that cannot follow each other"),
    expression_fault_numeric MEANING("A number the scalar type cannot hold"),
    expression_fault_symbol MEANING("A name that is undefined or that no symbol could be created for"),
    expression_fault_lexer MEANING("Characters that form no token"),
    expression_fault_synthesis MEANING("Operands an operator cannot join"),
    expression_fault_helper MEANING("A check run over the tokens before compiling"),
    expression_fault_parser MEANING("The compiler ended itself, as at the end of the steps it is allowed")
} expression_fault;

typedef struct expression_diagnostic {
    expression_fault fault;
    size_t offset MEANING("Bytes of the source before the token at fault, its length where the compiler names no token");
    size_t line MEANING("Lines before the token, from 0");
    size_t column MEANING("Bytes between the start of that line and the token");
    const char* token MEANING("Token at fault or the condition of an assert statement, empty where neither is known");
    const char* message MEANING("What the compiler, the assert statement or the exception says");
} expression_diagnostic;

typedef struct REFERENCE expression_error expression_error;

// --- [SYMBOLS]

typedef enum __attribute__((enum_extensibility(closed))) expression_kind : uint32_t {
    expression_kind_none MEANING("No symbol, which a resolver answers to refuse a name"),
    expression_kind_scalar MEANING("One number"),
    expression_kind_string MEANING("Text as bytes, compared byte by byte"),
    expression_kind_vector MEANING("Numbers in a row of fixed length"),
    expression_kind_constant MEANING("Number fixed when the program is compiled, which takes no value afterward"),
    expression_kind_function MEANING("Function of the language or of the caller")
} expression_kind;

typedef struct expression_symbol {
    const char* name MEANING("A letter, then letters, digits, underscores and inner dots. Names differing in case alone are one name, listed in lower case");
    size_t extent MEANING("Elements of a vector, 0 for every other kind");
    expression_kind kind;
    uint32_t assigned MEANING("1 where the source assigns to the symbol, as the program lists it");
} expression_symbol;

typedef struct expression_constant {
    const char* name;
    double value;
} expression_constant;

typedef struct expression_function {
    double (*on MEANING("Called while a program runs, with the arguments of one call in order. A result that is no number makes the value of the expression no number"))(
        void* _Nullable context, const double* _Nullable arguments, size_t count);
    void (*_Nullable released MEANING("Called once, when the program holding the function is destroyed or its source is refused"))(void* _Nullable context);
    void* _Nullable context;
    const char* name;
    size_t least MEANING("Fewest arguments a call gives");
    size_t most MEANING("Most arguments a call gives, the greatest value for any number");
    uint32_t pure MEANING("1 where equal arguments give equal results and nothing else changes, which lets a call on constants be computed once");
} expression_function;

typedef struct expression_symbol_table {
    const expression_symbol* _Nullable COUNTED_BY(symbol_count) symbols MEANING("Variables of the caller: scalars that start at 0, strings that start empty and vectors of zeros");
    size_t symbol_count;
    const expression_constant* _Nullable COUNTED_BY(constant_count) constants;
    size_t constant_count;
    const expression_function* _Nullable COUNTED_BY(function_count) functions;
    size_t function_count;
    expression_kind (*_Nullable resolve
        MEANING("Asked once for each name the table does not hold, while the source compiles. Scalar or string creates that variable, and any other answer leaves the name "
                "undefined. Null leaves every such name undefined"))(void* _Nullable context, const char* name);
    void* _Nullable context;
} expression_symbol_table;

// --- [SETTINGS]

typedef enum __attribute__((flag_enum)) expression_feature_flags : uint32_t {
    expression_feature_flags_none = 0U,
    expression_feature_flags_replacer MEANING("Reads true as 1 and false as 0") = 1U << 0U,
    expression_feature_flags_joiner MEANING("Joins an operator written in two parts, as > =") = 1U << 1U,
    expression_feature_flags_numeric_check MEANING("Refuses a malformed number before compiling") = 1U << 2U,
    expression_feature_flags_bracket_check MEANING("Refuses brackets that do not pair before compiling") = 1U << 3U,
    expression_feature_flags_sequence_check MEANING("Refuses neighbors that cannot follow each other before compiling, as + *") = 1U << 4U,
    expression_feature_flags_commutative_check MEANING("Reads neighbors as a product, as 2x and 3(x + 1), which also reads an undefined function as a variable times its bracket") = 1U << 5U,
    expression_feature_flags_strength_reduction MEANING("Rewrites arithmetic into a cheaper equal form, which can change the last digits. A build without enhanced features ignores it") = 1U << 6U,
    expression_feature_flags_local_variables MEANING("Statements that define variables of the expression itself") = 1U << 7U,
    expression_feature_flags_bare_return MEANING("Return statements that give no value") = 1U << 8U,
    expression_feature_flags_reserved_resolution MEANING("Asks the resolver about a word of the language used as a name") = 1U << 9U,
    expression_feature_flags_base_functions MEANING("Functions of the language, as abs and sin") = 1U << 10U,
    expression_feature_flags_control_structures MEANING("Conditions, switches and loops") = 1U << 11U,
    expression_feature_flags_logic_operators = 1U << 12U,
    expression_feature_flags_arithmetic_operators = 1U << 13U,
    expression_feature_flags_assignment_operators = 1U << 14U,
    expression_feature_flags_inequality_operators = 1U << 15U,
    expression_feature_flags_constants MEANING("Names pi, epsilon and inf") = 1U << 16U,
    expression_feature_flags_vector_bounds MEANING("Checks each index into a vector while the program runs") = 1U << 17U,
    expression_feature_flags_assertions MEANING("Checks assert statements, which otherwise compile to nothing") = 1U << 18U,
    expression_feature_flags_language MEANING("What the compiler accepts when nothing is set") = (1U << 16U) - 1U
} expression_feature_flags;

typedef struct expression_settings {
    uint64_t iterations MEANING("Most passes one run of a loop makes, 0 for any number");
    size_t stack_depth MEANING("Deepest nesting the compiler follows, 0 for the limit of the compiler itself");
    size_t node_depth MEANING("Deepest tree a source compiles to, 0 for the limit of the compiler itself");
    size_t vector_size MEANING("Most elements a vector of the expression itself holds, 0 for the limit of the compiler itself");
    size_t compilation MEANING("Most subexpressions the compiler reads before it ends itself, 0 for any number");
    expression_feature_flags features;
} expression_settings;

// --- [FRAMES]

typedef struct expression_value {
    size_t symbol MEANING("Place of the symbol among those the program lists. What a return statement gave states its own place");
    const void* _Nullable SIZED_BY(size) bytes MEANING("Text of a string, which can hold any byte");
    size_t size;
    const double* _Nullable COUNTED_BY(count) elements MEANING("Numbers of a vector");
    size_t count;
    double scalar;
    expression_kind kind;
} expression_value;

typedef struct expression_result {
    const expression_value* _Nullable COUNTED_BY(count) values MEANING("What a return statement gave, in order. They live until the program is evaluated again or destroyed");
    size_t count;
    double value MEANING("Value of the last statement, no number where a return statement ended the run or the expression has no real value");
    uint32_t returned MEANING("1 where a return statement ended the run");
} expression_result;

typedef struct REFERENCE expression_program expression_program;

static_assert(sizeof(expression_diagnostic) == 48U && sizeof(expression_symbol) == 24U && sizeof(expression_constant) == 16U && sizeof(expression_function) == 56U);
static_assert(sizeof(expression_symbol_table) == 64U && sizeof(expression_settings) == 48U && sizeof(expression_value) == 56U && sizeof(expression_result) == 32U);

// --- [VALUES] --------------------------------------------------------------------------

PRESET(expression_settings, language) = {.features = expression_feature_flags_language};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [ERRORS]

[[gnu::nothrow]] MEANING("What an error holds, for as long as the error lives") void expression_error_diagnostics_read(
    const expression_error* error, const expression_diagnostic* _Nullable* _Nonnull diagnostics, size_t* count);

[[gnu::nothrow]] MEANING("Once for each error a call gave") void expression_error_destroy(expression_error* _Nullable error);

// --- [PROGRAMS]

[[gnu::nothrow]] MEANING("Compiles a source once. One thread at a time uses the program. Names the source uses are found in the table, then asked of its resolver, and any other name is undefined. "
                         "Every answer but done leaves no program and gives an error the caller destroys, where it asked for one") expression_status
expression_program_create(const void* _Nullable SIZED_BY(size) text __attribute__((noescape)),
    size_t size,
    const expression_symbol_table* _Nullable table MEANING("Null for a source that names nothing of the caller"),
    const expression_settings* settings,
    expression_program* _Nullable* _Nonnull program,
    expression_error* _Nullable* _Nullable error);

[[gnu::nothrow]] MEANING("Variables, constants and functions the source names, in the order of their names, without the variables it defines itself. They live as long as the program") void
expression_program_symbols_read(const expression_program* program, const expression_symbol* _Nullable* _Nonnull symbols, size_t* count);

[[gnu::nothrow]] MEANING("Gives each value to its symbol, then runs the program. A symbol no value names keeps what it holds, from an earlier call or an assignment of the source. A vector takes as "
                         "many numbers as it has elements. Every answer but done leaves the result unwritten and gives an error the caller destroys, where it asked for one") expression_status
expression_program_evaluate(expression_program* program,
    const expression_value* _Nullable COUNTED_BY(count) values __attribute__((noescape)),
    size_t count,
    expression_result* result,
    expression_error* _Nullable* _Nullable error);

[[gnu::nothrow]]
MEANING("Reads what the symbols each value names hold now, as after an assignment of the source. Texts and numbers live until the program is evaluated again or destroyed") expression_status
expression_program_values_read(expression_program* program, expression_value* _Nullable COUNTED_BY(count) values __attribute__((noescape)), size_t count);

[[gnu::nothrow]] MEANING("Once for each program, which releases the functions it holds") void expression_program_destroy(expression_program* _Nullable program);

// --- [INTERFACE]

[[gnu::nothrow]] MEANING("Done where the digest is that of the headers this library was built from") expression_status expression_interface_verify(uint64_t digest);

#define EXPRESSION_OPERATIONS(OPERATION) \
    OPERATION(error_diagnostics_read) \
    OPERATION(error_destroy) \
    OPERATION(program_create) \
    OPERATION(program_symbols_read) \
    OPERATION(program_evaluate) \
    OPERATION(program_values_read) \
    OPERATION(program_destroy)

#define EXPRESSION_MEMBER(name) __typeof__(&expression_##name) _Nonnull const name;

typedef struct expression_interface {
    EXPRESSION_OPERATIONS(EXPRESSION_MEMBER)
} expression_interface;

#undef EXPRESSION_MEMBER

[[gnu::nothrow]] MEANING("Operations of this library, read after verifying its interface. Keep the library loaded until every handle it made is destroyed")
const expression_interface* expression_interface_read(void);

typedef __typeof__(&expression_interface_verify) expression_interface_verifier;
typedef __typeof__(&expression_interface_read) expression_interface_reader;

#pragma clang assume_nonnull end

#ifdef __cplusplus
}
#endif
