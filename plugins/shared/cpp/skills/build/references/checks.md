# [CHECKS]

Compiler warnings, clang-tidy, clang-format, and clangd each read their own configuration, and a finding fails a build only where a setting turns it into an error.

## [01]-[WARNINGS]

`-Weverything` minus a list turns on each warning a compiler release adds, and each removal states its reason:

```cmake
set(warnings
    -Weverything
    -Wno-c++98-compat-pedantic
    -Wno-padded
    -Wno-switch-default
    -Wno-pre-c23-compat
    "$<$<AND:$<CXX_COMPILER_ID:Clang>,$<VERSION_GREATER_EQUAL:$<CXX_COMPILER_VERSION>,<major>>>:-Wno-<warning>>"
    -ferror-limit=0
)
```

- `-Wswitch-default` asks for a `default` in each `switch`, and `-Wcovered-switch-default` refuses one in a switch naming every enumerator
- `-Wpre-c23-compat` reports each C23 form (a fixed enum type, `[[attribute]]`, `nullptr`) in a C23 build
- `$<CXX_COMPILER_ID:Clang>` excludes Apple's clang, which CMake names `AppleClang`, so a flag one compiler lacks takes a condition
- `-Wcompletion-handler` reads Objective-C methods alone and never runs in C++
- `CMAKE_COMPILE_WARNING_AS_ERROR` adds `-Werror` and `CMAKE_LINK_WARNING_AS_ERROR` the linker's form (`-Wl,-fatal_warnings` for Apple's linker), and `cmake --compile-no-warning-as-error` lifts the first for one configure

## [02]-[CLANG_TIDY]

`CMAKE_<LANG>_CLANG_TIDY` runs clang-tidy beside each compile of its language, and a finding counted as an error fails that compile:
- C, C++, Objective-C, and Objective-C++ each take their own variable, so a preset sets every language its targets compile
- Lint runs parse with the clang of clang-tidy, which refuses a precompiled header another compiler wrote, so a lint tree sets `CMAKE_DISABLE_PRECOMPILE_HEADERS`
- Headers report through each source including them, filtered by `HeaderFilterRegex`, and a check limited to main files reads none of them
- `WarningsAsErrors: '*'` fails a compile at each finding, and `--warnings-as-errors=-*` on a fix pass keeps it compiling to export every fix

Configuration facts the tool hides:
- `Checks` globs apply in order, the last match deciding a check, and `--checks=<globs>` on the command line appends to the file's list
- Aliases register their target check again, so an alias on beside its target runs twice, and options keyed by an alias name reach that alias alone
- `clang-analyzer-optin.core.EnumCastOutOfRange` reports each combination of a flag enum, unless the enum is `[[clang::flag_enum]]`
- `misc-include-cleaner`, `bugprone-raw-memory-call-on-non-trivial-type`, and lifetime analysis skip Objective-C++, and `modernize-avoid-c-style-cast` reports same-type casts alone there
- `--verify-config` reports a `custom-*` glob in `Checks` as matching no check and exits 1, so a launcher passes `--checks=custom-*`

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

Fixes apply after the build, as clang-tidy run per compile cannot rewrite a header more than one source includes:
1. Configure a second tree with `CMAKE_<LANG>_CLANG_TIDY_EXPORT_FIXES_DIR=<folder>` and `--warnings-as-errors=-*` in the launcher, and build it
2. Run `clang-apply-replacements --format --style=file --remove-change-desc-files <folder>`, as its style defaults to `LLVM` and `--format-style` of clang-tidy formats fixes it applies itself alone

## [03]-[CLANG_FORMAT]

`BasedOnStyle` merges a file over a base style, and the merge differs per option:
- `IncludeCategories` rows overlay the base style's rows by index, so a file stating fewer rows keeps the base's rows past its last
- `AttributeMacros` and `StatementMacros` replace the base's list
- `diff <(clang-format --dump-config --style=<base>) <(clang-format --dump-config)` lists every value a file changes, and a row missing from that diff restates a default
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

- Editors running clangd take a changed `compile_commands.json` with no restart, an open file reading its new command at its next edit or the save of another file
- `FastCheckFilter: None` runs checks clangd marks slow, and clangd still turns off `misc-include-cleaner`, `modernize-macro-to-enum`, `bugprone-use-after-move`, and `bugprone-unchecked-optional-access`
- Headers take the command of a source unit holding them, so a header a `SOURCES` file set compiles reads its own flags
- `clangd --check=<file> --check-locations=0 --check-warnings` prints each diagnostic the editor shows as `E[<time>] [<name>] Line <line>: <text>`, the editor's verdict for one file in a script
