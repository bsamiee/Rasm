# [CHECKS]

Covers the warning, clang-tidy check, query check, sanitizer, or review enforcing each rule of this skill. Each rule has one owner, and a published check restating another owner stays off.

## [01]-[WARNINGS]

Compiler warnings read every build, and a build names each one `-Wall -Wextra` leaves out:

| [INDEX] | [RULE]                                                           | [FLAG]                                                    |
| :-----: | :--------------------------------------------------------------- | :-------------------------------------------------------- |
|  [01]   | Narrowing conversion, `float` promoted                           | `-Wconversion`, `-Wdouble-promotion`                      |
|  [02]   | Pointer arithmetic, raw array subscript, libc buffer call        | `-Wunsafe-buffer-usage`                                   |
|  [03]   | Borrow outliving its owner, container changed while a view lives | `-Wlifetime-safety`, LLVM's clang alone                   |
|  [04]   | Reference or view bound to a temporary                           | `-Wdangling`, `-Wdangling-capture`, `-Wdangling-gsl`      |
|  [05]   | Guarded field read or written without its mutex                  | `-Wthread-safety`                                         |
|  [06]   | Allocation, lock, or Objective-C message on a real-time path     | `-Wfunction-effects`                                      |
|  [07]   | Enumerator without a case, `default` over full coverage          | `-Wswitch-enum`, `-Wcovered-switch-default`               |
|  [08]   | Case body falling into the next                                  | `-Wimplicit-fallthrough`                                  |
|  [09]   | Designated initializer leaving a field out                       | `-Wmissing-designated-field-initializers`                 |
|  [10]   | `==` on floating-point values                                    | `-Wfloat-equal`                                           |
|  [11]   | Name hiding another, init-capture included                       | `-Wshadow-all`                                            |
|  [12]   | Function or variable no declaration precedes                     | `-Wmissing-prototypes`, `-Wmissing-variable-declarations` |
|  [13]   | Dynamic initialization, exit-time destruction                    | `-Wglobal-constructors`, `-Wexit-time-destructors`        |
|  [14]   | Function that could state `[[noreturn]]`                         | `-Wmissing-noreturn`                                      |
|  [15]   | Definition dropping its declaration's `nothrow`                  | `-Wmissing-exception-spec`                                |
|  [16]   | Discarded `[[nodiscard]]` result, such as `empty` or `remove`    | `-Wunused-result`                                         |
|  [17]   | SDK member its header deprecates                                 | `-Wdeprecated-declarations`                               |
|  [18]   | Unqualified pointer in a header qualifying another               | `-Wnullability-completeness`                              |
|  [19]   | Completion handler skipped or called twice                       | `-Wcompletion-handler`                                    |
|  [20]   | Functional cast changing bits, C-style cast                      | `-Wold-style-cast`, `-Wcast-qual`, `-Wcast-align`         |

- `-Wlifetime-safety` is flow-sensitive and reports nothing under Apple clang, and clang-tidy of LLVM's release reports it for units Apple clang builds
- `-Wlifetime-safety-lifetimebound-violation` reports attributes it cannot verify, so that subgroup stays off
- `-Wmissing-designated-field-initializers` sits in LLVM's `-Wextra` alone, and `-Wmissing-field-initializers` reads positional initializers
- `-Wshadow-all` reports `[tile = std::move(tile)]` shadowing the local it moves, so init-captures take a name of their own
- Compiler warnings report under clang-tidy as `clang-diagnostic-<flag>`
- Suppressions (`NOLINT`, `#pragma clang diagnostic`) stay out, as a finding is fixed at its cause
- Use `references/attributes.md` for the warning each attribute feeds

## [02]-[PUBLISHED_CHECKS]

Checks with an option enforce their rule once the option states it, and report nothing or a smaller set without one:

