# [DYNAMIC_LIBRARIES]

Covers a native library from its link to the host processes loading it.

## [01]-[LINKING]

- Default-visible weak definitions can coalesce across images; `RTLD_GLOBAL` controls symbol lookup, not private state isolation
- Archives link referenced objects; use `-Wl,-ObjC` for Objective-C categories and `-Wl,-force_load,<archive>` for unreferenced registrations

## [02]-[LOADING]

- Clients link with `-Wl,-rpath,@loader_path` to find an `@rpath` library in their own folder, as the default install name is the output path
- Identical install names can resolve to an already loaded image; inspect host-loaded paths when plug-ins bundle separate libraries
- `dlopen` of an already loaded file returns another reference to that image; distinct files do not guarantee independent symbol state
- Libraries that plug-ins bundle take an install name per version, or link into each plug-in from an archive

## [03]-[SIGNING]

- Edit install names before final code signing, since `install_name_tool` invalidates existing signatures
- Use an absolute path or a dyld path token; relative search from the working directory is restricted in signed processes

Hardened hosts load libraries by their own signature:

| [INDEX] | [HOST]                                                      | [LOADS]                             |
| :-----: | :---------------------------------------------------------- | :---------------------------------- |
|  [01]   | Signed by a team                                            | Libraries of that team, and Apple's |
|  [02]   | Entitled `com.apple.security.cs.disable-library-validation` | Libraries of any team or ad hoc     |
|  [03]   | Ad hoc signed                                               | Apple's libraries alone             |

## [04]-[HOSTS]

C++ exceptions cannot cross into foreign callers. Catch and convert them before leaving native code. A throw escaping a `noexcept` function invokes `std::terminate`; a trap or default termination handler can abort the entire host.

- Trap instructions can produce a different signal from `abort`; use the actual crash report and termination reason rather than an assumed exit code
- `-ftrap-function=abort` directs compiler-generated traps to `abort` on supported toolchains, not arbitrary SDK traps
- Run termination cases in separate host processes and distinguish a returned error, crash, hang, and signal
