---
name: debugging
description: "Use when Swift code misbehaves at runtime and its cause is unproven (failing or crashing test, trap, thrown error, hung task, data race, executor violation, leak), covering Swift sessions, test runners, error and failure stops, sanitizers, backtraces, and dSYMs"
---

# [SWIFT_DEBUGGING]

Covers Swift executables, test bundles, and apps on macOS, debugged under the `lldb-dap` of `xcode-select`'s Xcode. Use `tool:debugging` for the method, session answers, crash reports, and LLDB outside a session. Use `swift:testing` for test selection, plans, and result bundles.

[REFERENCES]:
- [01]-[CONCURRENCY](references/concurrency.md): Task trees, hung tasks, executor violations, and races
- [02]-[MEMORY](references/memory.md): Leaks, retain cycles, growth, and allocation stacks
- [03]-[INSTRUMENTS](references/instruments.md): `xctrace` traces, Release SIL/OSSA inspection, SwiftUI slow paths
- [04]-[GPU_AND_INTEROPERABILITY](references/gpu-and-interoperability.md): Metal 4 validation, GPU capture, mixed C++ ABI symbols

## [01]-[GATE]

Facts read before a session, in order:
1. `xcrun lldb --no-lldbinit -b -o version` prints an `Apple Swift version` line with the `swiftlang` build `xcrun swift --version` prints
    - Builds differ -> `xcode-select -s <Xcode>` or `DEVELOPER_DIR` selects the Xcode that built the program
2. Build folder of the code under suspicion:
    - SwiftPM -> `swift build --build-tests`, then `swift build --show-bin-path` names the folder holding `<product>` and `<Target>.xctest`
    - Xcode app scheme -> `xcodebuild -showBuildSettings -json` reads `BUILT_PRODUCTS_DIR` and `SWIFT_OPTIMIZATION_LEVEL`, where `-Onone` keeps locals
    - Xcode package scheme -> `-showBuildSettings` is empty, and the DerivedData folder whose `WorkspacePath` matches holds `Build/Products/Debug`

```bash
xcodebuild -showBuildSettings -json -scheme <scheme> -configuration Debug -destination 'generic/platform=macOS' \
  | jq -r '.[0].buildSettings | .BUILT_PRODUCTS_DIR, .SWIFT_OPTIMIZATION_LEVEL'
for f in ~/Library/Developer/Xcode/DerivedData/*/info.plist; do
  echo "$(plutil -extract WorkspacePath raw -o - "$f") $(dirname "$f")"
done
```

## [02]-[ROUTES]

One route per question:

| [INDEX] | [QUESTION]                                              | [ROUTE]                                  |
| :-----: | :------------------------------------------------------ | :--------------------------------------- |
|  [01]   | Executable computes a wrong value or exits wrong        | Program launch                           |
|  [02]   | XCTest case or Swift Testing test fails or crashes      | Test runner launch                       |
|  [03]   | Error thrown, origin unknown                            | Filter `swift_throw`                     |
|  [04]   | Trap, `fatalError`, force unwrap, index out of range    | Launch with no breakpoint                |
|  [05]   | Race in unsafe code, memory error, off-main UI call     | Sanitizer or checker launch              |
|  [06]   | Crash in a shell or test run with no session            | `SWIFT_BACKTRACE`                        |
|  [07]   | Installed app crashed, or a binary lacks debug info     | Archived dSYM                            |
|  [08]   | Task hangs, actor stalls, executor violation, data race | `references/concurrency.md`              |
|  [09]   | Memory grows or leaks                                   | `references/memory.md`                   |
|  [10]   | Interface hangs, Release SIL/OSSA, SwiftUI redraws      | `references/instruments.md`              |
|  [11]   | GPU fault, Metal 4 capture, shader validation           | `references/gpu-and-interoperability.md` |
|  [12]   | Mixed Swift, C++, or Objective-C++ symbol/ABI fault     | `references/gpu-and-interoperability.md` |

## [03]-[PROGRAMS]

Executables launch from the build folder of `[01]`:
- Apps launch by their executable, `<App>.app/Contents/MacOS/<App>`, built Debug
- `lldb-dap` advertises exception filters `swift_throw`, `swift_catch`, `objc_throw`, `objc_catch`, `cpp_throw`, `cpp_catch`

## [04]-[TESTS]

Test bundles launch with their breakpoints as executables do, `program` and `args` from the table:

| [INDEX] | [RUNS]                  | [PROGRAM] | [ARGS]                                                                                |
| :-----: | :---------------------- | :-------- | :------------------------------------------------------------------------------------ |
|  [01]   | Every test of a bundle  | `$AGENT`  | `$BUNDLE`                                                                             |
|  [02]   | One XCTest case         | `$AGENT`  | `-XCTest <Class>/<method> $BUNDLE`                                                    |
|  [03]   | Swift Testing by filter | `$HELPER` | `--test-bundle-path $BINARY --filter <regex> $BINARY --testing-library swift-testing` |

```bash
AGENT="$(xcode-select -p)/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
HELPER="$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
BUNDLE="<bin>/<Target>.xctest"
BINARY="$BUNDLE/Contents/MacOS/<Target>"
PLATFORM="$(xcrun --show-sdk-platform-path)"
```

