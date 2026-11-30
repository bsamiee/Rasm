# [CHECKS]

Covers what reports each rule of this skill: compiler warnings, published clang-tidy checks, Rasm's query checks, and sanitizers, each concern with one owner.

## [01]-[OWNERS]

Concerns a compiler warning, a published check, or a run-time check reports stay with that owner, and `.config/.clang-tidy` turns off each check restating one, naming its owner beside it:

| [INDEX] | [CONCERN]                                                 | [OWNER]                                      |
| :-----: | :-------------------------------------------------------- | :------------------------------------------- |
|  [01]   | Narrowing conversion                                      | `-Wconversion`                               |
|  [02]   | Pointer arithmetic, raw array subscript, unsafe libc call | `-Wunsafe-buffer-usage`                      |
|  [03]   | Container subscript past its bound                        | Hardened libc++                              |
|  [04]   | Switch arm falling through                                | `-Wimplicit-fallthrough`                     |
|  [05]   | Guarded member read outside its lock                      | `-Wthread-safety`                            |
|  [06]   | View or reference outliving its owner                     | `-Wdangling` over `[[clang::lifetimebound]]` |
|  [07]   | Inner pointer level of a C face without nullability       | `-Wnullability-completeness`                 |
|  [08]   | Discarded result of a `rasm` function or outcome type     | `bugprone-unused-return-value`               |
|  [09]   | `memcpy`, `memset`, `strlen`                              | `bugprone-unsafe-functions`                  |
|  [10]   | Stream, `assert`, `<regex>`, `<execution>`, `setjmp`      | `portability-restrict-system-includes`       |
|  [11]   | `OSSpinLock`                                              | `-Wdeprecated-declarations`                  |
|  [12]   | Memory error, undefined behavior, data race               | Sanitizer workflow                           |
|  [13]   | Rule of this skill no published check reads               | `custom-*` query check                       |

- Lint workflows run clang-tidy in their build through the launcher each preset sets, with `--experimental-custom-checks` and `--config-file=.config/.clang-tidy`
- `WarningsAsErrors` raises every finding, so `nx check <project>` fails on any of them
- Headers under `products/`, `libs/`, or `tests/` report their findings, and system headers, SDK headers included, stay silent
- `bugprone-unused-return-value` covers each `rasm` function and each `std::expected`, `std::optional`, `std::error_code`, or `std::unique_ptr` result
- Discarding through `(void)` is a finding too, as `AllowCastToVoid` keeps its default
- `bugprone-unsafe-functions` reports byte functions where `-Wunsafe-buffer-usage` stays silent: inside an `unsafe_buffer_usage` region, `memset(&x, 0, sizeof(x))`, `strlen` over a literal
- `darwin-avoid-spinlock` matches `OSSpinlockLock`, a spelling no SDK declares, so the deprecation warning reports `OSSpinLockLock`

## [02]-[QUERY_CHECKS]

Rules no published check reads are query checks under `CustomChecks` of `.config/.clang-tidy`, each reporting as `custom-<name>`:

| [INDEX] | [CHECK]              | [REPORTS]                                                      | [WRITE]                                      |
| :-----: | :------------------- | :------------------------------------------------------------- | :------------------------------------------- |
|  [01]   | `member-visit`       | `std::visit` over one variant                                  | Variant's `visit` member                     |
|  [02]   | `variant-access`     | `std::get`, `std::get_if` on a variant                         | Variant's `visit` member                     |
|  [03]   | `type-test`          | `holds_alternative`, `index()`, `is_same_v` in `if constexpr`  | `visit` member, overload per type            |
|  [04]   | `rtti`               | `dynamic_cast`, `typeid`                                       | `visit` member, virtual member               |
|  [05]   | `unscoped-enum`      | Unscoped `enum` outside `extern "C"`                           | `enum class` over a stated type              |
|  [06]   | `index-sequence`     | `std::index_sequence`, `std::integer_sequence` family          | Pack index, binding pack, `template for`     |
|  [07]   | `leading-return`     | Return type before a C++ function's name                       | `auto <name>(<parameters>) -> <type>`        |
|  [08]   | `nullable-pointer`   | Pointer parameter or return                                    | Reference, `std::optional<T&>`, view         |
|  [09]   | `pair-signature`     | `std::pair` or `std::tuple` parameter or return                | Aggregate naming each field                  |
|  [10]   | `sentinel-return`    | `return -1`, `npos`, `NSNotFound`                              | `std::optional`, `std::expected`             |
|  [11]   | `throw-expression`   | `throw`                                                        | `std::expected` return                       |
|  [12]   | `throwing-member`    | `at`, `value` of an outcome, `std::sto*`                       | `operator[]`, `transform`, `std::from_chars` |
|  [13]   | `static-local-state` | `static` or `thread_local` local other than `constexpr`        | `constexpr`, state passed in                 |
|  [14]   | `lambda-state`       | `mutable` lambda                                               | State passed in, `this auto&& self`          |
|  [15]   | `loop-accumulator`   | Loop folding into an outer variable or container               | Named reduction, `std::ranges::to`           |
|  [16]   | `ambient-input`      | Clock, environment, locale, or random read off an entry point  | Argument its entry point reads               |
|  [17]   | `stop-aware-thread`  | `std::thread`, `detach`, `std::async`, `pthread_create`, sleep | `std::jthread` reading its `std::stop_token` |
|  [18]   | `runtime-binding`    | `dlopen`, `dlsym`, `NSClassFromString`, key-value coding       | Symbol named in code                         |
|  [19]   | `c-export`           | Entry without `nothrow`, `bool`, `char`, `long`, bare pointer  | `nothrow`, fixed width, `_Nonnull`           |
|  [20]   | `attribute-ban`      | Attribute `attributes.md` bans                                 | Form `attributes.md` names                   |

- `member-visit` skips `std::visit` over more than one variant, which no member form takes
- `throwing-member` skips `std::error_code::value`, which reports no failure
- `unscoped-enum`, `nullable-pointer`, and `leading-return` skip `extern "C"` declarations
- `c-export` reads C declarations in headers alone, as a face's definitions sit in `.mm` units
- `nullable-pointer` and `pair-signature` skip `override` members, whose base states the signature
- `nullable-pointer` passes pointer typedefs Clang or a system header declares (`SEL`, `CFStringRef`), as each names a handle
- Signature checks read a template's pattern, and `pair-signature` skips a pair or tuple depending on a template parameter
- Tuples over a pack hold unlike values in place of named fields, so generic code passes them
- `pair-signature` skips lambdas, whose `std::pair` return orders a projection lexicographically
- `lambda-state` skips `static` lambdas and lambdas taking `this auto&& self`, which reach captures through the closure's value category
- `loop-accumulator` skips a variable its loop condition reads, as that variable controls the loop
- `ambient-input` reads no body of `main` or of an `extern "C"` function, as an entry point reads each input once and passes it on
- `c-export` requires a nullability qualifier on each top-level pointer, and `-Wnullability-completeness` reports every inner level after it
- `attribute-ban` matches a declaration attribute by kind, so `[[gnu::noinline]]`, `__attribute__((noinline))`, and `[[clang::noinline]]` report alike

Closures consuming a capture take an explicit object parameter in place of `mutable`:

```cpp
auto task(std::string text) {
    return [text = std::move(text)](this auto&& self) { return consume(std::forward_like<decltype(self)>(text)); };
}
```

`consume` takes a `std::string` by value. Calling a temporary closure moves `text` into `consume`, and calling a stored one copies it, as `std::forward_like` gives each capture the value category of `self`.

## [03]-[AUTHORING]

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

