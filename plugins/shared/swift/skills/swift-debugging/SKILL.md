---
name: swift-debugging
description: "Use when diagnosing Swift compiler crashes or runtime failures, covering LLDB, crash reports, task hangs, races, memory, sanitizers, Instruments, and optimization"
---

# [SWIFT_DEBUGGING]

Covers Swift programs, test bundles, and apps on macOS from symptom to proved cause, through commands that need no window. Use `tool:tool-debugging` for method, session answers, breakpoints, and cleanup. Use `swift:swift-testing` for test selection, plans, and result bundles. Use `cpp:cpp-debugging` for frames and memory of C-family code. Use `cpp:metal` for shader validation and GPU captures.

[REFERENCES]:
- [01]-[MEMORY](references/memory.md): Leaks, objects a task holds, and heap growth
- [02]-[INSTRUMENTS](references/instruments.md): Traces of time, waits, tasks, allocations, and SwiftUI updates
- [03]-[OPTIMIZATION](references/optimization.md): Failures of optimized builds alone, and crashes of the compiler
- [04]-[INTEROPERABILITY](references/interoperability.md): Foreign exceptions, imported values, retain counts, load failures, and stale modules

## [01]-[SYMPTOMS]

Exit status, standard error, and processor time split causes before a debugger starts:

| [INDEX] | [STATUS]        | [STANDARD_ERROR] | [CAUSE]                                                  | [PROOF]                              |
| :-----: | :-------------- | :--------------- | :------------------------------------------------------- | :----------------------------------- |
|  [01]   | 133             | Check's text     | Failed check, or an error that left `main`               | LLDB launch                          |
|  [02]   | 133             | Nothing          | Optimized check, overflow, or main actor violation       | LLDB launch, crash report            |
|  [03]   | 134             | Runtime sentence | Exclusivity, cast, `unowned`, actor, loader, sanitizer   | Sentence, then first program frame   |
|  [04]   | 137             | Nothing          | `Mutex` locked twice by a thread, or a broken signature  | `asi` or `termination` of its report |
|  [05]   | 138, 139        | Nothing          | Stack overflow, released object, pointer past its memory | Crash report, then sanitizers        |
|  [06]   | Runs, idle      | Nothing          | Suspended task or blocked thread                         | `sample`, then `swift-inspect`       |
|  [07]   | Runs, busy      | Nothing          | Loop that never ends                                     | `sample` leaf frame with its line    |
|  [08]   | 0               | Nothing          | Wrong value, or a check an optimized build dropped       | Breakpoint, then sanitizers          |
|  [09]   | Any, `-O` alone | Any              | Promise the optimizer relied on                          | `references/optimization.md`         |
|  [10]   | Runs, grows     | Nothing          | Leak, or objects something holds                         | `references/memory.md`               |

- Shells add 128 to a signal, so a test runner prints `signal code 5` for 133 and 6 for 134
- `precondition` prints `Precondition failed: `, `assert` prints `Assertion failed: `, and every other check prints `Fatal error: `
- Traps drop buffered standard output, so a pipe or file can lack every `print` before status 133, while status 134 keeps them
- `NSUnbufferedIO=YES` writes each line at once in a process that loads Foundation
- Tasks, queues, and threads hold 512 KB of stack against 8 MB of the main thread, so recursion that passes on it ends in 138 elsewhere
- Releasing a deep `indirect enum`, tree, or nested array recurses once per level, so its nodes sit in one array linked by index
- Wrong output of a Metal kernel starts with shader validation, whose report names the Swift line that allocated the buffer

## [02]-[BUILDS]

Each tool needs something of its binary, and some fail without saying so:

| [INDEX] | [TOOL]                    | [NEEDS]                    | [WITHOUT_IT]                                                     |
| :-----: | :------------------------ | :------------------------- | :--------------------------------------------------------------- |
|  [01]   | `swift-inspect`           | `get-task-allow` or `sudo` | `unable to get task for pid <pid>: (os/kern) failure 0x5`        |
|  [02]   | `SWIFT_BACKTRACE`         | `get-task-allow`           | `backtrace-on-crash is not supported for privileged executables` |
|  [03]   | Allocations trace         | `get-task-allow`           | Recording waits forever and prints no error                      |
|  [04]   | File and line of a frame  | `-g` and its objects       | Symbol with a byte offset                                        |
|  [05]   | `leaks` and memory graphs | `get-task-allow`           | Counts and stacks without contents of an object                  |
|  [06]   | LLDB on a hardened binary | `get-task-allow`           | `Not allowed to attach to process`, for a launch as well         |

