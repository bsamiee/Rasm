# [CHECKS]

Covers the compiler warnings, clang-tidy checks, and sanitizers reporting each rule of this skill, and the query checks serving rules no published check reads.

## [01]-[OWNERS]

Each concern has one owner, and a published check restating another owner stays off:

| [INDEX] | [CONCERN]                                                        | [OWNER]                                             |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------- |
|  [01]   | Narrowing conversion                                             | `-Wconversion`                                      |
|  [02]   | Pointer arithmetic, raw array subscript, libc buffer call        | `-Wunsafe-buffer-usage`                             |
|  [03]   | Container subscript past its bound                               | Hardened libc++                                     |
|  [04]   | Discarded result of a listed function or outcome type            | `bugprone-unused-return-value`                      |
|  [05]   | `memcpy`, `memset`, `strlen`                                     | `bugprone-unsafe-functions`                         |
|  [06]   | Stream, `assert`, `<regex>`, `<execution>`, `setjmp` header      | `portability-restrict-system-includes`              |
|  [07]   | Destructor, copy, or move member declared without the other four | `cppcoreguidelines-special-member-functions`        |
|  [08]   | Reference or `const` field of a copyable or movable class        | `cppcoreguidelines-avoid-const-or-ref-data-members` |
|  [09]   | Public field beside a private one                                | `misc-non-private-member-variables-in-classes`      |
|  [10]   | Identifier case                                                  | `readability-identifier-naming`                     |
|  [11]   | Variable or parameter name under 2 characters                    | `readability-identifier-length`                     |
|  [12]   | Lowercase literal suffix                                         | `readability-uppercase-literal-suffix`              |
|  [13]   | `using namespace` other than a `std` literals namespace          | `google-build-using-namespace`                      |
|  [14]   | Braced block nested past 4 levels                                | `readability-function-size`                         |
|  [15]   | Cognitive complexity past 25                                     | `readability-function-cognitive-complexity`         |
|  [16]   | Objective-C `@throw`, `[NSException raise:format:]`              | `google-objc-avoid-throwing-exception`              |
|  [17]   | SDK member its header deprecates (`OSSpinLock`)                  | `-Wdeprecated-declarations`                         |
|  [18]   | Memory error, undefined behavior, data race                      | Sanitizer build                                     |
|  [19]   | Rule of this skill no published check reads                      | Query check of clang-tidy                           |

- `bugprone-unused-return-value` reads its built-in functions (`std::unique_ptr::release`, `mmap`, `readlink`) and each function of the project's namespace its `CheckedFunctions` names
- Discarded `std::expected`, `std::optional`, `std::unique_ptr`, `std::error_code`, `std::error_condition`, and `std::errc` results report, as a set `CheckedReturnTypes` replaces its built-in list
- Discarding through `(void)` is a finding too, as `AllowCastToVoid` keeps its default
- Members libc++ marks `[[nodiscard]]` (`empty`, `std::remove`) report through `-Wunused-result`, and C standard functions through `cert-err33-c`
- `bugprone-unsafe-functions` reports byte functions where `-Wunsafe-buffer-usage` stays silent: inside an `unsafe_buffer_usage` region, `memset(&x, 0, sizeof(x))`, `strlen` over a literal
- `portability-restrict-system-includes` refuses every stream header (`<iosfwd>`, `<ostream>`, `<fstream>`, `<sstream>`, `<iomanip>`), and `assert` and `setjmp` headers in both spellings
- Classes declaring a destructor or any copy or move member declare all five, an `= delete` counting as declared
- Types other objects point into declare their destructor beside their deleted copy and move members
- Classes whose base deletes copy and move declare neither, as `AllowImplicitlyDeletedCopyOrMove` passes members deleted implicitly
- Reference and `const` fields pass only in a class neither copied nor moved, and a copyable or movable class borrows through `std::optional<T&>` or a view
- Classes holding a private field keep each field private, and aggregates with every field public pass
- Names take `CamelCase` for types, enumerators, concepts, aliases, and template parameters, and `UPPER_CASE` for macros
- Namespaces, functions, variables, parameters, and members take `lower_case`, and private members a `_` suffix
- Overrides keep their base's name and `LLVMFuzzerTestOneInput` keeps libFuzzer's, as the naming check skips both
- Variables and parameters take at least 2 characters, and `_` names a discarded binding
- Literal suffixes are uppercase (`0.5F`, `1U`, `0UZ`)
- `readability-function-size` counts the function body and each braced block inside it, lambda bodies included, and reports a fifth level
- `InsertBraces` of clang-format braces every branch and loop body, so each counts as a level
- Init-captures take a name of their own, as `-Wshadow-all` reports `[tile = std::move(tile)]` shadowing the local it moves
- `clang-analyzer-core.NullDereference` reads a binding pack over a tuple-like type as undefined pointers, so binding packs bind aggregates alone
- `bugprone-exception-escape` reports each exception type its `IgnoredExceptions` leaves out, and `bad_alloc` ends a `noexcept` call as storage exhaustion
- Findings are fixed at their cause, so `NOLINT` comments and `#pragma clang diagnostic` suppressions stay out
- Headers outside a system include directory report under clang-tidy's default header filter, and each compiler warning as `clang-diagnostic-<flag>`
- `readability-qualified-auto` stops at the first type alias, as libc++ declares array and string view iterators as pointers and Microsoft's STL as classes
- Use `references/attributes.md` for the warning each attribute feeds

