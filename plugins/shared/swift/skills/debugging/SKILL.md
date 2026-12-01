---
name: debugging
description: "Use when Swift code misbehaves at runtime and its cause is unproven (failing or crashing test, trap, thrown error, hung task, data race, executor violation, leak), covering Swift sessions of the debugger server, test runners, error and failure stops, sanitizers, backtraces, and dSYMs"
---

# [SWIFT_DEBUGGING]

Covers Swift executables, test bundles, and apps on macOS, which server `debugger` drives for `language` `swift` through the `lldb-dap` of `xcode-select`'s Xcode. Use `tool:debugging` for the method, session lifecycle, breakpoint kinds, detach, attach rules, crash reports, and LLDB outside a session. Use `swift:testing` for test selection, plans, and result bundles.

[REFERENCES]:
- [01]-[CONCURRENCY](references/concurrency.md): Task trees, hung tasks, executor violations, and races
- [02]-[MEMORY](references/memory.md): Leaks, retain cycles, growth, and allocation stacks
- [03]-[INSTRUMENTS](references/instruments.md): Traces recorded and read with `xctrace`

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

| [INDEX] | [QUESTION]                                              | [ROUTE]                     |
| :-----: | :------------------------------------------------------ | :-------------------------- |
|  [01]   | Executable computes a wrong value or exits wrong        | Program launch              |
|  [02]   | XCTest case or Swift Testing test fails or crashes      | Test runner launch          |
|  [03]   | Error thrown, origin unknown                            | Filter `swift_throw`        |
|  [04]   | Trap, `fatalError`, force unwrap, index out of range    | Launch with no breakpoint   |
|  [05]   | Race in unsafe code, memory error, off-main UI call     | Sanitizer or checker launch |
|  [06]   | Crash in a shell or test run with no session            | `SWIFT_BACKTRACE`           |
|  [07]   | Installed app crashed, or a binary lacks debug info     | Archived dSYM               |
|  [08]   | Task hangs, actor stalls, executor violation, data race | `references/concurrency.md` |
|  [09]   | Memory grows or leaks                                   | `references/memory.md`      |
|  [10]   | Interface hangs, work is slow, timing decides           | `references/instruments.md` |

## [03]-[PROGRAMS]

Executables launch with their breakpoints, bound before the program runs:

```json
{
    "action": "launch",
    "language": "swift",
    "program": "<bin>/<product>",
    "args": ["<arg>"],
    "breakpoints": [{ "file": "<source>", "statement": "<line text>" }]
}
```

- Apps launch by their executable, `<App>.app/Contents/MacOS/<App>`, built Debug
- Answers open with `state: stopped, breakpoint, breakpoint <n>.<m>`, then frames, then the top frame's locals
- Rows `frames <a>-<b>: external, no source` hold runtime and SDK frames, and the first numbered frame with a path is program code
- `exceptions` takes the filters Swift sessions declare: `swift_throw`, `swift_catch`, `objc_throw`, `objc_catch`, `cpp_throw`, `cpp_catch`
- Output line `Process <pid> exited with status = <code>` holds the exit code
- Answer `stale build: <source> newer than <program>` -> a breakpoint file changed after the build, so build again

## [04]-[TESTS]

Test bundles run inside a toolchain binary older than any source, so the server refuses line breakpoints given at launch as stale. Sessions start stopped and take breakpoints after:
1. `session` launch with `program` and `args` from the table and `stop_on_entry` `true`: answer `stopped, exception, signal SIGSTOP` at `_dyld_start`
2. `breakpoints` `{"add": [{"file": "<source>", "statement": "<line text>"}]}`: answer `pending` until the bundle loads
3. `resume` `{"action": "continue"}`: answer `stopped, breakpoint` inside the test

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
- Either variable missing -> stop `Fatal error: Failed to open test bundle` naming `XCTest.framework`
- Bundles take no stale check, so build them before each launch

Failure stops, as `functions` on the launch or through `breakpoints`:
- `failureBreakpoint` stops on each failed Swift Testing expectation and `_XCTFailureBreakpoint` on each XCTest failure, above the test's frame
- Lines holding a macro (`#expect`, `#require`) bind inside its expansion and answer `bound, moved to line <n>`, the test's locals one frame down

## [05]-[VALUES]

Reads at a stop, in order:
1. Snapshot rows `local <name>: <summary>, type <type>, ref <n>`, expanded by `read` `{"of": "value", "reference": <n>}`
2. `evaluate` `{"expression": "<swift>"}` compiles Swift in the frame and runs it: `order.items.count * 10` answers `result: 30, type Int`
3. `evaluate` `{"expression": "frame variable <name>", "context": "repl"}` prints the whole value from debug information and runs no code
4. `po <expression>` through `repl` prints through `CustomDebugStringConvertible` or `Mirror`, running code in the process

- Frame indexes of `read` scopes and `evaluate` count from the stack's top, as `thread backtrace -c <n>` through `repl` numbers them
- Top frame without source -> `read` `{"of": "scopes", "frame": <n>, "scope": "Locals"}` at the first frame with a path
- Locals missing or lines jumping -> optimized build, rebuild with `-Onone`
- `next` over an `await` can stop on later lines before its task suspends, with their locals unassigned
- Tasks resume at their `await` line, possibly on another thread, and `language swift task info` through `repl` prints the id identifying a task

## [06]-[ERRORS]

Thrown errors stop through filter `swift_throw`, set in the launch's `exceptions` or by `breakpoints` `{"exceptions": ["swift_throw"]}`:
- Untyped throw -> frame 0 `swift_willThrow`, frame 1 the throwing line
- `po $arg1` through `repl` at `swift_willThrow` prints an untyped error
- Typed throw (`throws(E)`) -> frames 0 and 1 in runtime code, frame 2 the throwing line
- First stops can come from a framework's own throws it catches -> read frames down to one with a path before the next `continue`
- `swift_catch` stops where a `catch` receives an error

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
- Default `enable=tty` prints only the `Fatal error` line without a terminal, and traps exit with status 133
- `xcodebuild` starts test runners without shell variables, and `TEST_RUNNER_SWIFT_BACKTRACE=<value>` reaches each runner as `SWIFT_BACKTRACE`

## [09]-[SYMBOLS]

Installed apps come from an archive, which strips each binary and leaves build object files behind, so file and line come from the archive's dSYM:
1. `xcrun dwarfdump --uuid <App>.app/Contents/MacOS/<App> <archive>.xcarchive/dSYMs/<App>.app.dSYM` prints equal UUIDs per architecture
2. Crash report -> `tool:debugging` symbolication with that dSYM
3. Session on a binary without debug information -> breakpoints stay `pending`
4. `evaluate` `{"expression": "target symbols add <dSYM>", "context": "repl"}` adds the dSYM, and pending breakpoints bind

Archived and exported apps carry no `get-task-allow`, so sessions take a Debug build of the same source.

## [10]-[PROOF]

Fixes are proven in order:
1. Build the same configuration, then launch again with unchanged arguments
2. Same stop shows the corrected value
3. Same test or program runs with no session, then the covering tests
