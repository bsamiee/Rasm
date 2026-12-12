# [THIRD_PARTY_LIBRARIES]

Declare a prebuilt library in a `.Build.cs` with `Type = ModuleType.External`. Use `PublicSystemIncludePaths` for headers and `PublicAdditionalLibraries` for link inputs. For a dylib, use an `@rpath` install name and add it to `RuntimeDependencies` for staging. Store the dylib outside `Source` so UBT can add its rpath. Use `PublicFrameworks` for SDK frameworks and `PublicAdditionalFrameworks` for bundled frameworks. Inspect install names, dependencies, and load commands with `otool -D`, `otool -L`, and `otool -l`.

## [01]-[FLAGS]

Read the consuming module's compile response file under `Intermediate/Build/Mac/<architecture>/<target>/<configuration>/<module>`. Match the compiler, SDK, and options that affect shared declarations and data layout.

| [INDEX] | [FLAG]                                               | [SETTING]                                    |
| :-----: | :--------------------------------------------------- | :------------------------------------------- |
|  [01]   | `-std=...`                                           | Module and target `CppStandard`              |
|  [02]   | `-fno-rtti`                                          | `bUseRTTI` and target `bForceEnableRTTI`     |
|  [03]   | `-fexceptions`                                       | MacToolChain enables exceptions              |
|  [04]   | `-fvisibility-ms-compat -fvisibility-inlines-hidden` | `bHideSymbolsByDefault`                      |
|  [05]   | `-fobjc-arc`                                         | `bEnableObjCAutomaticReferenceCounting`      |
|  [06]   | `-ffp-contract=off`                                  | MacToolChain disables FMA contraction        |
|  [07]   | `-stdlib=libc++`                                     | Apple toolchain's libc++ headers and runtime |

- Keep RTTI, compiler-dependent types, and exceptions inside a library with different compiler settings. Define who owns each resource
- Match the consuming module's ARC mode for shared Objective-C++ headers whose declarations depend on it
- Match the caller's floating-point settings when values must compare exactly, such as derived data generated across architectures

On Linux, match Unreal's toolchain and libc++ for shared C++ standard library types. Unreal's bundled-libc++ configuration compiles with `-nostdinc++` and links libc++ statically.

## [02]-[TARGETS]

- AutomationTool `BuildPlugin` selects `arm64+x64` on Mac unless `-Architecture_Mac` overrides it
- Check universal libraries with `lipo -archs`. For separate artifacts, select libraries by architecture in the module rules
- Use a deployment target no higher than the oldest consumer

`Engine/Config/Mac/Mac_SDK.json` provides the engine defaults `EditorDeploymentTarget` and `DeploymentTarget`.
