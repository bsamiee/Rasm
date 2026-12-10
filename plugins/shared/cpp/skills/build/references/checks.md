# [CHECKS]

Covers compiler warnings, `clang-tidy`, `clang-format`, and `clangd`.

## [01]-[WARNINGS]

Select compiler warning groups that apply to each language and standard. With `-Weverything`, incompatible groups cannot all hold at once:
- `-Wswitch-default` demands a `default` branch, while `-Wcovered-switch-default` rejects one in exhaustive enum switches
- `-Wpre-c23-compat` flags C23 fixed-underlying-type enums, `[[attributes]]`, and `nullptr` in C23 builds
- `-Wnullability-extension` flags `_Nullable` and `_Nonnull` outside Objective-C, which C23 headers hold for Swift importers
- Use `$<COMPILE_LANG_AND_ID:CXX,Clang>` for LLVM-only C++ options and corresponding expressions for other languages
- `CMAKE_COMPILE_WARNING_AS_ERROR` enables compiler warnings as errors, and fixes address their cause or rebuild a faulty rule
- `-Wunsafe-buffer-usage` detects unsafe buffer operations; keep buffers in owning containers or bounded views and validate native extents
- `-fbounds-safety` checks `__counted_by` and `__sized_by` bounds of `<ptrcheck.h>` at compile and run time in C units

## [02]-[CLANG_TIDY_AND_CUSTOM_CHECKS]

`CMAKE_<LANG>_CLANG_TIDY` runs with Ninja or Make compilation, and `CustomChecks` of `.clang-tidy` hold `clang-query` matchers that `--experimental-custom-checks` reads:
- Precompiled headers depend on compiler and language options, so lint presets set `CMAKE_DISABLE_PRECOMPILE_HEADERS` to `true`
- Toolchains set `-stdlib++-isystem` to the selected compiler's libc++ include directory so compiler and linter parse the same headers
- `HeaderFilterRegex` selects header diagnostics and defaults to `.*`; system headers require `SystemHeaders`
- Set `clang-analyzer-optin.performance.Padding:AllowedPad: 0` for C and C++ ABI padding; verify host-shared layouts with compile-time assertions
- `WarningsAsErrors: '*'` fails builds on any finding; fix passes override with `--warnings-as-errors=-*` and `EXPORT_FIXES_DIR`
- Run `--verify-config --experimental-custom-checks` without a command-line `custom-*` glob, then run custom checks on source

Custom checks hold project rules no built-in check covers:

| [INDEX] | [CUSTOM_CHECK]            | [ENFORCED_RULE]                                                       |
| :-----: | :------------------------ | :-------------------------------------------------------------------- |
|  [01]   | `custom-c-export`         | Require `[[gnu::nothrow]]`, fixed-width ints, and nullability in `.h` |
|  [02]   | `custom-try-boundary`     | Ban `try` outside a generic function taking the throwing work         |
|  [03]   | `custom-type-name`        | Enforce `snake_case` in C, `Leading_upper_snake_case` in C++          |
|  [04]   | `custom-attribute-ban`    | Ban `[[nodiscard]]`, `gnu::visibility`, and suppression attributes    |
|  [05]   | `custom-member-visit`     | Require `.visit(...)` on one `std::variant`                           |
|  [06]   | `custom-variant-access`   | Require sum elimination in place of `std::get` and `get_if`           |
|  [07]   | `custom-throw-expression` | Ban `throw` expressions inside domain code; return `std::expected`    |

Read the owning `CustomChecks` query instead of copying matchers. Run checks against valid and invalid forms of each rule, with the source's compiler flags.

When linting SwiftPM C/Objective-C++ targets outside CMake:
- Split flags by extension: C flags with `-x c-header` on `.h`, C flags on `.c` and `.m`, C++ flags on `.cpp` and `.mm`
- Append `-isysroot "$(xcrun --sdk macosx --show-sdk-path)" -mmacosx-version-min=<version>` after `--`

Checks reporting less on Objective-C++ than C++:

| [INDEX] | [CHECK]                                        | [FINDINGS]                    |
| :-----: | :--------------------------------------------- | :---------------------------- |
|  [01]   | `misc-include-cleaner`                         | Reports nothing               |
|  [02]   | `bugprone-raw-memory-call-on-non-trivial-type` | Reports nothing               |
|  [03]   | `modernize-avoid-c-style-cast`                 | Reports same-type casts alone |

Apply exported fixes with `clang-apply-replacements`:
1. Configure a fix tree with `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<dir>` and `--warnings-as-errors=-*`
2. Run `clang-apply-replacements --format --style=file --style-config=<root> <dir>` and rerun lint with warnings as errors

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