## [02]-[QUERY_CHECKS]

Rules no published check reads take a clang-tidy query check under `CustomChecks`, which runs with `--experimental-custom-checks` and reports as `custom-<name>`:
- Query checks read what their rule forbids and skip what it permits, each exemption (a C declaration, an override) a matcher of its own
- Checks reading signatures skip overrides, whose base states the signature, and read a template's pattern alone

Reviews refuse each form no check tells from a permitted one:
- `_Null_unspecified`, `_Nullable_result`, `clang::blocking`, `clang::allocating`, and `clang::nonallocating`, type attributes no registered matcher reads
- `#pragma clang assume_nonnull`, which leaves no node and makes each unqualified pointer in its region `_Nonnull`
- `lifetime_capture_by` naming `this`, `global`, or `unknown` in either spelling, one attribute kind with a required `lifetime_capture_by(p)`
- `nothrow` outside a C face header, which the tree holds as the exception specification `noexcept` writes
- `if constexpr (std::same_as<T, U>)`, as no registered matcher names a concept specialization
- `[[likely]]` or `[[unlikely]]` on `return f(x)`, an attributed statement like the one `[[clang::musttail]]` marks
- Clock, environment, or random reads in an override of a template whose base parameter a project class fills, which read as a host callback's
- `std::ignore = f()`, which `bugprone-unused-return-value` reads as a use of its result
- `const_cast` in a system header function's argument over an object the project itself holds `const`, which reads as an SDK lookup's result
- Accumulation through a reference capture in an algorithm's lambda, or into a member

Closures consuming a capture take an explicit object parameter in place of `mutable`:

```cpp
#include <cstdint>
#include <utility>
#include <vector>

namespace imaging {

struct Tile {
    std::uint32_t index;
    std::vector<float> texels;
};

auto encode_preview(Tile tile) -> std::vector<std::uint8_t>;

inline auto preview_job(Tile tile) {
    return [pending = std::move(tile)](this auto&& self) { return encode_preview(std::forward_like<decltype(self)>(pending)); };
}

}
```

For a `job` that `preview_job` returned, `std::move(job)()` moves the tile into `encode_preview` and `job()` copies it, as `std::forward_like` gives `pending` the value category of `self`, where a `mutable` closure moving its capture hands a second call a moved-from tile.

## [03]-[SANITIZERS]

Sanitizer builds compile `RelWithDebInfo` with debug libc++ hardening, one sanitizer set per build:

| [INDEX] | [SANITIZERS]                             | [REPORTS]                                                                   |
| :-----: | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `address`, `undefined`                   | Out of bounds, use after free, return, or scope, leak, initialization order |
|  [02]   | `thread`                                 | Data race, lock order inversion                                             |
|  [03]   | `fuzzer-no-link`, `address`, `undefined` | Crash or `address` report on an input libFuzzer generates                   |

- `undefined` reports signed overflow, a misaligned load, and a load of an invalid `bool` or enumerator
- Each sanitizer ends its process at the first report under `-fno-sanitize-recover=all` and `halt_on_error=1`
- `LSAN_OPTIONS=detect_leaks=1` enables leak detection, as `detect_leaks=1` in `ASAN_OPTIONS` ends every process on Windows
- Fuzz harnesses link libFuzzer through `-fsanitize=fuzzer` in a fuzz build alone and compile as an object library elsewhere, so lint reads them
- Hardened libc++ traps a subscript past a container's bound in every hardened build, sanitized or not

## [04]-[AUTHORING]

Query checks take clang-query syntax at the installed LLVM release, one `let` per named matcher and one `match` per reported form:

```yaml
CustomChecks:
    - Name: <name>
      Query: |
          let <value> <matcher>
          match <matcher>.bind("<node>")
      Diagnostic:
          - BindName: <node>
            Message: '<found form>, <form to write>'
```

- Matchers come from `clang/lib/ASTMatchers/Dynamic/Registry.cpp` at that release, which lacks `attributedStmt`, `cxxTypeidExpr`, and `traverse`
- Names the registry lacks, and `set`, `enable`, `disable`, `file`, `help`, or `quit` queries, raise a `clang-tidy-config` error naming the check, which then matches nothing
- Traversal stays as-is, so matchers see instantiations and implicit declarations, and `isTemplateInstantiation`, `isInstantiated`, and `isImplicit` drop them
- Instantiations report at their pattern's location, and clang-tidy merges equal findings
- `Level` takes `Warning`, its default, or `Note`, and a message is a diagnostic format string, so `%` stays out of it
- `Type` matchers inside `anyOf`, `allOf`, or `unless` in a `QualType` position never match and raise no error, so each sits in `qualType(...)`
- `equalsBoundNode` reads nodes earlier arguments bound, so an argument binding a node precedes one comparing against it
- `hasAttr` reads declaration attributes alone, and an attributed statement reaches a query as a statement no registered matcher names
- Qualified types hide their unqualified location from `typeLoc`, so a type test reads a `const char` whole
- C++ turns `nothrow` into a non-throwing exception specification and keeps no attribute, so `isNoThrow()` reads it
- Probes hold a positive and a negative unit per check in scratch, each run as `clang-tidy --experimental-custom-checks --config-file=<config> <unit> -- -std=c++2c`
- `#pragma clang system_header` makes a probe header stand for an SDK header