- Matchers come from `clang/lib/ASTMatchers/Dynamic/Registry.cpp` at that release
- Names it lacks (`attributedStmt`, `cxxTypeidExpr`, `traverse`) fail the parse with a `clang-tidy-config` error naming the check
- `set`, `enable`, `file`, and `help` queries fail the same way, so traversal stays as-is and matchers see instantiations and implicit declarations
- Instantiations report at their pattern's location, clang-tidy merges equal findings, and `isTemplateInstantiation`, `isInstantiated`, and `isImplicit` drop the rest
- `Level` defaults to `Warning`, which `WarningsAsErrors` raises, and a message is a diagnostic format string, so `%` stays out of it
- `Type` matchers inside `anyOf`, `allOf`, or `unless` in a `QualType` position never match and raise no error, so each sits in `qualType(...)`
- `equalsBoundNode` reads nodes earlier arguments bound, so an argument binding a node precedes one comparing against it
- Statement attributes reach no `attr()` matcher, and no node matcher names their statement
- `attribute-ban` finds an attributed statement as one no registered matcher names, holding no declaration and no expression beside a statement
- Qualified types hide their unqualified location from `typeLoc`, so a type test reads a `const char` whole
- C++ turns `nothrow` into a non-throwing exception specification and keeps no `NoThrow` attribute, so `isNoThrow()` reads it
- Face entries defined in a `.mm` unit state `noexcept`, as `-Wmissing-exception-spec` refuses a definition dropping `nothrow`
- Probes hold a positive and a negative unit per check in scratch, each run as `clang-tidy <launcher flags> <unit> -- -std=c++2c`
- Probe headers sit under a `libs/` folder to pass the header filter, and `#pragma clang system_header` makes one stand for an SDK header

## [04]-[LIMITS]

Checker limits are options of `.config/.clang-tidy`, and forms no query reads go to review:
- `readability-function-size` reports nesting past `NestingThreshold` 4
- `readability-function-cognitive-complexity` keeps its default threshold of 25
- Type attributes (`_Null_unspecified`, `_Nullable_result`, `clang::blocking`, `clang::allocating`) leave no node a query reads
- `#pragma clang assume_nonnull` leaves no node either
- `lifetime_capture_by_this`, `_global`, and `_unknown` share one kind with a required `lifetime_capture_by(p)`
- `gnu::nothrow` on a C++ declaration leaves an exception specification `noexcept` also writes
- `[[indeterminate]]` is unknown to both compilers, so `-Wunknown-attributes` reports it
- Statement attributes read by position: likelihood on `return f(x)` inside a block has the form of `[[clang::musttail]]`, and Clang ignores it there
- `if constexpr (std::same_as<T, U>)` passes `type-test`, as no matcher names a concept specialization
- Accumulation inside an algorithm's lambda (`std::ranges::for_each` with a reference capture) passes `loop-accumulator`
- `clang-analyzer-core.NullDereference` reads a binding pack over a tuple-like type as undefined pointers, and binding packs bind aggregates alone
- Tuples expand through `template for` under LLVM 23 and through `std::apply` under Apple clang

## [05]-[SANITIZERS]

Workflow presets in `CMakePresets.json` build the llvm family under each sanitizer set, and `nx test <project> -c <workflow>` runs a package's suites under one:

| [INDEX] | [WORKFLOW] | [REPORTS]                                                                              |
| :-----: | :--------- | :------------------------------------------------------------------------------------- |
|  [01]   | `asan`     | Out-of-bounds access, use after free or scope, signed overflow, misaligned or bad load |
|  [02]   | `tsan`     | Data race, lock order inversion                                                        |
|  [03]   | `fuzz`     | Crash or `asan` report on an input libFuzzer generates                                 |

- AddressSanitizer and UndefinedBehaviorSanitizer end their process at the first report
- ThreadSanitizer exits nonzero after a run holding a report, so each report fails its suite
- ThreadSanitizer builds apart from AddressSanitizer, as one process takes one of them
- `add_fuzz_test` links its target against libFuzzer under `fuzz` alone, running it over its corpus, and other workflows compile its sources as objects
- Hardened libc++ traps a subscript past a container's bound in every build, sanitized or not
