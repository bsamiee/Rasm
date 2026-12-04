# [DYNAMIC_LIBRARIES]

Covers a native library from its exports to the hosts loading it.

## [01]-[EXPORTS]

Compile with `-fvisibility=hidden`, export each entry by attribute, and link against the list of declared names:

```bash
xcrun clang -extract-api -x c-header "$PWD/<header>" --product-name=<Module> -isysroot "$(xcrun --show-sdk-path)" -o <dir>/api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func") | "_" + .names.title' <dir>/api.json > <dir>/exports.txt
xcrun clang++ -dynamiclib <objects> -install_name @rpath/lib<name>.dylib -Wl,-exported_symbols_list,<dir>/exports.txt -o lib<name>.dylib
```

- Names in the list without a definition fail the link, and a pattern matching nothing (`_image_*`) links an empty library with no message
- Definitions missing from the header stay unexported with no message, and `-Wmissing-prototypes` reports each one
- Listed names of hidden visibility stay unexported with no message
- Default visibility merges `inline` variables and template statics of libraries once one opens with `RTLD_GLOBAL`, the default of `dlopen`
- Exceptions of a hidden type match handlers of their exported base alone in another library, and statuses cross in their place
- Objective-C classes sharing a name across libraries print `is implemented in both`, and `NSClassFromString` answers one of them
- `objc_runtime_name` gives each build of a class its own runtime name
- Archives link objects a symbol refers to, and categories and static registrations in the others are absent until `-Wl,-ObjC` or `-Wl,-force_load,<archive>`
- `-ObjC` without `-Wl,` sets the driver's source language to Objective-C, and a C++ source in its command fails

## [02]-[LOADING]

- Install name `@rpath/lib<name>.dylib` and a client's `-Wl,-rpath,@loader_path` load from a moved folder, where the default install name is the output path as spelled
- Links through `@rpath` load one library per install name, and a second plug-in gets the first one's copy in place of the copy beside it
- Libraries plug-ins include take a file name and install name per version, or link into each plug-in from an archive as hidden symbols
- `dlopen` by path loads each copy, and each holds its own state

## [03]-[SIGNING]

- `install_name_tool` invalidates every signature but the linker's own, and a process loading the result ends with signal 9 until `codesign --force --sign <identity>` follows
- Hardened processes refuse a relative `dlopen` path, and every library outside their team and Apple's
- `com.apple.security.cs.disable-library-validation` in the host's entitlements accepts other teams, and an ad hoc hardened host accepts Apple's alone

## [04]-[HOSTS]

Defects end a host through abort, as each host treats a trap by its own rule:

| [INDEX] | [DEFECT]                                    | [NET_RUNTIME]            | [NATIVE_AOT]   | [SWIFT_CALLER]                |
| :-----: | :------------------------------------------ | :----------------------- | :------------- | :---------------------------- |
|  [01]   | `__builtin_trap`, hardening check           | Runs on at full CPU load | Ends, exit 133 | Ends, exit 133                |
|  [02]   | Same, compiled with `-ftrap-function=abort` | Ends, exit 134           | Ends, exit 134 | Ends, exit 134                |
|  [03]   | Exception leaving an entry                  | Ends, no managed `catch` | Ends, exit 134 | Skips `deinit` to its handler |
|  [04]   | Exception leaving a `noexcept` entry        | Ends, exit 134           | Ends, exit 134 | Ends, exit 134                |

- `-ftrap-function=abort` covers `__builtin_trap`, `__builtin_verbose_trap`, libc++ hardening, and `-fsanitize-trap` without a source change
- .NET threads hold no autorelease pool, and `<AutoreleasePoolSupport>true</AutoreleasePoolSupport>` drains one per thread-pool work item and none on the main thread
- `DirectPInvoke` with `NativeLibrary` links an archive into a Native AOT program, `LinkStandardCPlusPlusLibrary` adds the C++ runtime
- Archives compile for the deployment target of the program linking them, as a newer one warns at link
