# [INTEROPERABILITY]

Covers failures that begin outside Swift: exceptions of C++ and Objective-C, imported values that break their declaration, retain counts kept by hand, libraries that fail to load, and modules built against another layout. Use `cpp:cpp-debugging` inside native frames.

## [01]-[FOREIGN_EXCEPTIONS]

Swift frames cannot pass an exception on, and what prints depends on the mode of the module it reached:

| [INDEX] | [MODULE_BUILT]                            | [RESULT]                                                                              |
| :-----: | :---------------------------------------- | :------------------------------------------------------------------------------------ |
|  [01]   | Without C++ interoperability              | `NSException` name and reason, its stack under `lastExceptionBacktrace` of the report |
|  [02]   | With `-cxx-interoperability-mode`         | `C++ exception handling detected`, with no name or reason                             |
|  [03]   | Without it, below an Objective-C `@catch` | Runs on, skipping each `defer`, `deinit`, and unlock of Swift frames                  |
|  [04]   | With it, below an Objective-C `@catch`    | Aborts with the same message, as if nothing caught                                    |

Crash report under C++ interoperability names no exception either, so stop at the throw:

```bash
xcrun lldb --no-lldbinit --batch -o 'breakpoint set -E objc' -o 'run <args>' -o 'po $x0' -o 'bt 6' -o quit <binary> </dev/null
```

- `breakpoint set -E c++` stops in `__cxa_throw` with the throwing line at frame 1, and sessions arm `objc_throw` or `cpp_throw`
- `EXC_BAD_ACCESS` below `SerialExecutor._isSameExecutor` in `MainActor.assumeIsolated` follows an exception AppKit caught inside an earlier main actor task, whose executor record stays behind. `log show --predicate 'process == "<name>" AND category == "General" AND subsystem == "com.apple.AppKit"'` prints that exception with its stack
- Lock that never opens again after a caught exception lost its unlock this way, inside a `withLock` the exception crossed
- Fix sits in the native wrapper: catch there and return `NSError **` or a result type, as no Swift `catch` ever sees an exception

## [02]-[IMPORTED_VALUES]

Imported declarations are trusted, so a value that breaks one fails later or never:

| [INDEX] | [NATIVE_SIDE]                                                   | [SWIFT_RESULT]                                                   |
| :-----: | :-------------------------------------------------------------- | :--------------------------------------------------------------- |
|  [01]   | `nil` from a `nonnull` `NSString *`, `NSArray *`, or `NSData *` | Empty value, with no trap                                        |
|  [02]   | `nil` from a `nonnull` object                                   | Object whose methods answer `0` and empty values, with no trap   |
|  [03]   | `nil` from a `nonnull` `NSDate *` or `NSURL *`                  | Trap without text inside its bridge                              |
|  [04]   | `NSArray<NSString *> *` holding another class                   | Status 134 at the call, which bridges each element               |
|  [05]   | `NSArray<Widget *> *` holding another class                     | Debug trap at first read, `unrecognized selector` once optimized |
|  [06]   | Value outside an `NS_ENUM`                                      | Continues into `@unknown default`                                |
|  [07]   | Value outside an `NS_CLOSED_ENUM`                               | `Fatal error: unexpected enum case '<Type>(rawValue: 9)'`        |

Match the target’s SDK, dialect, defines and search paths when reading the imported interface.

```bash
xcrun swift-synthesize-interface -module-name "$module" -include-submodules -sdk "$sdk" -target "$target" "${importFlags[@]}"
```

Copy the target’s import flags into `importFlags`. Pass Clang arguments through `-Xcc` and enable `-cxx-interoperability-mode=default` for C++. When a declaration is missing, inspect submodules, API notes, imported names and Swift overlays. Synthesis can omit overlay declarations.

## [03]-[RETAIN_COUNTS]

Inspect the imported result type. ARC manages Core Foundation objects returned directly. An extra release can cause a later crash in `_swift_release_dealloc`, `objc_retain` or `objc_msgSend`. An optimized build can also exit successfully.

| [INDEX] | [OBJECT]                    | [COMMAND]                                           | [EVIDENCE]                                           |
| :-----: | :-------------------------- | :-------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Objective-C class           | `NSZombieEnabled=YES MallocStackLogging=1 <binary>` | `message sent to deallocated instance`, its selector |
|  [02]   | Address of that message     | `malloc_history <pid> <address>` at its LLDB stop   | Line that allocated the object                       |
|  [03]   | Swift class                 | `breakpoint set -n <Type>.deinit`, then `bt`        | Stack at deinitialization                            |
|  [04]   | Shared property             | Thread Sanitizer                                    | Access stacks to compare for ordering                |

- `NSZombieEnabled` prints nothing for a Swift class, and the address sanitizer reports a fault inside the runtime with no free stack for one
- For `Unmanaged`, consume a transferred +1 once with `takeRetainedValue()`. Read a borrowed +0 with `takeUnretainedValue()` while its owner lives
- Read an opaque Swift context with `Unmanaged<Context>.fromOpaque(pointer).takeUnretainedValue()`
- Balance `passRetained` once on registration failure or after unregistering and draining all outstanding callbacks

## [04]-[LOAD_FAILURES]

`dyld` ends a process before `main` with status 134, and its message names both sides:

| [INDEX] | [MESSAGE]                        | [CAUSE]                                               | [NEXT]                                       |
| :-----: | :------------------------------- | :---------------------------------------------------- | :------------------------------------------- |
|  [01]   | `Symbol not found: _$s...`       | Library of another version than its client built with | Name by `xcrun swift-demangle`, rebuild both |
|  [02]   | `Library not loaded: @rpath/...` | No run path holds it, each tried path listed          | `xcrun dyld_info -linked_dylibs <binary>`    |
|  [03]   | `Undefined symbols` from `ld`    | Declaration with no public definition                 | `xcrun nm -gU <library>`                     |

- `xcrun nm -mu <binary> | xcrun swift-demangle` prints each symbol a binary imports with its library, and `nm -gU` each one a library exports
- `DYLD_PRINT_LIBRARIES=1 <binary>` prints each image with its UUID and path, which shows a second copy of one library
- `@c` functions export under their C name only when `public`, and `nm -gU` lists nothing of an internal one

## [05]-[STALE_MODULES]

Modules without library evolution compile field offsets into each client, so a client not rebuilt after a dependency changed a stored property reads its neighbor:
- Process loads and runs with no message, as only a missing symbol stops `dyld` and a moved field keeps every symbol
- Rebuild library and client together in a fresh `--scratch-path`. A change in behavior warrants comparing the layouts each build used
- For separately distributed libraries, `-enable-library-evolution` lets nonfrozen types change layout across compatible releases
