# [DYNAMIC_LIBRARIES]

Covers a native library from its exports to the host processes loading it.

## [01]-[EXPORTS]

Compile with `-fvisibility=hidden`, export each function by attribute, and link against the list of names the header declares:

```bash
xcrun clang -extract-api -x c-header "$PWD/<header>" --product-name=<Module> -isysroot "$(xcrun --show-sdk-path)" -o <dir>/api.json
jq -r '.symbols[] | select(.kind.identifier == "c.func") | "_" + .names.title' <dir>/api.json > <dir>/exports.txt
xcrun clang++ -dynamiclib <objects> -install_name @rpath/lib<name>.dylib -Wl,-exported_symbols_list,<dir>/exports.txt -o lib<name>.dylib
```

- Listed names without a definition fail the link, and listed names of hidden visibility stay unexported with no message
- Patterns in place of names (`_image_*`) link an empty library with no message when none matches
- Hidden visibility keeps each library's `inline` variables and template statics apart, which default visibility merges under `RTLD_GLOBAL`, `dlopen`'s default
- Archives link the objects a symbol refers to, so Objective-C categories and static registrations in others need `-Wl,-ObjC` or `-Wl,-force_load,<archive>`

## [02]-[LOADING]

- Install name `@rpath/lib<name>.dylib` and a client's `-Wl,-rpath,@loader_path` load from a moved folder, where the default install name is the output path
- Second plug-ins linking `@rpath/lib<name>.dylib` get the first plug-in's copy in place of their own, as dyld loads one library per install name
- `dlopen` by path loads each copy with its own state
- Libraries that plug-ins bundle take an install name per version, or link into each plug-in from an archive

## [03]-[SIGNING]

- `install_name_tool` invalidates each signature but the linker's own, and a process loading the result ends with signal 9 until `codesign --force --sign <identity>` follows
- Hardened processes refuse a relative `dlopen` path and each library signed by a team other than theirs or Apple's
- `com.apple.security.cs.disable-library-validation` in a host's entitlements accepts other teams, and an ad hoc signed hardened host accepts Apple's libraries alone

## [04]-[HOSTS]

Defects end a host through `abort`, as each host treats a trap by its own rule:

| [INDEX] | [DEFECT]                                    | [NET_RUNTIME]     | [NATIVE_AOT]   | [SWIFT_CALLER]           |
| :-----: | :------------------------------------------ | :---------------- | :------------- | :----------------------- |
|  [01]   | `__builtin_trap`, libc++ hardening check    | Spins at full CPU | Ends, exit 133 | Ends, exit 133           |
|  [02]   | Same, compiled with `-ftrap-function=abort` | Ends, exit 134    | Ends, exit 134 | Ends, exit 134           |
|  [03]   | Exception leaving a function                | Ends, exit 134    | Ends, exit 134 | Passes, `deinit` skipped |
|  [04]   | Exception leaving a `noexcept` function     | Ends, exit 134    | Ends, exit 134 | Ends, exit 134           |
