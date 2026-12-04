# [THIRD_PARTY_LIBRARIES]

Covers C++ a module links that UnrealBuildTool does not compile, a library built by CMake or another build.

## [01]-[FLAGS]

UnrealBuildTool compiles each Mac module source with the Apple clang of `xcode-select` and these flags, which a library passing types to a module matches:

| [INDEX] | [FLAG]                                               | [SETTING]                                      |
| :-----: | :--------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `-std=c++20`                                         | `CppStandardVersion`, `Cpp23` experimental     |
|  [02]   | `-fno-rtti`                                          | `bUseRTTI` false                               |
|  [03]   | `-fexceptions`                                       | Every Mac module, whatever `bEnableExceptions` |
|  [04]   | `-fvisibility-ms-compat -fvisibility-inlines-hidden` | `bHideSymbolsByDefault` true                   |
|  [05]   | `-x objective-c++`, no `-fobjc-arc`                  | `bEnableObjCAutomaticReferenceCounting` false  |
|  [06]   | `-ffp-contract=off`                                  | `FPSemantics` `Default` or `Precise`           |
|  [07]   | `-stdlib=libc++`                                     | Mac SDK's libc++ headers and dylib             |

- `<project>/Intermediate/Build/Mac/arm64/UnrealEditor/<configuration>/<module>/<source>.o.rsp` holds a source's whole command
- Objective-C headers a library shares with a module compile there under manual reference counting, so they declare nothing that needs `-fobjc-arc`
- Floating results of a library compiled with contraction on differ from the module's, so its build takes `-ffp-contract=off`
- Linux modules compile against the toolchain's static libc++ under `-nostdinc++`, which a library passing standard types to them matches

## [02]-[TARGETS]

Libraries build for each architecture and deployment target a module links them for:
- AutomationTool `BuildPlugin` links a Mac plug-in `arm64+x64` in Development, and editor builds the host's architecture alone
- Libraries built for `arm64` alone link into an editor build and fail `BuildPlugin`, so a plug-in's libraries hold both architectures
- `<engine>/Config/Mac/Mac_SDK.json` states `EditorDeploymentTarget` and `DeploymentTarget`, and a library for editors and games takes the lower
