# [CHECKS]

Compiler warnings, clang-tidy, clang-format, and clangd each read their own configuration, and a finding fails a build only where a setting makes it an error.

## [01]-[WARNINGS]

`-Weverything` minus a list turns on each warning a compiler release adds, and each removal states its reason:

```cmake
set(warnings
    -Weverything
    -Wno-c++98-compat-pedantic
    -Wno-padded
    -Wno-switch-default
    -Wno-pre-c23-compat
    -Wno-declaration-after-statement
    -Wno-implicit-void-ptr-cast
    "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,<major>>>:-Wno-<warning>>"
    -ferror-limit=0
)
```

- `-Wswitch-default` asks for a `default` in each `switch`, and `-Wcovered-switch-default` refuses one in a switch naming every enumerator
- `-Wpre-c23-compat` reports each C23 form (a fixed enum type, `[[attribute]]`, `nullptr`) in a C23 build
- `-Wdeclaration-after-statement` and `-Wimplicit-void-ptr-cast` report valid C that C89 or C++ refuses (a late declaration, `void *` to `T *`)
- `$<CXX_COMPILER_ID:Clang>` excludes Apple's clang, which CMake names `AppleClang`, so a flag one compiler lacks takes a condition
- `CMAKE_COMPILE_WARNING_AS_ERROR` adds `-Werror`, and `cmake --compile-no-warning-as-error` lifts it for one configure
- LLVM clang reports C pointer subscripts under `-Wunsafe-buffer-usage`, and `#pragma clang unsafe_buffer_usage begin` and `end` enclose audited code
- `-Wthread-safety-negative` asks each function locking a mutex for `requires_capability(!<mutex>)`, which callers that cannot name it never repeat
- `-Wallocator-wrappers` stays a warning under `-Werror` and `-Werror=allocator-wrappers`, so a passing build can still print it

## [02]-[CLANG_TIDY]

`CMAKE_<LANG>_CLANG_TIDY` runs clang-tidy beside each compile of its language, and a finding counted as an error fails that compile:
- C, C++, Objective-C, and Objective-C++ each take their own variable, so a preset sets every language its targets compile
- Precompiled headers another compiler wrote fail clang-tidy, so a lint tree sets `CMAKE_DISABLE_PRECOMPILE_HEADERS`
- Each clang-tidy binary reads the libc++ headers beside it, so one installed apart from the compiler parses against the SDK's libc++
- Toolchains add `-stdlib++-isystem <resource-dir>/../../../include/c++/v1` from the compiler's `-print-resource-dir`, so both read one libc++
- Headers report through each source including them, filtered by `HeaderFilterRegex`, and a check limited to main files reads none of them
- `WarningsAsErrors: '*'` fails a compile at each finding, and `--warnings-as-errors=-*` on a fix pass keeps it compiling to export every fix

Configuration facts the tool hides:
- `Checks` globs apply in order, the last match deciding a check, and `--checks=<globs>` on the command line appends to the file's list
- Aliases register their target check again, so an alias on beside its target runs twice, and options keyed by an alias name reach that alias alone
- `clang-analyzer-optin.core.EnumCastOutOfRange` reports each combination of a flag enum, unless the enum is `[[clang::flag_enum]]`
- `--verify-config` reports each `custom-*` glob as matching no check and exits 1, so `Checks` omits it and the launcher passes `--checks=custom-*`

Checks report less on Objective-C++ sources than on the same code as C++:

| [INDEX] | [CHECK]                                        | [FINDINGS]                    |
| :-----: | :--------------------------------------------- | :---------------------------- |
|  [01]   | `misc-include-cleaner`                         | Reports nothing               |
|  [02]   | `bugprone-raw-memory-call-on-non-trivial-type` | Reports nothing               |
|  [03]   | `modernize-avoid-c-style-cast`                 | Reports same-type casts alone |

Custom checks are clang-query matchers under `CustomChecks`, named `custom-<Name>`, and run under `--experimental-custom-checks` once a glob names them:

```yaml
CustomChecks:
    - Name: runtime-binding
      Query: |-
          match callExpr(callee(functionDecl(hasAnyName("::dlopen", "::dlsym")))).bind("binding")
      Diagnostic:
          - BindName: binding
            Message: 'Symbol bound by name at run time, name it in code'
```

`clang-apply-replacements` formats in LLVM style without `--style`, whatever its help states, and `--style=file` reads `.clang-format` from the current folder up, never from the fixed file's folder.

Fixes apply after the build, as clang-tidy run per compile cannot rewrite a header more than one source includes:
1. Configure a second tree with `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<folder>` and `--warnings-as-errors=-*` in the launcher, and build it
2. Run `clang-apply-replacements --format --style=file --remove-change-desc-files <folder>` from the folder holding `.clang-format`

## [03]-[CLANG_FORMAT]

`BasedOnStyle` merges a file over a base style:
- List options (`IncludeCategories`, `StatementMacros`) overlay the base's list by index, so a shorter list keeps the base's later entries
- `diff <(clang-format --dump-config --style=<base>) <(clang-format --dump-config)` omits each file row that restates a default
- `RemoveParentheses: MultipleParentheses` keeps the doubled parentheses of an assignment in a condition (`if ((a = b))`)

## [04]-[CLANGD]

`.clangd` fragments apply in order, and each `If` block routes folders to the tree whose compile commands they need:

```yaml
If:
    PathMatch: libs/.*
CompileFlags:
    CompilationDatabase: build/lint
---
Diagnostics:
    MissingIncludes: Strict
    ClangTidy:
        FastCheckFilter: None
```

- Open files in clangd read a changed `compile_commands.json` with no restart, at their next edit or another file's save
- Headers take the command of a source unit holding them, so a header a `SOURCES` file set compiles reads its own flags
- `clangd --check=<file> --check-locations=0 --check-warnings` prints each diagnostic the editor shows as `E[<time>] [<name>] Line <line>: <text>`

`FastCheckFilter: None` runs checks clangd marks slow, and clangd still turns off checks another tool runs:

| [INDEX] | [CHECK]                              | [RUNS_IN]                                        |
| :-----: | :----------------------------------- | :----------------------------------------------- |
|  [01]   | `misc-include-cleaner`               | `MissingIncludes` and `UnusedIncludes` of clangd |
|  [02]   | `modernize-macro-to-enum`            | Lint tree                                        |
|  [03]   | `bugprone-use-after-move`            | Lint tree                                        |
|  [04]   | `bugprone-unchecked-optional-access` | Lint tree                                        |
