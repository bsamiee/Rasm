# [PLATFORMS]

Covers what toolchains and hosts decide about a unit, and Objective-C++ under ARC.

## [01]-[HOSTS]

Hosts decide compiler, library, standard, architecture, and deployment target of each unit they load, each read from the host's own build settings, SDK headers, or build tool source:

| [INDEX] | [DECISION]               | [READ_FROM]                                      | [BREAKS_OTHERWISE]                         |
| :-----: | :----------------------- | :----------------------------------------------- | :----------------------------------------- |
|  [01]   | Compiler and language    | Settings the vendor gives plug-ins               | Dialect macros and keywords differ         |
|  [02]   | Standard library         | Library the host process loads                   | Standard types passed to it change layout  |
|  [03]   | Standard                 | Headers the host's modules include               | Members its compiler lacks                 |
|  [04]   | Architecture             | Host binary, or the build tool's rule per target | Missing slice at link or load              |
|  [05]   | Deployment target        | Build tool's rule per target                     | Linker warning, symbol missing on older OS |
|  [06]   | Exceptions, RTTI         | Build tool's flags per platform                  | `throw` and `dynamic_cast` fail to compile |
|  [07]   | Symbol visibility        | Build tool's flags                               | Types duplicate across libraries           |
|  [08]   | Objective-C memory model | ARC or manual counting of the including module   | Ownership qualifiers change meaning        |

- Build tools decide architecture and deployment target per target, so a native package holds every architecture of the modules linking it
- Packages linked into targets of differing deployment targets take the lowest one
- Packages a host's modules include compile under its exception, RTTI, and visibility flags, their headers holding members of its standard alone
- Standard types cross where package and host compile against one library in one configuration, and a C interface crosses anywhere else
- Code inside a host's tree follows that host's dialect: its containers, naming, and macros, with exceptions and RTTI off where it sets them off
- SDK headers enter as system headers, so warnings of the unit's own flags stay out of them
- Objects of a host's managed or document model convert at the call receiving them, and the code beyond reads the package's own types
- Host callbacks change host state where the host allows it, and record what happened elsewhere
- Host skills state the dialect of one host: use `rhino:host` for the Rhino C++ SDK and `cpp:unreal` for Unreal Engine modules

## [02]-[TOOLCHAINS]

Toolchains decide which standard library a binary holds:
- System libraries (`/usr/lib/libc++.1.dylib`, the MSVC runtime) serve code passing standard types to a host that loads them
- Private standard libraries on macOS link LLVM's `libc++.a` through `-Wl,-load_hidden,` beside `-lc++abi` under `-nostdlib++`
- On Linux they link `libc++.a` and `libc++abi.a` through LLD, compiler-rt, and libunwind, position-independent, under `-Wl,--exclude-libs`
- Flags in a toolchain file's `CMAKE_<LANG>_*_INIT` variables reach every unit, `try_compile`, and each vcpkg port whose triplet chainloads that file
- Flags a target or a preset's cache variable adds miss those ports, so a sanitizer or library flag stated there leaves them uninstrumented
- Extensive libc++ hardening keeps bounds, input-range, and null checks and drops internal and semantic-requirement checks (`__assert`)
- `_FORTIFY_SOURCE=3` routes glibc calls of an optimized build through `__*_chk`, and macOS SDK headers fortify C units alone
- `-mbranch-protection` fails for x86-64 targets, and arm64 processes on macOS run its PAC and BTI instructions as no-ops

## [03]-[OBJECTIVE_CPP]

Objective-C++ units hold framework objects in C++ types under ARC:

```cpp objcxx
#import <Metal/Metal.h>

#include <optional>

namespace imaging {

struct Device {
    id<MTLDevice> device;
    id<MTLCommandQueue> queue;
};

inline auto device_of(id<MTLDevice> device) -> std::optional<Device> {
    const id<MTLCommandQueue> queue = [device newCommandQueue];
    return queue != nil ? std::optional{Device{.device = device, .queue = queue}} : std::nullopt;
}

}
```

`Device` holds each object strongly, so a copy retains both and its destructor releases both, and a nil queue answers absence at the call returning it.
- `__bridge` casts transfer no ownership, and a strong local or member assigned from one retains its object while it holds it
- `(__bridge void*)` passes an object across a C interface with no retain, so its receiver wraps it unowned for one call
- `__bridge_retained` (`CFBridgingRetain`) hands its reader a +1 to balance and `__bridge_transfer` (`CFBridgingRelease`) hands ARC a +1 it releases
- ARC gives a C++ class holding a `__strong` member non-trivial copy, move, and destruction, so such a class is no `std::bit_cast` source
- ARC retains a returned value as its `return` evaluates, before leaving each scope, so a function returns from inside `@autoreleasepool`
- Objects of a device serve that device alone (`MTLResource.h`), so packages take their caller's device, never `MTLCreateSystemDefaultDevice()`
- Headers declaring a type under `__OBJC__` and `void*` elsewhere show a `.cpp` unit `void*` where a `.mm` unit sees the protocol type
- Targets calling a framework class or function link the path `find_library(<var> <Framework> REQUIRED)` returns, as `LINK_LIBRARIES_ONLY_TARGETS` refuses a framework name
- Apple SDK headers define `pascal` as an empty macro (`ConditionalMacros.h`), so a unit including them spells mp-units' `si::pascal` as `si::unit_symbols::Pa`
- Protocol types bind no framework symbol, so a library naming them alone links no framework, and `-fobjc-link-runtime` supplies the runtime
- `-Wl,-dead_strip_dylibs` drops each framework a binary binds no symbol of, and `dyld_info -imports` lists those symbols
- ARC and selector warnings are `-Warc-repeated-use-of-weak`, `-Wimplicit-retain-self`, `-Wundeclared-selector`, and `-Wstrict-selector-match`
