# [CHECKS]

Covers the warnings, clang-tidy checks, and sanitizers reporting each rule of this skill, and the forms they leave to review.

## [01]-[RUNS]

Every finding fails its run:
- `.config/cmake/package.cmake` sets one warning set on every member target, and `CMAKE_COMPILE_WARNING_AS_ERROR` in the root `CMakeLists.txt` fails each build of every family on any warning
- `nx check <project>` builds a member under its first workflow whose preset sets `CMAKE_CXX_CLANG_TIDY` and `CMAKE_OBJCXX_CLANG_TIDY` (`lint` for `llvm`, `xcode-lint` for `xcode`)
- Lint builds run clang-tidy beside each compile with `--experimental-custom-checks` and `--config-file=.config/.clang-tidy`
- `WarningsAsErrors: '*'` raises each check, each compiler warning clang-tidy reports as `clang-diagnostic-<flag>`, and a query check failing to parse (`clang-tidy-config`)
- Every header outside a system include directory reports its findings under clang-tidy's default header filter, and SDK headers stay silent
- `nx fix <project>` runs the lint build with findings as warnings, exports each fix-it, and applies them through `clang-apply-replacements --format`
- `hk fix <paths>` formats C++, Objective-C++, and Metal units through clang-format and `.config/.clang-format`, and runs no clang-tidy
- Findings are fixed at their cause, so `NOLINT` comments and `#pragma clang diagnostic` suppressions stay out

## [02]-[OWNERS]

Each concern has one owner, and `.config/.clang-tidy` turns off each published check restating another owner:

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
|  [18]   | Memory error, undefined behavior, data race                      | Sanitizer workflow                                  |
|  [19]   | Rule of this skill no published check reads                      | `custom-*` query check                              |

- `bugprone-unused-return-value` reads its built-in functions (`std::unique_ptr::release`, `mmap`, `readlink`) and each `rasm::` function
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
- `InsertBraces` in `.config/.clang-format` braces every branch and loop body, so each counts as a level
- Init-captures take a name of their own, as `-Wshadow-all` reports `[tile = std::move(tile)]` shadowing the local it moves
- `clang-analyzer-core.NullDereference` reads a binding pack over a tuple-like type as undefined pointers, so binding packs bind aggregates alone
- `bugprone-exception-escape` ignores `bad_array_new_length` and `length_error`, a size past `max_size`, as it ignores `bad_alloc`
- `bugprone-exception-escape` ignores `bad_optional_access` and `bad_variant_access`, which `throwing-member` and `variant-access` report at each access
- `optional::transform` and a variant's `visit` throw `bad_optional_access` and `bad_variant_access` in libc++ only after a test exception analysis cannot read
- `bugprone-exception-escape` ignores stdexec's `__assertion_failure`, which `STDEXEC_ASSERT` throws inside `if consteval` alone, ending constant evaluation
- `readability-qualified-auto` stops at the first type alias, as libc++ declares array and string view iterators as pointers and Microsoft's STL as classes
- Use `references/attributes.md` for the warning each attribute feeds

## [03]-[QUERY_CHECKS]

Rules no published check reads are query checks under `CustomChecks` of `.config/.clang-tidy`, each reporting as `custom-<name>`:

| [INDEX] | [CHECK]              | [REPORTS]                                                               | [WRITE]                                |
| :-----: | :------------------- | :---------------------------------------------------------------------- | :------------------------------------- |
|  [01]   | `member-visit`       | `std::visit` over one variant                                           | Variant's `visit` member               |
|  [02]   | `variant-access`     | `std::get`, `std::get_if` on a variant                                  | Variant's `visit` member               |
|  [03]   | `type-test`          | `holds_alternative`, `index()`, `is_same_v` in `if constexpr`           | `visit` member, overload per type      |
|  [04]   | `rtti`               | `dynamic_cast`, `typeid`                                                | `visit` member, virtual member         |
|  [05]   | `const-cast`         | `const_cast` outside a system header function's argument                | Mutable reference from the owner       |
|  [06]   | `base-copy`          | Copy constructor default-constructing a copyable base                   | Base initialized from the source       |
|  [07]   | `unscoped-enum`      | Unscoped `enum` outside `extern "C"`                                    | `enum class` over a stated type        |
|  [08]   | `union-access`       | Member access of a union outside `extern "C"`                           | `std::variant`, its `visit` member     |
|  [09]   | `index-sequence`     | `std::index_sequence`, `std::integer_sequence` family                   | Pack index, binding pack, `std::apply` |
|  [10]   | `leading-return`     | Return type other than `void` before a function's name                  | `auto <name>(<parameters>) -> <type>`  |
|  [11]   | `nullable-pointer`   | Pointer parameter or return                                             | Reference, `std::optional<T&>`, view   |
|  [12]   | `pair-signature`     | `std::pair` or `std::tuple` parameter or return                         | Aggregate naming each field            |
|  [13]   | `sentinel-return`    | `return -1`, `npos`, `NSNotFound`                                       | `std::optional`, `std::expected`       |
|  [14]   | `throw-expression`   | `throw`                                                                 | `std::expected` return                 |
|  [15]   | `throwing-member`    | `at`, `value` of an outcome, `std::sto*`                                | `operator[]`, `and_then`, `from_chars` |
|  [16]   | `static-local-state` | `static` or `thread_local` local other than `constexpr`                 | `constexpr`, state passed in           |
|  [17]   | `lambda-state`       | `mutable` lambda                                                        | State passed in, `this auto&& self`    |
|  [18]   | `loop-accumulator`   | Loop folding into an outer local or parameter                           | Named reduction, `std::ranges::to`     |
|  [19]   | `ambient-input`      | Clock, environment, locale, or random read off an entry point           | Argument its entry point reads         |
|  [20]   | `stop-aware-thread`  | `std::thread`, `detach`, `std::async`, `pthread_create`, sleep          | `std::jthread` and its `stop_token`    |
|  [21]   | `runtime-binding`    | `dlopen`, `dlsym`, `NSClassFromString`, key-value coding                | Symbol named in code                   |
|  [22]   | `c-export`           | Entry without `nothrow`, `bool`, character, `long`, unqualified pointer | `nothrow`, fixed width, nullability    |
|  [23]   | `attribute-ban`      | Attribute `attributes.md` bans                                          | Form `attributes.md` names             |

- `member-visit` skips `std::visit` over more than one variant, which no member form takes
- `throwing-member` reads `at` of standard and `immer` classes, and `value` of `std::optional` and `std::expected` alone, so `std::error_code::value` passes
- `unscoped-enum`, `union-access`, `nullable-pointer`, and `leading-return` skip C declarations, and `c-export` reads those in headers alone, as a face's definitions sit in `.mm` units
- `union-access` takes the place of `cppcoreguidelines-pro-type-union-access`, which reports a C face's tagged union, and skips unions a system header declares (`ON_U`)
- `rtti` skips a `dynamic_cast` to a class a system header declares outside `std`, as an SDK extending an interface through derived versions states no other route
- `const-cast` takes the place of `cppcoreguidelines-pro-type-const-cast` and skips a cast passed straight to a function a system header declares outside `std`
- SDK lookups return `const` objects that the SDK's own functions take as mutable pointers, so the cast sits in that call's argument list
- `base-copy` takes the place of `bugprone-copy-constructor-init` and skips a base outside `std` a system header declares with a deprecated implicit copy constructor
- Implicit copy constructors copy an owning pointer as a value, so a copy default-constructs such a base and copies state through its declared members
- `leading-return` reads overrides, so an SDK override writes `auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override`
- `nullable-pointer` and `pair-signature` skip overrides, whose base states the signature, and read a template's pattern alone
- `nullable-pointer` skips lambda parameters, which the lambda's caller states (a `dispatch_apply_f` context), and reads lambda returns
- `nullable-pointer` reports a parameter referring to a pointer (`const T* const&`)
- `nullable-pointer` passes a pointer an integer count directly follows, the C span form its function turns into one view, at parameter positions 0 to 15
- `nullable-pointer` passes Objective-C object pointers (`id<MTLDevice>`) and pointer typedefs Clang or a system header declares (`SEL`, `CFStringRef`)
- `pair-signature` skips a pair or tuple depending on a template parameter, as a tuple over a pack holds unlike values with no field names
- `pair-signature` skips lambdas, whose `std::pair` return orders a projection lexicographically
- `lambda-state` skips `static` lambdas and lambdas taking `this auto&& self`, which reach captures through the closure's value category
- `loop-accumulator` skips a variable its loop condition reads, as that variable controls the loop
- `loop-accumulator` skips a variable its loop reads outside the fold, as that loop performs an effect per element
- `sentinel-return` reports `-1` alone among negative literals
- `type-test` reports a bare `std::is_same_v` condition, which an uninstantiated template holds with no enclosing expression
- `ambient-input` reads no body of `main`, an `extern "C"` function (a face entry, `LLVMFuzzerTestOneInput`), or a host callback, and a lambda inside one is a callable of its own
- Host callbacks are overrides of a system header's method (`ExecConduit`), and overrides in a template over a parameter base, unknown until instantiation
- `ambient-input` skips template instantiations, so an injected clock type's `now()` is its caller's choice, and reports a clock a template's own body names
- `c-export` requires a nullability qualifier on each top-level pointer, and `-Wnullability-completeness` reports every inner level once one is qualified
- `attribute-ban` matches a declaration attribute by kind, so `[[gnu::noinline]]`, `__attribute__((noinline))`, and `[[clang::noinline]]` report alike
- `attribute-ban` reports every attributed loop, loop pragmas included, as Clang attaches `#pragma clang loop` and `#pragma unroll` to their loop as statement attributes
- `-Wunknown-attributes` reports `[[indeterminate]]`, which neither compiler declares