- `args` takes each word of a row as one string, with shell values expanded
- Whole-bundle runs run XCTest cases first, then Swift Testing tests in parallel, and `-XCTest` selection runs no Swift Testing test
- `--filter` matches the ids `swift test list` prints (`<Target>.<Suite>/<test>()`)
- `$HELPER` launches take `env` `DYLD_FRAMEWORK_PATH` `$PLATFORM/Developer/Library/Frameworks` and `DYLD_LIBRARY_PATH` `$PLATFORM/Developer/usr/lib`
- Missing `DYLD_FRAMEWORK_PATH` yields `Fatal error: Failed to open test bundle` naming `XCTest.framework`
- Missing `DYLD_LIBRARY_PATH` yields `Fatal error: Failed to open test bundle` naming `libXCTestSwiftSupport.dylib`

Failure stops take `function`:
- `failureBreakpoint` stops on each failed Swift Testing expectation and `_XCTFailureBreakpoint` on each XCTest failure, above the test's frame
- Lines holding a macro (`#expect`, `#require`) bind inside its expansion and answer `bound, moved to line <n>`, the test's locals one frame down

## [05]-[VALUES]

Reads at a stop, in order:
1. `evaluate` compiles Swift in the frame and runs it: `order.items.count * 10` answers `result: 30, type Int`
2. `repl` `frame variable <name>` prints the whole value from debug information and runs no code
3. `repl` `po <expression>` prints through `CustomDebugStringConvertible` or `Mirror`, running code in the process

- Top frame without source -> `read` `scopes` of the first frame with a path
- Locals missing or lines jumping -> check build optimization and rebuild with `-Onone` if enabled
- Async locals can lack debug locations at `-Onone`
- `next` over an `await` can stop on later lines before its task suspends, with their locals unassigned
- Tasks resume at their `await` line, possibly on another thread, and `language swift task info` through `repl` prints the id identifying a task

## [06]-[ERRORS]

Thrown errors stop through filter `swift_throw`:
- Untyped throw -> frame 0 `swift_willThrow`, frame 1 the throwing line
- Typed throw (`throws(E)`) -> frames 0 and 1 in runtime code, frame 2 the throwing line
- First stops can come from a framework's own throws it catches -> read frames down to one with a path before the next `continue`
- `swift_catch` can stay unresolved. Set a breakpoint on the first executable line in `catch` and print its error binding through `repl` (`po error`)

Traps (`fatalError`, `precondition`, force unwrap, index out of range, overflow) stop with no breakpoint:
- State reads `stopped, breakpoint, Fatal error: <message>`, or `exception, EXC_BREAKPOINT` for a trap with no message
- First program frame under runtime frames is the cause

## [07]-[SANITIZERS]

Sanitizer runs follow a reproduction without one, as instrumentation changes timing:

| [INDEX] | [QUESTION]                                             | [SWIFTPM]              | [XCODEBUILD]                            |
| :-----: | :----------------------------------------------------- | :--------------------- | :-------------------------------------- |
|  [01]   | Race past `nonisolated(unsafe)`, locks, C, Objective-C | `--sanitize=thread`    | `-enableThreadSanitizer YES`            |
|  [02]   | Use after free or overflow in unsafe pointers or C     | `--sanitize=address`   | `-enableAddressSanitizer YES`           |
|  [03]   | Undefined behavior of C-family code                    | `--sanitize=undefined` | `-enableUndefinedBehaviorSanitizer YES` |

- Sessions stop at each report, a race reading `stopped, breakpoint, Swift access race detected` with report text in output
- First program frame under sanitizer frames holds one access, and report text names the conflicting thread's access
- Test plans set `threadSanitizerEnabled`, `addressSanitizer` `{"enabled": true}`, or `undefinedBehaviorSanitizerEnabled` in `defaultOptions`
- Thread and address sanitizers refuse to build together (`argument '-sanitize=thread' is not allowed with '-sanitize=address'`)
- Sanitized bundles under a hand-launched `$AGENT` abort with `Interceptors are not working` -> set the printed `DYLD_INSERT_LIBRARIES` path in `env`
- `xcrun` drops `DYLD_*` variables, so a shell run starts `$AGENT` by its path

Off-main AppKit and UIKit calls stop through Main Thread Checker:
- `env` `DYLD_INSERT_LIBRARIES` `$(xcode-select -p)/usr/lib/libMainThreadChecker.dylib` loads the checker into a launch
- Stops read `<Class>.<method> must be used from main thread only`, the first program frame under checker frames holding the call
- `xcodebuild` test runners load the checker unless plan option `mainThreadCheckerEnabled` is `false`, and its report fails no test

## [08]-[BACKTRACES]

Swift's runtime prints a crash of a process with no session attached:
- `SWIFT_BACKTRACE=enable=yes,interactive=no` prints the crashed thread with file and line, `format=json` as one JSON object
- `xcodebuild` passes a variable to its test runner under the prefix `TEST_RUNNER_` alone (`TEST_RUNNER_SWIFT_BACKTRACE=enable=yes`)
- Default `enable=tty` prints only the `Fatal error` line without a terminal, and traps exit with status 133
- Capture programmatic traces in process via `Runtime.Backtrace.capture(algorithm: .auto)` and symbolicate lazily off hot paths

## [09]-[SYMBOLS]

Installed apps come from an archive, which strips each binary and leaves build object files behind, so file and line come from the archive's dSYM:
1. `xcrun dwarfdump --uuid <App>.app/Contents/MacOS/<App> <archive>.xcarchive/dSYMs/<App>.app.dSYM` prints equal UUIDs per architecture
2. Crash report -> `tool:debugging` symbolication with that dSYM
3. Session on a binary without debug information -> breakpoints stay `pending`
4. `repl` `target symbols add <dSYM>` adds the dSYM, and pending breakpoints bind

Archived and exported apps carry no `get-task-allow`, so sessions take a Debug build of the same source.
