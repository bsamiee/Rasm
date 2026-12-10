# [CHECKS]

Compiler warnings, custom `clang-tidy` checks, `clang-format`, `clangd`, and `-fbounds-safety` each read dedicated configurations and fail builds cleanly without warning suppressions.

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
- `-Wnullability-extension` flags `_Nullable`/`_Nonnull` outside Objective-C; suppress when C23 headers target Swift and ClangSharp
- `-Wno-lifetime-safety-lifetimebound-violation` suppresses known Clang 23 false positives on `std::expected` and range adaptors
- `$<CXX_COMPILER_ID:Clang>` excludes Apple Clang (`AppleClang` in CMake), gating LLVM-only flags safely
- `CMAKE_COMPILE_WARNING_AS_ERROR` adds `-Werror`; `cmake --compile-no-warning-as-error` lifts it for one configure
- LLVM Clang flags pointer arithmetic under `-Wunsafe-buffer-usage`; enclose audited pointer-to-span bridges in `unsafe_buffer_usage` pragmas
- `-Wbounds-safety` / `-fbounds-safety` verifies `<ptrcheck.h>` `__counted_by` and `__sized_by` pointer bounds at compile and run time across C units

## [02]-[CLANG_TIDY_AND_CUSTOM_CHECKS]

`CMAKE_<LANG>_CLANG_TIDY` runs beside each compile unit (`C`, `CXX`, `OBJCXX`), and `CustomChecks` in `.clang-tidy` enforces repository invariants using AST `clang-query` matchers under `--experimental-custom-checks` and `--checks=custom-*`:
- Precompiled headers fail `clang-tidy`, so lint presets set `CMAKE_DISABLE_PRECOMPILE_HEADERS` to `true`
- Toolchains add `-stdlib++-isystem` matching the compiler resource dir so `clang-tidy` and the compiler parse identical `libc++` headers
- Configure `HeaderFilterRegex` (`--header-filter`) to match the project root; otherwise header defects stay silent
- Set `clang-analyzer-optin.performance.Padding:AllowedPad: 0` so C/C++/Metal ABI structs catch hidden padding early
- `WarningsAsErrors: '*'` fails builds on any finding; fix passes override with `--warnings-as-errors=-*` and `EXPORT_FIXES_DIR`
- `--verify-config` exits `1` when `.clang-tidy` lists `custom-*` in `Checks`, so keep `custom-*` in the launcher flag `--checks=custom-*`
- Add `ExtraArgs: [-Wno-lifetime-safety-lifetimebound-violation]` in `.clang-tidy` when older compile databases omit the flag

Core custom `clang-query` rules enforced across C23/C++26/Objective-C++26:

| [INDEX] | [CUSTOM_CHECK]            | [ENFORCED_RULE]                                                        |
| :-----: | :------------------------ | :--------------------------------------------------------------------- |
|  [01]   | `custom-c-export`         | Require `[[gnu::nothrow]]`, fixed-width ints, and nullability in `.h`  |
|  [02]   | `custom-try-boundary`     | Ban raw `try`/`catch` outside generic `boundary`/`contain` helpers     |
|  [03]   | `custom-type-name`        | Enforce `snake_case` in C, `Leading_upper_snake_case` in C++           |
|  [04]   | `custom-attribute-ban`    | Ban `[[nodiscard]]`, `gnu::visibility`, and suppression attributes     |
|  [05]   | `custom-member-visit`     | Require `.visit(...)` on `std::variant`, banning `std::get` / `get_if` |
|  [06]   | `custom-throw-expression` | Ban `throw` expressions inside domain code; return `std::expected`     |

