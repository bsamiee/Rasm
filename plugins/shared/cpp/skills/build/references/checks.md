# [CHECKS]

## [01]-[WARNINGS]

Select warning groups by language, standard, and compiler.

- `-Wswitch-default` demands a `default` branch, while `-Wcovered-switch-default` rejects one in exhaustive enum switches
- `-Wpre-c23-compat-pedantic` checks compatibility with earlier C standards, including fixed-underlying-type enums, `[[attributes]]`, and `nullptr`
- `-Wnullability-extension` flags Clang's nullability type qualifiers outside Objective-C, including in C headers with Swift import annotations
- Use `$<COMPILE_LANG_AND_ID:CXX,Clang>` for upstream Clang's C++ options and `AppleClang` for Apple Clang
- Use owning containers or bounded views for C++ buffers flagged by `-Wunsafe-buffer-usage`. Validate the extent before constructing a view
- With `-fbounds-safety`, annotate C pointers using `<ptrcheck.h>`. Use `__counted_by` for element counts and `__sized_by` for byte counts

## [02]-[CLANG_TIDY_AND_CUSTOM_CHECKS]

Set `CMAKE_<LANG>_CLANG_TIDY` to a semicolon-separated command in a Ninja or Make lint preset. For a standalone run, use `clang-tidy -p <tree> <file>`.

- Without a compilation database, pass compiler flags after `--`, including language, standard, sysroot, and deployment target
- Set `-stdlib++-isystem <dir>` when libc++ lives outside the linter's search path. Use the selected compiler's libc++ headers
- Use `CMAKE_DISABLE_PRECOMPILE_HEADERS` when clang-tidy cannot read the compiler's precompiled headers
- Use `HeaderFilterRegex` to restrict header diagnostics. System header diagnostics also require `SystemHeaders`
- Enable query-based checks with `--experimental-custom-checks`. Each `CustomChecks` entry names a check, a `clang-query` matcher, and diagnostics
- Select each query with `custom-<name>` in `Checks`. Match each diagnostic's `BindName` to a binding in the query
- `--verify-config` validates built-in options without parsing `CustomChecks` queries, so verify queries with `clang-tidy --experimental-custom-checks --config-file=.clang-tidy --checks='-*,custom-*' --warnings-as-errors='*' --quiet /dev/null -- -xc++`
- Standalone SwiftPM C and Objective-C++ targets outside CMake trees pass `-isysroot`, clang's `-resource-dir`, `-fobjc-arc -fmodules` (with `-fno-cxx-modules` on `.mm`), target `-I` paths, `-std=`, and `-mmacosx-version-min=`, while targets sharing a folder with `CMakeLists.txt` take checks from that CMake lint preset alone
- In a fix preset, set `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<dir>` and append `--warnings-as-errors=-*` to collect diagnostic fixes
- Apply them with `clang-apply-replacements --format --style=file --style-config=<root> <dir>`

### [02.1]-[HEADER_DIAGNOSTICS]

Checks limited to the main file need a compilation entry for the header.

- Add headers to `FILE_SET <set> TYPE SOURCES` in lint trees. Set `LANGUAGE` on sets with one language or on individual headers in mixed sets
- With Clang, select `-xc-header`, `-xc++-header`, or `-xobjective-c++-header` and pass `SHELL:-Xclang -emit-obj` to emit an object
- For a header-only library, put the source set on an object target that links the interface target
- Pure Metal headers take diagnostics from the Metal compiler

## [03]-[CLANG_FORMAT]

`BasedOnStyle` merges overrides into the base style.

- Lists such as `IncludeCategories` and `StatementMacros` overlay base lists by index. Inspect trailing entries in the effective configuration
- `diff <(clang-format --dump-config --style=<base>) <(clang-format --dump-config)` identifies entries restating defaults
- `RemoveParentheses: MultipleParentheses` preserves doubled parentheses around assignment conditions (`if ((a = b))`)

## [04]-[CLANGD]

Route each folder to its compilation database with a `.clangd` fragment.

```yaml
If:
    PathMatch: <folder>/.*
CompileFlags:
    CompilationDatabase: build/<preset>
---
Diagnostics:
    MissingIncludes: Strict
    ClangTidy:
        ExperimentalCustomChecks: true
        FastCheckFilter: Loose
```

- Without a direct header entry, clangd can borrow a compile command from an including source or infer one from a similarly named file
- Use `clangd --check=<file>` to inspect the selected command and diagnose a single file
- Query-based checks require `FastCheckFilter: Loose` or `None`, and the lint build runs the full check set