Debug builds of SwiftPM and Xcode hold entitlement `com.apple.security.get-task-allow`, while SwiftPM release products and plain `swiftc` output lack it. Signing replaces every entitlement, so extract those a local copy holds and add it:

```bash
codesign -d --xml --entitlements <dir>/debug.plist <binary>
[ -e <dir>/debug.plist ] || plutil -create xml1 <dir>/debug.plist
plutil -insert 'com\.apple\.security\.get-task-allow' -bool true <dir>/debug.plist
codesign --force --sign - --entitlements <dir>/debug.plist <binary>
```

- `codesign -d` leaves a file that exists unchanged and writes none for a binary without entitlements, so name a new file
- Restricted entitlements (`com.apple.developer.*`) under an ad hoc signature end the process with 137 at launch, so delete those keys
- Hardened binaries print `runtime` among the flags of `codesign -dv`, and they drop `DYLD_*` variables with no message
- `sample` and `footprint` need nothing of a binary, and LLDB opens each one without that flag
- Hung release builds without that flag answer `sudo xcrun swift-inspect` as they are, while signing needs a relaunch that loses the hang
- LLDB compiles expressions with its own Swift, so `xcrun lldb --batch -o version` must print the `swiftlang` build of `xcrun swift --version`
- `TOOLCHAINS` selects `lldb` and `swift` from one toolchain, so both match under it
- `xcrun` drops `DYLD_*` variables, so a program that takes one starts by its path

## [03]-[LAUNCHES]

LLDB runs a failing program with no breakpoint and no window. A crash or sanitizer report skips each `-o` command left and runs the `-k` commands:

```bash
xcrun lldb --no-lldbinit --batch -o 'run <args>' -k 'bt 8' -k 'frame variable' -k 'quit' <binary> </dev/null
```

- `-s <file>` ends at its first failed command, unless `-O 'settings set interpreter.stop-command-source-on-error false'` stands before it
- `SWIFT_DEBUG_HELP=YES <binary>` prints every variable the installed runtime reads, with its default
- `SWIFT_DETERMINISTIC_HASHING=1` fixes `Set` and `Dictionary` order, so a failure that follows their order repeats on each run
- `OS_ACTIVITY_DT_MODE=YES` copies log messages to standard error from level `info`, while `log stream --level debug` prints `debug` as well

Apps and services keep their own privacy grants and environment only when the system starts them, as a program a shell starts takes those of its terminal:

```bash
open -n -g -W --env <NAME>=<value> --stdout <file> --stderr <file> <app> --args <args>
sudo -b launchctl debug gui/<uid>/<label> --environment <NAME>=<value> --stderr <file>
launchctl kickstart gui/<uid>/<label>
```

- `open -W` returns 0 for an app that crashed, so read its text in the `--stderr` file
- `launchctl debug` covers one launch and stays after it, so `sudo -b` frees the shell for `kickstart` and its pid takes a `kill` at the end
- `launchctl print gui/<uid>/<label>` names how a service ended in `last terminating signal` or `last exit code`

Test bundles are no executables, so a debugger launches their runner:

| [INDEX] | [RUNS]                  | [PROGRAM] | [ARGS]                                                                                |
| :-----: | :---------------------- | :-------- | :------------------------------------------------------------------------------------ |
|  [01]   | Every test of a bundle  | `$AGENT`  | `$BUNDLE`                                                                             |
|  [02]   | One XCTest case         | `$AGENT`  | `-XCTest <Class>/<method> $BUNDLE`                                                    |
|  [03]   | Swift Testing by filter | `$HELPER` | `--test-bundle-path $BINARY --filter <regex> $BINARY --testing-library swift-testing` |