| [INDEX] | [RULE]                             | [CHECK]                                               | [OPTION]                                 |
| :-----: | :--------------------------------- | :---------------------------------------------------- | :--------------------------------------- |
|  [01]   | Discarded outcome                  | `bugprone-unused-return-value`                        | `CheckedReturnTypes`, `CheckedFunctions` |
|  [02]   | `memcpy`, `memset`, `strlen`       | `bugprone-unsafe-functions`                           | `CustomFunctions`                        |
|  [03]   | Stream, `assert`, `<regex>` header | `portability-restrict-system-includes`                | `Includes`                               |
|  [04]   | Identifier case                    | `readability-identifier-naming`                       | `<Kind>Case`                             |
|  [05]   | Braced block nested too deep       | `readability-function-size`                           | `NestingThreshold`                       |
|  [06]   | Exception leaving `noexcept`       | `bugprone-exception-escape`                           | `IgnoredExceptions`                      |
|  [07]   | Coroutine lambda with captures     | `cppcoreguidelines-avoid-capturing-lambda-coroutines` | `AllowExplicitObjectParameters`          |

Checks below report under an empty configuration:

| [INDEX] | [RULE]                                         | [CHECK]                                                  |
| :-----: | :--------------------------------------------- | :------------------------------------------------------- |
|  [01]   | Discarded C result                             | `cert-err33-c`                                           |
|  [02]   | Special member declared without the other four | `cppcoreguidelines-special-member-functions`             |
|  [03]   | Reference or `const` field of a copyable class | `cppcoreguidelines-avoid-const-or-ref-data-members`      |
|  [04]   | Variable, parameter, or binding name too short | `readability-identifier-length`                          |
|  [05]   | Lowercase literal suffix                       | `readability-uppercase-literal-suffix`                   |
|  [06]   | `using namespace` outside `std` literals       | `google-build-using-namespace`                           |
|  [07]   | Cognitive complexity past 25                   | `readability-function-cognitive-complexity`              |
|  [08]   | Read of a moved-from object                    | `bugprone-use-after-move`                                |
|  [09]   | `*` on an untested optional or expected        | `bugprone-unchecked-optional-access`                     |
|  [10]   | Owning raw pointer, `new`, `delete`            | `cppcoreguidelines-owning-memory`                        |
|  [11]   | Guard destroyed in its own statement           | `bugprone-unused-raii`                                   |
|  [12]   | Parameter copied and read alone                | `performance-unnecessary-value-param`                    |
|  [13]   | Literal standing for a constant                | `modernize-use-std-numbers`                              |
|  [14]   | Coroutine taking a reference                   | `cppcoreguidelines-avoid-reference-coroutine-parameters` |
|  [15]   | Lock held across a suspension point            | `misc-coroutine-hostile-raii`                            |
|  [16]   | Mutable namespace-scope variable               | `cppcoreguidelines-avoid-non-const-global-variables`     |
|  [17]   | Unit function no header declares               | `misc-use-internal-linkage`                              |
|  [18]   | Non-inline definition in a header              | `misc-definitions-in-headers`                            |
|  [19]   | Anonymous namespace in a header                | `misc-anonymous-namespace-in-header`                     |
|  [20]   | Stored callable capturing `this`               | `bugprone-capturing-this-in-member-variable`             |
|  [21]   | Default capture of `this`                      | `cppcoreguidelines-misleading-capture-default-by-value`  |
|  [22]   | Order read from pointers as keys               | `bugprone-nondeterministic-pointer-iteration-order`      |
|  [23]   | Objective-C `@throw`, `raise:format:`          | `google-objc-avoid-throwing-exception`                   |
|  [24]   | Public field beside a private one              | `misc-non-private-member-variables-in-classes`           |

