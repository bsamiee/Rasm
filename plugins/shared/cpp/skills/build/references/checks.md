# [CHECKS]

Covers compiler warnings, `clang-tidy`, `clang-format`, and `clangd`.

## [01]-[WARNINGS]

`-Weverything` minus documented exclusions enables every warning a compiler update adds:

```cmake
set(warnings
    -Weverything
    -Wno-c++98-compat-pedantic
    -Wno-padded
    -Wno-switch-default
    -Wno-pre-c23-compat
    -Wno-nullability-extension
    -Wno-objc-missing-property-synthesis
    "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,23>>:-Wno-lifetime-safety-lifetimebound-violation>"
    -ferror-limit=0
)
```

- `-Wswitch-default` demands a `default` branch, while `-Wcovered-switch-default` rejects one in exhaustive enum switches
- `-Wpre-c23-compat` flags C23 fixed-underlying-type enums, `[[attributes]]`, and `nullptr` in C23 builds
- `-Wnullability-extension` flags `_Nullable` and `_Nonnull` outside Objective-C, which C23 headers hold for Swift importers
- `-Wlifetime-safety-lifetimebound-violation` reports false positives on `std::expected` and range adaptors
- `$<CXX_COMPILER_ID:Clang>` excludes Apple Clang (`AppleClang` in CMake), gating LLVM-only flags safely
- `CMAKE_COMPILE_WARNING_AS_ERROR` adds `-Werror`; `cmake --compile-no-warning-as-error` lifts it for one configure
- `-Wunsafe-buffer-usage` flags pointer arithmetic, and `#pragma clang unsafe_buffer_usage begin` and `end` enclose one audited pointer-to-span bridge
- `-fbounds-safety` checks `__counted_by` and `__sized_by` bounds of `<ptrcheck.h>` at compile and run time in C units

## [02]-[CLANG_TIDY_AND_CUSTOM_CHECKS]

`CMAKE_<LANG>_CLANG_TIDY` runs beside each compile unit, and `CustomChecks` of `.clang-tidy` hold `clang-query` matchers that `--experimental-custom-checks` reads:
- `clang-tidy` fails on precompiled headers, so lint presets set `CMAKE_DISABLE_PRECOMPILE_HEADERS` to `true`
- Toolchains add `-stdlib++-isystem` matching the compiler resource dir so `clang-tidy` and the compiler parse identical `libc++` headers
- Configure `HeaderFilterRegex` (`--header-filter`) to match the project root; otherwise header defects stay silent
- Set `clang-analyzer-optin.performance.Padding:AllowedPad: 0` so C/C++/Metal ABI structs catch hidden padding early
- `WarningsAsErrors: '*'` fails builds on any finding; fix passes override with `--warnings-as-errors=-*` and `EXPORT_FIXES_DIR`
- `--verify-config` exits `1` on `custom-*` in `Checks`, so the launcher passes `--checks=custom-*`

Custom checks hold project rules no built-in check covers:

| [INDEX] | [CUSTOM_CHECK]            | [ENFORCED_RULE]                                                        |
| :-----: | :------------------------ | :--------------------------------------------------------------------- |
|  [01]   | `custom-c-export`         | Require `[[gnu::nothrow]]`, fixed-width ints, and nullability in `.h`  |
|  [02]   | `custom-try-boundary`     | Ban `try` outside a generic function taking the throwing work          |
|  [03]   | `custom-type-name`        | Enforce `snake_case` in C, `Leading_upper_snake_case` in C++           |
|  [04]   | `custom-attribute-ban`    | Ban `[[nodiscard]]`, `gnu::visibility`, and suppression attributes     |
|  [05]   | `custom-member-visit`     | Require `.visit(...)` on `std::variant`, banning `std::get` / `get_if` |
|  [06]   | `custom-throw-expression` | Ban `throw` expressions inside domain code; return `std::expected`     |

```yaml
CustomChecks:
    - Name: try-boundary
      Query: |-
          let generic qualType(anyOf(hasCanonicalType(templateTypeParmType()), references(templateTypeParmType())))
          let combinator functionDecl(hasParent(functionTemplateDecl()), hasAnyParameter(hasType(generic)))
          match stmt(anyOf(cxxTryStmt(), objcTryStmt()), unless(isInTemplateInstantiation()), unless(forCallable(combinator))).bind("try")
      Diagnostic:
          - BindName: try
            Message: 'Raw `try` outside a generic boundary combinator, pass the throwing work to `catching`'
```

When linting SwiftPM C/Objective-C++ targets outside CMake:
- Split flags by extension: C flags with `-x c-header` on `.h`, C flags on `.c` and `.m`, C++ flags on `.cpp` and `.mm`
- Append `-isysroot "$(xcrun --sdk macosx --show-sdk-path)" -mmacosx-version-min=<version>` after `--`

Checks reporting less on Objective-C++ than C++:

| [INDEX] | [CHECK]                                        | [FINDINGS]                    |
| :-----: | :--------------------------------------------- | :---------------------------- |
|  [01]   | `misc-include-cleaner`                         | Reports nothing               |
|  [02]   | `bugprone-raw-memory-call-on-non-trivial-type` | Reports nothing               |
|  [03]   | `modernize-avoid-c-style-cast`                 | Reports same-type casts alone |

`clang-apply-replacements` requires `--style=file` run from the directory holding `.clang-format`:
1. Configure a fix tree with `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<dir>` and `--warnings-as-errors=-*`
2. Run `clang-apply-replacements --format --style=file --remove-change-desc-files <dir>`

## [03]-[CLANG_FORMAT]

`BasedOnStyle` merges overrides over a base style:
- List options (`IncludeCategories`, `StatementMacros`) overlay the base list by index; shorter lists keep trailing base entries
- `diff <(clang-format --dump-config --style=<base>) <(clang-format --dump-config)` identifies entries restating defaults
- `RemoveParentheses: MultipleParentheses` preserves doubled parentheses around assignment conditions (`if ((a = b))`)

## [04]-[CLANGD]

`.clangd` fragments route each folder to the compile database of its lint tree:

```yaml
If:
    PathMatch: <folder>/.*
CompileFlags:
    CompilationDatabase: build/<preset>
---
Diagnostics:
    MissingIncludes: Strict
    ClangTidy:
        FastCheckFilter: None
```

- Open files read an updated `compile_commands.json` on their next edit or save
- Headers inherit compile flags from a `SOURCES` file-set entry or an including `.cpp`/`.mm` unit
- `clangd --check=<file> --check-locations=0 --check-warnings` prints exact editor diagnostics from the CLI

`FastCheckFilter: None` runs slow checks in the editor, and these checks still run elsewhere alone:

| [INDEX] | [CHECK]                              | [RUNS_IN]                                        |
| :-----: | :----------------------------------- | :----------------------------------------------- |
|  [01]   | `misc-include-cleaner`               | `MissingIncludes` and `UnusedIncludes` of clangd |
|  [02]   | `modernize-macro-to-enum`            | Lint tree                                        |
|  [03]   | `bugprone-use-after-move`            | Lint tree                                        |
|  [04]   | `bugprone-unchecked-optional-access` | Lint tree                                        |