```bash
AGENT="${ xcode-select -p;}/Platforms/MacOSX.platform/Developer/Library/Xcode/Agents/xctest"
HELPER="${ xcode-select -p;}/Toolchains/XcodeDefault.xctoolchain/usr/libexec/swift/pm/swiftpm-testing-helper"
BUNDLE="<scratch>/out/Products/Debug/<Target>.xctest"
BINARY="$BUNDLE/Contents/MacOS/<Target>"
PLATFORM="${ xcrun --show-sdk-platform-path;}/Developer"
LIBRARIES="DYLD_FRAMEWORK_PATH=$PLATFORM/Library/Frameworks DYLD_LIBRARY_PATH=$PLATFORM/usr/lib"
xcrun lldb --no-lldbinit --batch -o "settings set target.env-vars $LIBRARIES" -o 'breakpoint set -n failureBreakpoint' -o run -o 'bt 8' \
    -- "$HELPER" --test-bundle-path "$BINARY" --filter <regex> "$BINARY" --testing-library swift-testing </dev/null
```

- `<scratch>` is the build's `--scratch-path`, `.build` in the package folder when unset
- Builds under a `TOOLCHAINS` toolchain run that toolchain's `usr/libexec/swift/pm/swiftpm-testing-helper` in place of Xcode's
- `$HELPER` without those variables ends in `Fatal error: Failed to open test bundle`, naming the library it missed
- Both runners hold `get-task-allow`, so `swift-inspect` reads a hung `swift test` under the pid of `pgrep -f swiftpm-testing-helper`
- Whole bundles run XCTest cases first, then Swift Testing tests in parallel, and `-XCTest` runs no Swift Testing test
- Function `failureBreakpoint` stops on each failed `#expect` and `_XCTFailureBreakpoint` on each XCTest failure, above the test's frame
- Breakpoints on an `#expect` line bind in its macro expansion, where the test's locals can read wrong, so read them from `failureBreakpoint`

## [04]-[TRAPS]

Message and status of a failed check change with its build, and a message can name a library file in place of the caller:

| [INDEX] | [CHECK]                                                  | [DEBUG]                           | [OPTIMIZED]              |
| :-----: | :------------------------------------------------------- | :-------------------------------- | :----------------------- |
|  [01]   | `fatalError`, `try!`, checked continuation resumed twice | Text with its caller's line       | Same text                |
|  [02]   | `precondition`, `!`                                      | Text                              | Trap without text        |
|  [03]   | Array index, narrowing conversion, division by zero      | Text naming a file of the library | Trap without text        |
|  [04]   | Arithmetic overflow, `as!` to a `final` class            | Trap without text                 | Trap without text        |
|  [05]   | `String` index, duplicate key of `uniqueKeysWithValues`  | Text naming a file of the library | Same text                |
|  [06]   | `assert`                                                 | Text                              | Never evaluated          |
|  [07]   | `UnsafeBufferPointer` index, misaligned `load`           | Text naming a file of the library | Reads on without a check |
|  [08]   | Element of `[Base] as! [Derived]`                        | Text at its first read            | Reads on without a check |
|  [09]   | Overlapping access, `unowned` after release, other `as!` | Text, status 134                  | Same text                |

LLDB names a check whose text the build dropped: its stop reason reads `Swift runtime failure: <check>`. It can select an inlined library frame (`Array._checkSubscript()`), so `up` reaches the program frame. A crash report names the same check as the symbol of frame 0, so a build with debug information needs no reproduction.

- Overlapping access prints both stacks, and `Previous access` is the `inout` argument or `mutating` call still running
- Errors that leave `main` name `ErrorType.swift`, so an error stop finds their origin
- `[Base] as! [Derived]` checks no element at the cast, and `as? [Derived]` checks each one there and returns `nil` in every build
- `load(fromByteOffset:as:)` from packed or file bytes takes `loadUnaligned(fromByteOffset:as:)`, as only a debug build checks its alignment

Text of a trap goes to standard error and the unified log, never into a crash report. An app with no terminal answers from the log:

```bash
log show --last 1h --info --debug --style compact --predicate 'process == "<name>" AND (senderImagePath ENDSWITH "libswiftCore.dylib" OR subsystem == "com.apple.libsystem.libdispatch")'
SWIFT_BACKTRACE=enable=yes,interactive=no,color=no,images=none,registers=none <binary> <args>
```