- `CheckedReturnTypes` holds `std::expected`, `std::error_code`, `std::error_condition`, and `std::errc` by default, and a set value replaces that list
- `std::optional`, `std::unique_ptr`, and a project's outcome types report once `CheckedReturnTypes` names them, its functions once `CheckedFunctions` does
- `AllowCastToVoid` is off by default, so a `(void)` discard is a finding too
- `bugprone-unsafe-functions` reports byte functions by default under C11 Annex K alone, which no libc++ platform declares
- `portability-restrict-system-includes` allows every header by default, and `Includes` takes globs (`*,-sstream,-assert.h`)
- Classes declaring a destructor or any copy or move member declare all five, an `= delete` counting as declared
- `AllowImplicitlyDeletedCopyOrMove` passes a class whose base deletes copy and move, off by default
- Reference fields pass in a class deleting copy and move alone, and a copyable class borrows through `std::optional<T&>` or a view
- Naming reports configured kinds alone, skips overrides, and skips names `<Kind>IgnoredRegexp` lists
- `NestingThreshold` has no default, and `IgnoredExceptions` names each exception a project lets end the process
- `readability-function-size` counts the function body and each braced block inside it, lambda bodies included
- `readability-identifier-length` reports variables and parameters under 3 characters and bindings under 2, `_` aside
- `IgnoreClassesWithAllMemberVariablesBeingPublic` passes a class with every field public, off by default
- `readability-function-cognitive-complexity` counts conditionals a macro expands to, unless `IgnoreMacros` is on
- `readability-qualified-auto` looks through aliases by default, and libc++ declares array and string view iterators as pointers where the MSVC STL declares classes
- `clang-analyzer-core.NullDereference` reads a binding pack over a tuple-like type as undefined pointers, so binding packs bind aggregates alone
- `readability-static-accessed-through-instance` reports promise accesses the compiler writes into every coroutine

## [03]-[QUERY_CHECKS]

Rules no published check reads take a clang-tidy query check under `CustomChecks`, which runs with `--experimental-custom-checks` and reports as `custom-<name>`:

| [INDEX] | [RULE]                                                      | [NAME]               |
| :-----: | :---------------------------------------------------------- | :------------------- |
|  [01]   | `std::visit` over one variant                               | `member-visit`       |
|  [02]   | `std::get` or `std::get_if` on a variant                    | `variant-access`     |
|  [03]   | `std::holds_alternative`, `index()`, `is_same_v` branch     | `type-test`          |
|  [04]   | `dynamic_cast`, `typeid`                                    | `rtti`               |
|  [05]   | `const_cast`                                                | `const-cast`         |
|  [06]   | Copy constructor default-constructing a copyable base       | `base-copy`          |
|  [07]   | Unscoped `enum` outside `extern "C"`                        | `unscoped-enum`      |
|  [08]   | Union member access outside `extern "C"`                    | `union-access`       |
|  [09]   | `std::index_sequence`                                       | `index-sequence`     |
|  [10]   | Return type before a function's name                        | `leading-return`     |
|  [11]   | Raw pointer parameter or return                             | `nullable-pointer`   |
|  [12]   | `std::pair` or `std::tuple` in a signature                  | `pair-signature`     |
|  [13]   | `-1` or `npos` returned for absence                         | `sentinel-return`    |
|  [14]   | `throw`                                                     | `throw-expression`   |
|  [15]   | `at`, `value`, `std::stoi`                                  | `throwing-member`    |
|  [16]   | Static local that changes                                   | `static-local-state` |
|  [17]   | `mutable` lambda                                            | `lambda-state`       |
|  [18]   | Loop accumulating a scalar into an outer variable           | `loop-accumulator`   |
|  [19]   | Clock, environment, locale, or random read outside an entry | `ambient-input`      |
|  [20]   | `std::thread`, `detach`, `std::async`, sleep                | `stop-aware-thread`  |
|  [21]   | Symbol or class bound by name string                        | `runtime-binding`    |
|  [22]   | C declaration outside the interface's types and qualifiers  | `c-export`           |
|  [23]   | Attribute the project keeps out                             | `attribute-ban`      |
|  [24]   | Atomic operation stating no order                           | `atomic-order`       |
|  [25]   | `print`, `println`, `fputs`, or a stream in library code    | `library-output`     |