Closures consuming a capture take an explicit object parameter in place of `mutable`:

```cpp
#include <cstdint>
#include <utility>
#include <vector>

namespace rasm::imaging {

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

## [04]-[REVIEW]

Forms below pass every check, so review refuses each:
- `_Null_unspecified`, `_Nullable_result`, `clang::blocking`, `clang::allocating`, and `clang::nonallocating`, type attributes no registered matcher reads
- `#pragma clang assume_nonnull`, which leaves no node and makes each unqualified pointer in its region `_Nonnull`
- `lifetime_capture_by` naming `this`, `global`, or `unknown` in either spelling, one attribute kind with a required `lifetime_capture_by(p)`
- `nothrow` outside a C face header, a non-throwing exception specification no matcher tells from `noexcept`
- `if constexpr (std::same_as<T, U>)`, as no registered matcher names a concept specialization
- `[[likely]]` or `[[unlikely]]` on `return f(x)`, the position `attribute-ban` leaves to `[[clang::musttail]]`
- Clock, environment, or random read in an override of a template whose base parameter a Rasm class fills, which `ambient-input` reads as a host callback
- `std::ignore = f()`, which `bugprone-unused-return-value` reads as a use of its result
- `const_cast` in a system header function's argument over an object Rasm holds `const` by its own choice, which `const-cast` reads as an SDK lookup's result
- Accumulation through a reference capture in an algorithm's lambda, or into a member, which `loop-accumulator` reads past

## [05]-[SANITIZERS]

Workflow presets build the `llvm` family at `RelWithDebInfo` with debug hardening under each sanitizer set, and `nx test <project> -c <workflow>` runs a package's suites under one:

| [INDEX] | [WORKFLOW] | [SANITIZERS]                             | [REPORTS]                                                                   |
| :-----: | :--------- | :--------------------------------------- | :-------------------------------------------------------------------------- |
|  [01]   | `asan`     | `address`, `undefined`                   | Out of bounds, use after free, return, or scope, leak, initialization order |
|  [02]   | `tsan`     | `thread`                                 | Data race, lock order inversion                                             |
|  [03]   | `fuzz`     | `fuzzer-no-link`, `address`, `undefined` | Crash or `asan` report on an input libFuzzer generates                      |

- `undefined` reports signed overflow, a misaligned load, and a load of an invalid `bool` or enumerator
- Each sanitizer ends its process at the first report, as `-fno-sanitize-recover=all` and `halt_on_error=1` of the sanitizer test presets stop recovery
- Test preset `fuzz` takes the sanitizer options of `asan`
- `add_fuzz_test` of `tests/support/cpp/tests.cmake` links a harness against libFuzzer under `fuzz` alone, running it over its corpus for `RUNS` inputs
- Other workflows compile a harness's sources as an object library, which `lint` reads
- Hardened libc++ traps a subscript past a container's bound in every build of every family, sanitized or not

## [06]-[AUTHORING]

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
- Probes hold a positive and a negative unit per check in scratch, each run as `clang-tidy --experimental-custom-checks --config-file=.config/.clang-tidy <unit> -- -std=c++2c`
- `#pragma clang system_header` makes a probe header stand for an SDK header