- Stacks of an overlapping access and sentences of a default actor reach standard error alone
- `SWIFT_BACKTRACE` writes the crashed thread with file and line to standard error, and `threads=all`, `output-to=<path>`, and `format=json` widen it
- Default `enable=tty` prints nothing to a pipe, so test and service runs set `enable=yes`
- `Backtrace.capture().symbolicated()` of module `Runtime` reads the current stack in process with no entitlement

## [05]-[CRASH_REPORTS]

Reports appear in `~/Library/Logs/DiagnosticReports` seconds after the exit, under the runner's name for a test (`swiftpm-testing-helper`, `xctest`), and these fields decide a Swift crash:

```bash
tail -n +2 <report>.ips | jq -cr '{asi, exception, termination}, (.threads[] | select(.triggered).frames[] | "\(.symbol // .imageOffset) \(.sourceFile // ""):\(.sourceLine // "")")'
```

| [INDEX] | [READING]                                                     | [CAUSE]                                                     |
| :-----: | :------------------------------------------------------------ | :---------------------------------------------------------- |
|  [01]   | Frame 0 `Swift runtime failure: <check>`                      | Failed check, its line in the first frame of a program file |
|  [02]   | `_assertionFailure` with null `asi`                           | `fatalError` or debug check, its text in the unified log    |
|  [03]   | `exception.message` naming a stack size or stack guard        | Stack overflow, its first caller among the last frames      |
|  [04]   | `thunk for @escaping` or `__swift_closure_destructor` repeats | Closure wrapped again at each access of generic storage     |
|  [05]   | `UnsafeContinuation.resume`, `AsyncTask::flagAsRunning`       | Unsafe continuation resumed twice                           |
|  [06]   | `_swift_release_dealloc`, `objc_retain`, `objc_msgSend`       | Released object, or a reference written by racing threads   |
|  [07]   | `_dispatch_assert_queue_fail`                                 | Isolated code ran off its executor                          |
|  [08]   | `asi` `Trying to recursively lock an os_unfair_lock`          | `withLock` inside `withLock` of one `Mutex`                 |
|  [09]   | `_swift_exceptionPersonality`                                 | Foreign exception, `references/interoperability.md`         |
|  [10]   | `termination` namespace `DYLD`                                | Load failure, `references/interoperability.md`              |
|  [11]   | `termination` namespace `CODESIGNING`                         | File changed after signing, so sign it again                |
|  [12]   | `_crashOnException:` under `___NSViewLayout`                  | Window layout that never settles                            |

- Layout never settles where code sizes a window with a hosting view as `contentView`, or a `Layout` returns lengths it left unrounded
- Reports cut the middle of a deep stack and keep both ends, so the whole list stays short and its last frames name what began the recursion
- `Mutex<Handler?>` over a closure type adds a thunk at each `withLock`, one that only reads included, until a call or the release overflows
- Debug builds add one at each write of `[Handler]` or `inout T` as well, so hold a closure in a `struct` property (`Mutex<State>`), which adds none
- Released objects take the thread sanitizer first, then `references/interoperability.md` for `Unmanaged` and Core Foundation references

Take `$uuid` from the matching slice in `xcrun dwarfdump --uuid "$dsym"`. Walk the crashed thread in `$report` in frame order. Each frame’s `imageIndex` selects its binary in the `.ips` report’s `usedImages`.

```bash
jq -r --arg uuid "$uuid" '
    .usedImages as $images
    | [.threads[]? | select(.triggered).frames[]
       | select(($images[.imageIndex].uuid | strings | ascii_downcase) == ($uuid | ascii_downcase))]
    | select(length > 0) | [$images[.[0].imageIndex].arch, .[].imageOffset] | @tsv' "$report" |
    (read -ra frames && printf '0x%x\n' "${frames[@]:1}" | xcrun atos -o "$dsym" -arch "${frames[0]}" -i -offset)
```

- `atos -offset` takes hexadecimal image offsets. `-i` includes inlined calls
- `target symbols add <dSYM>` in LLDB binds breakpoints left `pending` by a binary with no debug information
- Process names keep 25 reports, then macOS logs `not saved because the limit of 25 logs has been reached` and drops each new one
- Deleted reports still count toward that limit, so run a copy of the binary under another name

## [06]-[ERRORS]

Session filter `swift_throw` and LLDB stop where code throws an error, one that `try?`, a broad `catch`, or an unread `Task` dropped included:

```text
breakpoint set -E swift
breakpoint set -E swift -O Refusal
breakpoint set -p 'throw ' -A
```

- `-E swift` stops at each throw of the process, frameworks included (`CancellationError` of a cancelled `Task.sleep`)
- `-O <Type>` filters untyped `throw` alone, as a `throws(E)` function stops under any name or is missed, so leave it out there
- `-p 'throw ' -A` stops before each `throw` line of program sources with its locals readable, and misses one inlined into another module
- Untyped `throw` stops in `swift_willThrow` with the throwing line at frame 1
- `throws(E)` stops in `swift_willThrowTypedImpl` with the throwing line at frame 2, or at frame 1 once optimized
- `try` that passes an error on does not stop, while each `throw error` in a `catch` stops again, so the first stop is the origin
- `swift_catch` never binds, so a catching line takes a breakpoint inside its block

Error values sit in registers, which Swift expressions cannot name:
- Untyped -> `expression -l objc -O -- $x21` at frame 0 prints the value (`Engine.Plain(why: "total 15")`)
- Typed -> `register read x0 x1` at frame 0 prints its address and `type metadata for Engine.Refusal`, then the throwing frame reads that address:

```text
expression -l swift -- UnsafePointer<Engine.Refusal>(bitPattern: <address>)!.pointee
```

## [07]-[VALUES]

Cheapest read that answers goes first, as an expression runs code of the stopped program:

| [INDEX] | [COMMAND]                        | [READS]                                        | [FAILS_ON]                                        |
| :-----: | :------------------------------- | :--------------------------------------------- | :------------------------------------------------ |
|  [01]   | `v order.lines[0].name`          | Stored properties, an `any` value's included   | Computed and `@Observable` names, dictionary keys |
|  [02]   | `v store`, `v lock`, `v atomic`  | Actor, `Mutex`, and `Atomic` state, no `await` | Details below default depth, `-D <n>` adds them   |
|  [03]   | `p model.count`, `p dict["a"]`   | Any expression of the frame                    | Tuples built from a parameter pack, `await`       |
|  [04]   | `po value`                       | `debugDescription`, hiding fields it omits     | Types with a misleading description               |
|  [05]   | `p (value as! Order).total()`    | Computed members and methods of an `any` value | Another type, which aborts the expression alone   |
|  [06]   | `language swift refcount object` | Strong, unowned, and weak counts               | Structs and enums                                 |

- `@Observable` stores property `count` as `_count`, which `v` takes
- `p model.count = 8` writes through a class or `var` and tests a fix without a build, while a `let` or parameter refuses
- `watchpoint set variable self.total` stops at each writer of a stored property, and hardware holds 4 watchpoints
- `swift-healthcheck` after an expression that fails to compile prints the path of LLDB's own log of Swift module loading

Breakpoint names follow declarations without argument labels:
- `breakpoint set -n Store.add` binds, `Store.add()` and `Store.add(_:)` never do, and `-n add` binds every library, so `-s <module>` narrows it
- Computed properties take `-r '<Type>\.<property>'`, and `<Type>.init` and `<Type>.deinit` bind as written
- Lines with an `await` stop at its call and at its resumption, and `-n` of an async function stops at entry and at each resumption
- Ignore counts and hit conditions count each of those stops, so a pass over one `await` counts twice or more
- `next` over an `await` follows its task to another thread

Values that contradict their source come from outside it:

| [INDEX] | [CAUSE]                                               | [PROOF]                                                               |
| :-----: | :---------------------------------------------------- | :-------------------------------------------------------------------- |
|  [01]   | Actor state changed across an `await`                 | `log` breakpoint of that state before and after it, under one task id |
|  [02]   | Race or pointer past its memory                       | Sanitizer builds                                                      |
|  [03]   | Module built against another layout of a dependency   | Clean build, `references/interoperability.md`                         |
|  [04]   | Stream that buffers without limit serves old elements | `_DequeBuffer<Element>` with most bytes in `heap -s <pid>`            |

## [08]-[HANGS]

`sample <pid> 1` separates hangs that need different proofs:

| [INDEX] | [STACKS]                                                        | [CAUSE]                            | [NEXT]                         |
| :-----: | :-------------------------------------------------------------- | :--------------------------------- | :----------------------------- |
|  [01]   | Program leaf frame in each sample                               | Loop                               | Line it prints, values by LLDB |
|  [02]   | `semaphore_wait_trap`, `__ulock_wait2`, `_dispatch_sync_f_slow` | Blocked thread                     | Program frame above it         |
|  [03]   | Every `com.apple.root.*.cooperative` thread blocked             | Pool exhausted, no other task runs | Blocking call in async code    |
|  [04]   | Main thread in `mach_msg2_trap`, no program frame               | Suspended task                     | `swift-inspect`                |
|  [05]   | `swift_task_asyncMainDrainQueue` in an app that ignores events  | AppKit's event loop never ran      | `NSApplication.shared.run()`   |
|  [06]   | `waitUntilCompleted` or `IOGPU` frames, in a killed process too | GPU command that never ends        | Restart, then its shader loops |

- `sudo spindump <pid> 1 10 -onlyTarget -o <file>` prints `Deadlocked:` with each thread for `Mutex` and `sync` cycles
- Semaphores record no owner, so `spindump` names no cycle for them, and the code that signals is found by search
- `LIBDISPATCH_COOPERATIVE_POOL_STRICT=1` narrows the cooperative pool to 1 thread, so a blocking call hangs on its first run in place of under load
- `async` `main` drains a run loop and no AppKit event, so menus and the quit Apple event go unanswered until `run()` takes the main thread
- Main actor blocked on a semaphore for a `Task` it created never runs that task, which stays `enqueued`
- `waitUntilExit()` before a pipe is read hangs once its child fills that pipe, which `sample` of the child shows as a `write` leaf, so read first

Suspended tasks run on no thread, so `sample` prints nothing of them, and LLDB's `language swift task list` and `tree` print those a running task reaches alone. `swift-inspect` reads each from the runtime, and its addresses feed LLDB:

```bash
xcrun swift-inspect dump-concurrency <pid>
xcrun lldb --batch -p <pid> -o 'language swift task info <address>' -o 'language swift task backtrace <address>' -o detach </dev/null
```

`task info` adds a task's name and `task backtrace` its files and lines. Locals of a suspended frame do not evaluate after `task select`, so break in the function it awaits and read them at `frame select 1`. Top frame, resume function, and flags tell what a task waits for:

| [INDEX] | [TOP_FRAME_OR_FLAG]                                  | [WAITS_FOR]                                                    |
| :-----: | :--------------------------------------------------- | :------------------------------------------------------------- |
|  [01]   | `withContinuation` or `withCheckedContinuation`       | Completion or cancellation path that owns the next `resume`    |
|  [02]   | `withUnsafeContinuation` in `libswift_Concurrency`   | Callback, stream element or stream termination                 |
|  [03]   | `task_future_wait_resume_adapter` as resume function | Value of another task or `async let`                           |
|  [04]   | `task_group_wait_resume_adapter` as resume function  | Child task listed under it                                     |
|  [05]   | Flag `enqueued`                                      | Executor, its `job queue` under `ACTORS` for a default actor   |
|  [06]   | `Task<>._sleep`                                      | Clock                                                          |

- Destroying an unresumed `Continuation` traps. Storing it can leave the waiter suspended indefinitely
- Trace which completion or cancellation path claims the continuation with `take()` under the lock and resumes it after unlocking
- Dropping the last copy of an unresumed `CheckedContinuation` logs `SWIFT TASK CONTINUATION MISUSE: <function> leaked its continuation`
- `UnsafeContinuation` has no leak diagnostic. A second `resume` is undefined behavior and can crash in a later job
- `SWIFT_DEBUG_VALIDATE_UNCHECKED_CONTINUATIONS=YES` ends that `resume` in `Resuming continuation for task <address> that is not awaited`
- Names from `Task(name:)` and `addTask(name:)` alone tell tasks of one function apart

## [09]-[EXECUTORS]

Isolation violations that still compile (`@preconcurrency` conformance, `assumeIsolated`, Objective-C callback) trap on entry to isolated code:

| [INDEX] | [CHECK]                                           | [STATUS] | [PRINTS]                                                           |
| :-----: | :------------------------------------------------ | :------- | :----------------------------------------------------------------- |
|  [01]   | Main actor, any check                             | 133      | Nothing, text of `preconditionIsolated` lost                       |
|  [02]   | Queue, `assumeIsolated` or `preconditionIsolated` | 133      | Text with file and line                                            |
|  [03]   | Queue, check the compiler inserted                | 134      | `data race detected: actor-isolated function at <file>:<line>`     |
|  [04]   | Default actor, any check                          | 134      | `Incorrect actor executor assumption; expected '<Type>' executor.` |

- First program frame under `_dispatch_assert_queue_fail` and `_swift_task_checkIsolatedSwift` is isolated code and its caller the defect
- Witness of a `@preconcurrency` conformance prints no frame, so its caller comes first
- `process status -v` in LLDB and the unified log print the executor: `Block was expected to execute on queue [com.apple.main-thread]`
- `SWIFT_IS_CURRENT_EXECUTOR_LEGACY_MODE_OVERRIDE=legacy` prints each failed check the compiler inserted, with its line, and runs on
- `assumeIsolated` and `preconditionIsolated` still trap under that variable, with the text and line they otherwise lose on the main actor
- Same variable traps correct code (`queue.sync { actor.assumeIsolated { ... } }` on a queue executor), so read its printed lines alone
- Isolated closures stored in an `@unchecked Sendable` value run off their actor with no check and no message

Main Thread Checker reports AppKit and UIKit calls that Swift isolation does not cover, and loads into a program with no rebuild:

```bash
DYLD_INSERT_LIBRARIES="${ xcode-select -p;}/usr/lib/libMainThreadChecker.dylib" <binary>
```

Each report prints its call and stack, then the program continues and exits with its own status, so a script reads standard error in place of the status.

## [10]-[SANITIZERS]

Reproduce the symptom before enabling a sanitizer. Instrumentation changes timing and covers only executed paths. For a race report, read both access stacks and establish how the program orders the accesses.

| [INDEX] | [SANITIZER] | [SWIFTPM]              | [XCODEBUILD]                            | [REPORTS]                                               |
| :-----: | :---------- | :--------------------- | :-------------------------------------- | :------------------------------------------------------ |
|  [01]   | Thread      | `--sanitize=thread`    | `-enableThreadSanitizer YES`            | Unordered accesses to one address, with both stacks     |
|  [02]   | Address     | `--sanitize=address`   | `-enableAddressSanitizer YES`           | Use after free, overflow, double free, allocation stack |
|  [03]   | Undefined   | `--sanitize=undefined` | `-enableUndefinedBehaviorSanitizer YES` | Shifts, overflow, misalignment in C-family code         |

```sh
xcodebuild test -workspace <workspace> -scheme <Package>-Package -enableAddressSanitizer YES -enableUndefinedBehaviorSanitizer YES
xcodebuild test -workspace <workspace> -scheme <Package>-Package -enableThreadSanitizer YES
```

- Thread and Address refuse one process, so each takes its own run, and `--sanitize=undefined` fails to link a package with a C target
- `swift build` and `swift test` take a `--scratch-path` of their own for each sanitizer, as a flag change rebuilds each module
- `swift test` loads a sanitizer into its runner, while a bundle launched through `$AGENT` aborts with `Interceptors are not working`
- `$AGENT` loads it from `DYLD_INSERT_LIBRARIES="$(xcrun clang --print-file-name=libclang_rt.tsan_osx_dynamic.dylib)"`, or `asan` in that name
- Sessions stop at each report (`Swift access race detected`, `Use of deallocated memory`), and `thread info -s` prints it as JSON

Trace shared state behind `nonisolated(unsafe)`, `@unchecked Sendable` and C interfaces. Thread Sanitizer can miss synchronization or the conflicting accesses themselves.

- For a callback write and a waiter’s read, trace the write through `resume()` to the read. The tool can miss that ordering
- Optimization can remove repeated reads of a polled flag. Reproduce the race in a debug build
- Inspect lock order separately for deadlocks. Actor reentrancy and updates under separate locks can violate invariants without a data race

Address runs miss these until asked:
- Pointer that left `withUnsafeMutablePointer(to:)` reads a dead stack slot, reported under `ASAN_OPTIONS=detect_stack_use_after_return=1`
- Uninitialized memory of `allocate(capacity:)` reads as any value with no report, so initialize before the first read