- Names state the rule, and a project's configuration file holds each query with its exemptions
- Query checks read what their rule forbids and skip what it permits, each exemption (a C declaration, an override) a matcher of its own
- Checks reading signatures skip overrides, whose base states the signature, and read a template's pattern alone

## [04]-[REVIEW]

Reviews hold each rule no warning or check reads:
- Order of a result never comes from iterating an unordered container, and one over hashed values reaches no check
- Failures precede the first write, and each bound (queue, cache, scratch, depth, loop count) arrives from an owner
- Parameters order dependencies, then policy, then the value, and a loop's accumulator owning storage is a local
- Coroutine values read before a suspension point and used after it, and work other code can run between
- Retry, timeout, and fallback sit in the application, and a library takes no hidden alternative path
- Literals stand in no formula another source states, and a stated tolerance or scale arrives from a caller

Forms the matchers cannot tell from permitted ones stay with review:
- `_Null_unspecified`, `_Nullable_result`, `clang::blocking`, `clang::allocating`, and `clang::nonallocating`, type attributes no registered matcher reads
- `#pragma clang assume_nonnull`, which leaves no node and makes each unqualified pointer in its region `_Nonnull`
- `lifetime_capture_by` naming `this`, `global`, or `unknown`, one attribute kind with the `lifetime_capture_by(p)` a capture needs
- `nothrow` outside a C header, which the tree holds as the exception specification `noexcept` writes
- `if constexpr (std::same_as<T, U>)`, as no registered matcher names a concept specialization
- `[[likely]]` on `return f(x)`, an attributed statement like the one `[[clang::musttail]]` marks
- Clock, environment, or random reads in an override of a template whose base parameter a project class fills
- `std::ignore = f()`, which `bugprone-unused-return-value` reads as a use of its result
- `const_cast` in a system header function's argument over an object the project itself holds `const`

## [05]-[SANITIZERS]

Sanitizer builds compile optimized with debug libc++ hardening, one sanitizer set per build:

| [INDEX] | [SANITIZERS]                                  | [REPORTS]                                                                    |
| :-----: | :-------------------------------------------- | :--------------------------------------------------------------------------- |
|  [01]   | `address`, `undefined`                        | Out of bounds, use after free, return, or scope, leak, initialization order  |
|  [02]   | `implicit-conversion`, `float-divide-by-zero` | Value changed by a conversion, division by zero                              |
|  [03]   | `nullability`, `local-bounds`                 | Null reaching `_Nonnull`, out of bounds in a local array                     |
|  [04]   | `thread`                                      | Data race, lock order inversion                                              |
|  [05]   | `realtime`                                    | Lock, allocation, or system call inside a `nonblocking` function at run time |
|  [06]   | `fuzzer-no-link`, `address`, `undefined`      | Crash or `address` report on an input libFuzzer generates                    |

- `undefined` reports signed overflow, a misaligned load, and a load of an invalid `bool` or enumerator, and leaves rows [02] and [03] to their own names
- `realtime` runs under LLVM's clang alone, with `[[clang::nonblocking]]` functions as its roots and `halt_on_error=1`
- `thread` shares no build with `address`, and `fuzzer-no-link` builds link `-fsanitize=fuzzer` in their harness alone
- Each sanitizer ends its process at the first report under `-fno-sanitize-recover=all` and `halt_on_error=1`
- `LSAN_OPTIONS=detect_leaks=1` enables leak detection, as `detect_leaks=1` in `ASAN_OPTIONS` ends every process on Windows
- Fuzz harnesses compile as an object library outside a fuzz build, so lint reads them
- Hardened libc++ traps a subscript past a container's bound in every hardened build, sanitized or not
- Release builds trap `std::unreachable` and a missing return through `-fsanitize=unreachable,return -fsanitize-trap=unreachable,return`, with no runtime library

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
- Probes hold a positive and a negative unit per check in scratch, each run as `clang-tidy --experimental-custom-checks --config-file=<config> <unit> -- -std=c++2c`
- `#pragma clang system_header` makes a probe header stand for an SDK header
