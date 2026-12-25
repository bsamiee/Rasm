# [INTEROPERABILITY]

Covers failures that begin outside Swift: exceptions of C++ and Objective-C, imported values that break their declaration, retain counts kept by hand, libraries that fail to load, and modules built against another layout. Use `cpp:debugging` inside native frames.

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

Interface that Swift sees tells which annotation is wrong:

```bash
xcrun swift-synthesize-interface -module-name <module> -I <headers> -sdk "${ xcrun --show-sdk-path;}" -target arm64-apple-macosx<version>
```

`-cxx-interoperability-mode=default` adds C++ declarations, and one missing from its output was not imported at all.

## [03]-[RETAIN_COUNTS]

`Unmanaged` and Core Foundation references move ownership by hand, so one release too many frees an object that its owner still reads. Crashes come later, at a stray address inside `_swift_release_dealloc`, `objc_retain`, or `objc_msgSend`, and an optimized build can exit 0:

| [INDEX] | [OBJECT]                    | [COMMAND]                                           | [PROVES]                                             |
| :-----: | :-------------------------- | :-------------------------------------------------- | :--------------------------------------------------- |
|  [01]   | Objective-C class           | `NSZombieEnabled=YES MallocStackLogging=1 <binary>` | `message sent to deallocated instance`, its selector |
|  [02]   | Address of that message     | `malloc_history <pid> <address>` at its LLDB stop   | Line that allocated the object                       |
|  [03]   | Swift class                 | `breakpoint set -n <Type>.deinit`, then `bt`        | Release that freed it while its owner runs           |
|  [04]   | Property racing threads set | Thread sanitizer                                    | Both unordered accesses                              |

- `NSZombieEnabled` prints nothing for a Swift class, and the address sanitizer reports a fault inside the runtime with no free stack for one
- Results of C functions named `Create` or `Copy` take one `takeRetainedValue()`, and every other result takes `takeUnretainedValue()`
- Callback contexts read `fromOpaque(_:).takeUnretainedValue()` at each call, and the code that ends the callback releases `passRetained` once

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
- Clean build of library and client in a new `--scratch-path` that gives the right value proves this cause
- Libraries built apart from their clients take `-enable-library-evolution`, which keeps old clients correct at the cost of indirect access
