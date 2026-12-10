# [THIRD_PARTY_LIBRARIES]

Covers C++ a module links that UnrealBuildTool does not compile, a library built by CMake or another build.

## [01]-[FLAGS]

Read UnrealBuildTool's compile response files for each configuration and architecture. Mac module flags and their governing settings:

| [INDEX] | [FLAG]                                               | [SETTING]                                      |
| :-----: | :--------------------------------------------------- | :--------------------------------------------- |
|  [01]   | `-std=c++20`, `-std=c++23`, `-std=c++2c`             | `CppStandard`: `Cpp20`, `Cpp23`, `Latest`      |
|  [02]   | `-fno-rtti`                                          | `bUseRTTI` false                               |
|  [03]   | `-fexceptions`                                       | Every Mac module, whatever `bEnableExceptions` |
|  [04]   | `-fvisibility-ms-compat -fvisibility-inlines-hidden` | `bHideSymbolsByDefault` true                   |
|  [05]   | `-x objective-c++`, no `-fobjc-arc`                  | `bEnableObjCAutomaticReferenceCounting` false  |
|  [06]   | `-ffp-contract=off`                                  | MacToolChain disables FMA contraction          |
|  [07]   | `-stdlib=libc++`                                     | Mac SDK's libc++ headers and dylib             |

- `<project>/Intermediate/Build/Mac/<architecture>/UnrealEditor/<configuration>/<module>/<source>.o.rsp` holds a source's compiler arguments
- Objective-C headers shared with a module compile under its ARC or manual reference counting mode
- Libraries sharing exact floating-point results with a module match its FP semantics and contraction flag
- Linux modules compile against the toolchain's static libc++ under `-nostdinc++`, which a library passing standard types to them matches

## [02]-[TARGETS]

Libraries build for each architecture and deployment target a module links them for:
- AutomationTool `BuildPlugin` defaults to `arm64+x64` on Mac, and `-Architecture_Mac` overrides its architecture list
- Each linked library holds every architecture selected for the plug-in
- `<engine>/Config/Mac/Mac_SDK.json` states `EditorDeploymentTarget` and `DeploymentTarget`, and a library for editors and games takes the lower