```yaml
CustomChecks:
    - Name: try-boundary
      Query: |-
          let callableRecord recordType(hasDeclaration(cxxRecordDecl(anyOf(isLambda(), hasMethod(hasOverloadedOperatorName("()"))))))
          let callableType qualType(hasCanonicalType(anyOf(templateTypeParmType(), references(templateTypeParmType()), callableRecord, references(callableRecord), pointerType(pointee(functionType())), references(functionType()), references(qualType(hasCanonicalType(pointerType(pointee(functionType()))))))))
          let combinator functionDecl(anyOf(hasParent(functionTemplateDecl()), allOf(isTemplateInstantiation(), unless(cxxMethodDecl(ofClass(classTemplateSpecializationDecl()))))), hasAnyParameter(parmVarDecl(hasType(callableType))))
          match stmt(anyOf(cxxTryStmt(), objcTryStmt()), unless(forCallable(combinator)), unless(isExpansionInSystemHeader())).bind("try")
      Diagnostic:
          - BindName: try
            Message: 'Raw `try` outside a generic callable boundary combinator, wrap the throwing work through `boundary` or `contain`'
```

When linting SwiftPM C/Objective-C++ targets outside CMake:
- Split flags by extension: run `-x c-header` with `cFlags` on `.h`, `cFlags` on `.c`/`.m`, and `cxxFlags` on `.cpp`/`.mm` (never `-std=c23` on `.mm`)
- Append `['-isysroot', sdkPath, '-mmacosx-version-min=<ver>']` after `--` from `xcrun --sdk macosx --show-sdk-path` for `clang-tidy`

Checks reporting less on Objective-C++ than C++:

| [INDEX] | [CHECK]                                        | [FINDINGS]                    |
| :-----: | :--------------------------------------------- | :---------------------------- |
|  [01]   | `misc-include-cleaner`                         | Reports nothing               |
|  [02]   | `bugprone-raw-memory-call-on-non-trivial-type` | Reports nothing               |
|  [03]   | `modernize-avoid-c-style-cast`                 | Reports same-type casts alone |

`clang-apply-replacements` requires `--style=file` run from the directory holding `.clang-format`:
1. Configure a fix tree with `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<dir>` and `--warnings-as-errors=-*`
2. Run `clang-apply-replacements --format --style=file --remove-change-desc-files <dir>`

## [03]-[SWIFT_INTERFACE_AND_METAL_ANALYSIS]

Use `cpp:interoperability` for `swift-synthesize-interface` ABI verification and `cpp:metal` for `xcrun metal --analyze` flags and `.cfg` settings:
- Group `.metal` analysis and SwiftPM C/Objective-C++ `clang-tidy` runs in `hk` or build runners using per-extension flag splits and `--config`
- Re-run `swift-synthesize-interface` whenever `.h` headers or `.apinotes` files change, invalidating stale PCM caches on header edits

## [04]-[CLANG_FORMAT]

`BasedOnStyle` merges overrides over a base style:
- List options (`IncludeCategories`, `StatementMacros`) overlay the base list by index; shorter lists keep trailing base entries
- `diff <(clang-format --dump-config --style=<base>) <(clang-format --dump-config)` identifies entries restating defaults
- `RemoveParentheses: MultipleParentheses` preserves doubled parentheses around assignment conditions (`if ((a = b))`)

## [05]-[CLANGD]

`.clangd` fragments route folders to matching compilation databases (`xcode-lint`, `lint`, or custom Darwin JSON):

```yaml
If:
    PathMatch: (graphics|engine)/.*
CompileFlags:
    CompilationDatabase: .artifacts/cmake/xcode-lint
---
Diagnostics:
    MissingIncludes: Strict
    ClangTidy:
        FastCheckFilter: None
```

- Open files read updated `compile_commands.json` on next edit or save without restarting `clangd`
- Headers inherit compile flags from a `SOURCES` file-set entry or an including `.cpp`/`.mm` unit
- `clangd --check=<file> --check-locations=0 --check-warnings` prints exact editor diagnostics from the CLI

`FastCheckFilter: None` enables slow checks in editor diagnostics while leaving some checks exclusive to lint builds:

| [INDEX] | [CHECK]                              | [RUNS_IN]                                        |
| :-----: | :----------------------------------- | :----------------------------------------------- |
|  [01]   | `misc-include-cleaner`               | `MissingIncludes` and `UnusedIncludes` of clangd |
|  [02]   | `modernize-macro-to-enum`            | Lint tree                                        |
|  [03]   | `bugprone-use-after-move`            | Lint tree                                        |
|  [04]   | `bugprone-unchecked-optional-access` | Lint tree                                        |
