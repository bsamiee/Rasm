# [DYNAMIC_LIBRARIES]

Covers a native library from its link to the host processes loading it.

## [01]-[LINKING]

- `inline` variables and template statics of default visibility merge across libraries under `RTLD_GLOBAL`, the default of `dlopen`
- Archives link only objects a symbol refers to, so Objective-C categories and static registrations need `-Wl,-ObjC` or `-Wl,-force_load,<archive>`

## [02]-[LOADING]

- Clients link with `-Wl,-rpath,@loader_path` to find an `@rpath` library in their own folder, as the default install name is the output path
- Second plug-ins linking `@rpath/lib<name>.dylib` get the first plug-in's copy in place of their own, as dyld loads one library per install name
- `dlopen` by path loads each copy with its own state
- Libraries that plug-ins bundle take an install name per version, or link into each plug-in from an archive

## [03]-[SIGNING]

- `install_name_tool` breaks a `codesign` signature, and loading the result ends with signal 9 until `codesign --force --sign <identity>` runs
- Hardened processes refuse a relative `dlopen` path

Hardened hosts load libraries by their own signature:

| [INDEX] | [HOST]                                                      | [LOADS]                             |
| :-----: | :---------------------------------------------------------- | :---------------------------------- |
|  [01]   | Signed by a team                                            | Libraries of that team, and Apple's |
|  [02]   | Entitled `com.apple.security.cs.disable-library-validation` | Libraries of any team or ad hoc     |
|  [03]   | Ad hoc signed                                               | Apple's libraries alone             |

## [04]-[HOSTS]

Defects end a host through `abort`, as each host treats a trap by its own rule:

| [INDEX] | [DEFECT]                                    | [NET_RUNTIME]     | [NATIVE_AOT]   | [SWIFT_CALLER]           |
| :-----: | :------------------------------------------ | :---------------- | :------------- | :----------------------- |
|  [01]   | `__builtin_trap`, libc++ hardening check    | Spins at full CPU | Ends, exit 133 | Ends, exit 133           |
|  [02]   | Same, compiled with `-ftrap-function=abort` | Ends, exit 134    | Ends, exit 134 | Ends, exit 134           |
|  [03]   | Exception leaving a function                | Ends, exit 134    | Ends, exit 134 | Passes, `deinit` skipped |
|  [04]   | Exception leaving a `noexcept` function     | Ends, exit 134    | Ends, exit 134 | Ends, exit 134           |
