---
name: testing
description: "Use when writing, running, or debugging tests of code that calls RhinoCommon, Grasshopper, or Grasshopper 2, covering in-process hosts, macOS setup, CI, and test design"
---

# [RHINO_TESTING]

Covers tests that load an installed Rhino into the test process and drive documents, plug-ins, and Grasshopper solutions through RhinoCommon. Every test touching a RhinoCommon type needs an installed, licensed Rhino, as RhinoCommon geometry calls native Rhino libraries.

[REFERENCES]:
- [01]-[GRASSHOPPER](references/grasshopper.md): Grasshopper 1 and 2 documents, components, inputs, solutions, and file fixtures under test
- [02]-[CI](references/ci.md): Runner choice, licensing, Rhino installation, step order, and failures of Rhino test jobs

[TEMPLATES]:
- [01]-[TESTS_CSPROJ](templates/Tests.csproj.template): Test project saved as `Tests/Tests.csproj`, with references, install gate, checkers, and dumps
- [02]-[RHINOTESTHOST](templates/RhinoTestHost.cs): Entry point, Rhino's lifetime, main-thread dispatch, and per-test Rhino checks
- [03]-[DARWIN](templates/Darwin.cs): Scratch profile, license, run loop, and viewed documents on macOS
- [04]-[WINDOWS](templates/Windows.cs): Assembly resolution, message loop, and viewed documents on Windows
- [05]-[RHINOTESTS](templates/RhinoTests.cs): Grid property with its pinned fact, document round trip, and a test of mode `Interface` alone
- [06]-[GRASSHOPPERTESTS](templates/GrasshopperTests.cs): Grasshopper 2 component solved headless with outputs and messages asserted
- [07]-[BACKGROUND](templates/background.m): Injected library keeping Rhino unfocused, refusing modal prompts, and redirecting preferences

Templates test a placeholder project `Library` (`Slabs.Extrude`, `Slabs.Place`, `SlabVolumeComponent`), rename them to the code under test.

## [01]-[RUNNING]

### [01.1]-[HOSTS]

Pick host by platform and by what the code under test touches:

| [INDEX] | [HOST]             | [PLATFORMS]    | [FRAMEWORK] | [USE]                                                     |
| :-----: | :----------------- | :------------- | :---------- | :-------------------------------------------------------- |
|  [01]   | Template host      | Windows, macOS | `xunit.v3`  | Documents, plug-ins, Grasshopper 2, per-test Rhino checks |
|  [02]   | Rhino.Testing      | Windows, Linux | `NUnit`     | McNeel's harness, Grasshopper 1 `.gh` assertion files     |
|  [03]   | Rhino-free project | Any            | Any         | Logic with no RhinoCommon type in its signatures or body  |
|  [04]   | Running Rhino      | Windows, macOS | None        | Commands, views, dialogs, and anything needing user input |

Logic with no Rhino type belongs in a Rhino-free project tested everywhere, and Rhino-bound tests stay few and deep. Running Rhino through `rhino:host` suits interactive checks alone.

### [01.2]-[COMMANDS]

`global.json` selects Microsoft.Testing.Platform for `dotnet test`:

```json
{
    "test": {
        "runner": "Microsoft.Testing.Platform"
    }
}
```

```bash
dotnet test --project Tests/Tests.csproj
dotnet test --project Tests/Tests.csproj -- --filter-class 'Tests.SlabTests' --filter-method '*Undo*'
dotnet test --project Tests/Tests.csproj --configuration Headless --no-build --results-directory <absolute-dir>
dotnet test --project Tests/Tests.csproj -p:TestingPlatformCommandLineArguments= --list-tests
dotnet test --project Tests/Tests.csproj --configuration Headless '-p:TestingPlatformCommandLineArguments=--filter-not-trait RhinoMode=Interface' --list-tests
```

- `TestingPlatformCommandLineArguments` precede every run's arguments, and `-p:` replaces them, as an option given twice fails with exit code 5
- `--filter-trait`, `--filter-namespace`, `--filter-not-*`, and `--filter-query` select tests
- `--list-tests` lists selected tests without booting Rhino, and takes empty project arguments, as `--report-trx` conflicts with listing
- Runs print one summary line per assembly, failed tests with their captured command window lines, and the TRX path

Exit codes decide what to read next:

| [INDEX] | [CODE] | [MEANING]                     | [READ]                                                  |
| :-----: | :----: | :---------------------------- | :------------------------------------------------------ |
|  [01]   |  `2`   | One or more tests failed      | Failure messages, `Standard output` of each failed test |
|  [02]   |  `3`   | Test run canceled             | Cancellation or watchdog log                            |
|  [03]   |  `5`   | Invalid command line          | Option named in the message                             |
|  [04]   |  `7`   | Test host exited unexpectedly | Crash sequence log, crash report, macOS `.ips` report   |
|  [05]   |  `8`   | Zero tests ran                | Filter or test discovery                                |

### [01.3]-[RHINO_TESTING]

Rhino.Testing is McNeel's NUnit harness, configured by `Rhino.Testing.Configs.xml` beside the test assembly (`CopyToOutputDirectory`):
- `<Settings>` takes `RhinoSystemDirectory`, `LoadGrasshopper`, `LoadGrasshopper2`, `LoadEto`, `LoadRDK`, `CreateRhinoDoc`, and `CreateRhinoView`
- `<LoadPlugins><Plugin Location="..."/></LoadPlugins>` lists plug-ins to load
- `RhinoSystemDirectory` takes an absolute path, and an empty or missing one lets Rhino.Inside find the install
- Every machine reading the file gets the same values, as elements take no platform condition
- `[SetUpFixture]` subclass of `RhinoSetupFixture` boots Rhino once per run
- `[RhinoTestFixture]` boots Rhino at discovery for test cases with data naming RhinoCommon types
- `CreateRhinoDoc` sets `RhinoDoc.ActiveDoc` to one shared headless document, and tests writing a document create their own
- Tests run on the thread that booted Rhino, which serves as Rhino's main thread, and NUnit parallelism stays off

### [01.4]-[CHECKS]

Rhino catches exceptions inside its callbacks and writes command output to its command window alone, and these members report both to a test:

| [INDEX] | [CHECK]             | [MEMBER]                                        | [REPORTS]                                                     |
| :-----: | :------------------ | :---------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Swallowed exception | `HostUtils.OnExceptionReport`                   | Exceptions in `InvokeOnUiThread`, events, commands, plug-ins  |
|  [02]   | Command output      | `RhinoApp.CommandWindowCaptureEnabled`          | Lines `CapturedCommandWindowStrings(true)` drains on main     |
|  [03]   | Debug strings       | `HostUtils.SendDebugToCommandLine`              | `HostUtils.DebugString` lines in the captured output          |
|  [04]   | Object validity     | `IsValidWithLog(out string log)`                | First openNURBS defect, log goes in the assertion message     |
|  [05]   | Brep validity       | `Brep.IsValidTopology`, then `IsValidGeometry`  | Topology defect, then geometry defect, each with its log      |
|  [06]   | Mesh defects        | `Mesh.Check(TextLog, ref MeshCheckParameters)`  | Degenerate faces, naked and non-manifold edges, intersections |
|  [07]   | Document integrity  | `RhinoDoc.Audit(TextLog, attemptRepair: false)` | Table and object defects of the whole document                |
|  [08]   | Undo grouping       | `RhinoDoc.GetUndoRecords()`                     | Undo records newest first, with descriptions                  |
|  [09]   | Added object        | `ObjectTable.Add*` return value                 | `Guid.Empty` on refusal                                       |

- Brep checks run topology, then geometry, then `IsValidTolerancesAndFlags`, each assuming the one before passed
- `File3dm.IsValid` and `File3dm.Audit` pass for every file, so saved files are read back and their objects checked
- Template host fails each test that raised an `OnExceptionReport` event and writes captured lines to the test's output

### [01.5]-[DEBUGGING]

With `--hangdump` or `--crashdump` on, Microsoft.Testing.Platform runs tests in a child process, named by `--internal-testhostcontroller-pid`, where debuggers attach:

| [INDEX] | [ARTEFACT]                           | [WRITER]                               | [HOLDS]                                                 |
| :-----: | :----------------------------------- | :------------------------------------- | :------------------------------------------------------ |
|  [01]   | `<assembly>_<id>_crash.sequence.log` | `--crashdump`                          | Tests started and ended, last line without end is cause |
|  [02]   | `<assembly>_<pid>_crash.dmp`         | `--crashdump --crashdump-type Mini`    | Managed and native state at the crash                   |
|  [03]   | `<dump>.crashreport.json`            | `--crash-report-if-supported`          | Threads and frames of the crash as JSON                 |
|  [04]   | Hang dump                            | `--hangdump --hangdump-timeout <time>` | Process state when a test outlived the timeout          |
|  [05]   | `dotnet-<time>.ips`                  | Crash reporter of macOS                | Exception type, signal, and native frames of the crash  |
|  [06]   | TRX file                             | `--report-trx`                         | Results, recovered after a crash                        |

```bash
tail -n +2 ~/Library/Logs/DiagnosticReports/dotnet-<time>.ips | jq -r --argjson n 12 '.exception.type, .exception.signal, (.faultingThread as $t | .threads[$t].frames[:$n][] | .symbol // "?")'
```

- Dump type `Full` writes all of Rhino's memory, so projects take `Mini`
- `DOTNET_DbgEnableMiniDump=1`, `DOTNET_DbgMiniDumpName`, and `DOTNET_EnableCrashReport=1` in an `Exec` task dump its process alone
- Use `rhino:debugging` for attaching to a test host

## [02]-[HOST]

### [02.1]-[INSTALL]

- Rhino for Mac installs as `Rhino <major>.app` in `/Applications` or `~/Applications`, and the host takes the major from `RhinoSdkLine`
- Rhino licenses on macOS and Windows desktops through the Rhino account signed in to the app once by hand
- `RhinoApplication` names `Rhino <major>.app` on macOS and `CoreDllPath` under `HKLM\SOFTWARE\McNeel\Rhinoceros\<major>.0\Install` on Windows
- Tests on macOS run on the .NET host inside Rhino, at `Contents/Frameworks/RhCore.framework/Resources/dotnet/<arch>/dotnet`
- Tests on Windows run on the system .NET host at `InstallLocation` under `HKLM\SOFTWARE\dotnet\Setup\InstalledVersions\<arch>` (32-bit view)

### [02.2]-[BOOT]

Template `Main` runs the test framework on a worker and Rhino on the process main thread:
1. `Resolver.Initialize` runs before discovery, as xUnit loads exported types
2. Assembly fixture requests startup, so listing tests leaves Rhino unloaded
3. Main thread subscribes to `RhinoApp.LicenseStateChanged`, then constructs one `RhinoCore`, its `WindowStyle` read from the mode
4. `RhinoApp.CanSave`, or an event with `CallingRhinoCommonAllowed`, releases the worker, and a later revocation is a host fault
5. Main thread pumps events until fixture teardown requests shutdown, then disposes `RhinoCore`
6. Teardown awaits that disposal, so xUnit reports its faults before the run status

Thread rules of the host:
- `RhinoApp.InvokeOnUiThread` posts work to Rhino's main thread, and the test worker awaits its result
- Exceptions in one posted callback drop every callback queued behind it, so the host reruns its own queue on each `OnExceptionReport` event
- `InvokeAndWait` shares static state across callers, so tests use `RhinoTestHost.OnMainThread`
- Startup waits are unlimited under a debugger, and the hang dump ends a process blocked in a native call

Boot on macOS:
- Headless `RhinoCore` initializes licensing, while a windowed one needs `RhinoApp.RefreshRhinoLicense()`
- `CFRunLoop.Main` runs on the main thread, and the main dispatch queue posts its `Stop`
- Full AppKit launch expects an application bundle and opens the test runner's arguments as documents
- Function `_exit` ends the process after reports are written, as Rhino's foreground threads can outlive disposal and abort a normal exit
- `RhinoDoc.Dispose()` closes headless documents alone, so a viewed test clears `Modified` and closes its `NSDocument`

Boot on Windows:
- `Resolver.Initialize` takes the parent folder of `CoreDllPath`
- Rhino.Inside resolves from `System`, `System\netcore`, and `Plug-ins\Grasshopper`, and the host from other .NET folders under `Plug-ins`
- Main thread pushes one `DispatcherFrame` on the WPF dispatcher Eto installs, and the run's completion clears its `Continue` from any thread
- `ComponentDispatcher.ThreadIdle` calls `RhinoCore.DoIdle()`, and `Dispatcher.Yield` at `ApplicationIdle` repeats it while idle work remains
- Exceptions from `DoIdle` join the faults `OnExceptionReport` collects, failing the running test
- `DoEvents` dispatches only while a Rhino window is active, and Eto `RunIteration` returns with a wake message still posted
- Loops around `DoEvents` and `RunIteration` therefore never wait, skip `DoIdle`, and leave operations below `Background` unrun

Headless Rhino for Mac behaves in ways tests meet:
- Every document is headless, `RhinoDoc.Create` included, and headless documents raise no `RhinoDoc` events
- Commands prompting in a headless document crash the process or block the main thread, so tests call the code a command calls
- `PlugIn.LoadPlugIn(<path>)` registers the plug-in in the Rhino profile for later sessions, `PlugIn.LoadPlugIn(<guid>)` loads an installed one
- Startup prints `Could not find <assembly>` and `3DconnexionNavlib` lines that change nothing

### [02.3]-[PROFILE]

Rhino writes settings, logs, templates, and plug-in registration under its profile, so macOS runs use a scratch home:
- Scratch homes hold `RegInfo.json`, `License Manager`, and `keypairs` of the licensed profile, with `Library/Application Support` created first
- `setenv` and `Environment.SetEnvironmentVariable` both set `HOME` and `CFFIXED_USER_HOME` before the resolver runs, as .NET caches its environment
- Dump child processes inherit their parent's scratch home, and the parent deletes it
- `cfprefsd` reads the account's real home, so `background.m` redirects Rhino's preference domains to the scratch profile
- `background.m` prohibits activation and keeps document windows transparent and behind every window, with their display pipelines running
- Modal prompts are refused and fail the test they appear in, while a license refresh runs its progress session with no window
- File leases keep test hosts from overlapping, and an interactive Rhino on the same Cloud Zoo license fails the run
- Tests launching desktop Rhino run it under `sandbox-exec` denying `cfprefsd` and owner home writes, as LaunchServices writes the real domain
- Desktop launches drop inherited `XDG_*_HOME` variables, as NuGet inside Rhino caches under `XDG_DATA_HOME` ahead of the scratch home

### [02.4]-[MSBUILD]

Rhino SDK packages build on every OS with no Rhino installed, and the installed app joins at run time alone. Root `Directory.Build.props` states one SDK line that every package row and the host derive from:

```xml
<PropertyGroup Label="Rhino SDK">
    <RhinoSdkLine>[9.3.26342.14001-rc, 9.4)</RhinoSdkLine>
    <RhinoSdkVersion>$(RhinoSdkLine.TrimStart(`[`).Split(`,`)[0])</RhinoSdkVersion>
    <RhinoSdkBuild>$(RhinoSdkVersion.Split(`-`)[0])</RhinoSdkBuild>
    <RhinoSdkMajor>$(RhinoSdkBuild.Split(`.`)[0])</RhinoSdkMajor>
</PropertyGroup>
```

`Directory.Packages.props` versions each SDK package by one property, and the template names packages without versions:

```xml
<PackageVersion Include="Grasshopper"  Version="$(RhinoSdkLine)" />
<PackageVersion Include="Grasshopper2" Version="$(RhinoSdkLine)" />
<PackageVersion Include="RhinoCommon"  Version="$(RhinoSdkLine)" />
```

Test project folders hold a `Directory.Build.props` that imports its parent, then sets the default, as the SDK reads `Configuration` before the body:

```xml
<Project>
    <Import Project="$([MSBuild]::GetPathOfFileAbove('Directory.Build.props', '$(MSBuildThisFileDirectory)../'))" />
    <PropertyGroup>
        <Configuration>Interface</Configuration>
    </PropertyGroup>
</Project>
```

Template project holds every other setting:

| [INDEX] | [SETTING]                                       | [VALUE]                          | [EFFECT]                                            |
| :-----: | :---------------------------------------------- | :------------------------------- | :-------------------------------------------------- |
|  [01]   | `RhinoCommon`, `Grasshopper`, `Grasshopper2`    | `ExcludeAssets="runtime"`        | Installed copies load, as a second one splits types |
|  [02]   | `RhinoSdkLine` lower bound                      | `RhinoSdkBuild`, `RhinoSdkMajor` | Oldest Rhino accepted, app it resolves              |
|  [03]   | `TargetFrameworks`, `EnableWindowsTargeting`    | `net10.0;net10.0-windows`        | Rhino 9's runtime, both built on every OS           |
|  [04]   | `IsTestProject`, `IsTestingPlatformApplication` | `false` off framework's OS       | `net10.0` tests on macOS, `-windows` on Windows     |
|  [05]   | `XunitAutoGeneratedEntryPoint`                  | `false`                          | Host's own `Main`                                   |
|  [06]   | `GenerateSelfRegisteredExtensions`              | `true`                           | `SelfRegisteredExtensions` in every inner build     |
|  [07]   | `Configurations`, `RhinoMode` option            | `Interface;Headless;Debug`       | `guard-malloc` on macOS, `Debug` in `Interface`     |
|  [08]   | `Optimize`                                      | `true`                           | In `Interface` and `Headless` alone                 |
|  [09]   | `Microsoft.WindowsDesktop.App.Ref`              | `ExcludeAssets="all"`            | `System.Windows.Forms` RhinoCommon names            |
|  [10]   | `RuntimeEnvironmentVariable`                    | `DYLD_INSERT_LIBRARIES`          | Background and `libgmalloc` libraries               |
|  [11]   | `TestingPlatformCommandLineArguments`           | TRX, hang dump, crash dump       | `Debug` keeps TRX and disables dumps                |
|  [12]   | `RunCommand`, `RunArguments`                    | `exec <dll>`                     | Tests run on the runtime Rhino uses                 |

- Target `FilterRhinoRuntimeAssets` drops copy-local assemblies an installed Rhino includes, and SDK-only builds succeed without Rhino
- Target `ResolveRhinoApplication` runs before `ComputeRunArguments` and fails on a missing Rhino or a stale copy of its assemblies
- Target `BuildBackground` compiles `background.m` into the test output on macOS
- Both frameworks restore into one lock file on every OS

Rhino-bound projects in one repository share the template's settings as one harness `.props` and `.targets` pair:
- Each project folder's `Directory.Build.props` imports its parent, then the harness `.props`, as the SDK reads `Configuration` before the body
- Harness `.props` sets both target frameworks, configurations, `RhinoMode`, `Optimize`, and `RhinoApplication`
- `CustomBeforeMicrosoftCSharpTargets` names its `.targets`. A project loading on one OS alone narrows `TargetFrameworks`
- Harness `.targets` holds references, host sources, the targets above, and checker insertion, keyed on the kind
- Kinds come from the project: `.Tests` names a test host, other names a `Headless` benchmark host, `RhinoInProcess=false` an installed-app driver
- Installed-app projects keep app resolution and the file lease alone, with no Rhino.Inside boot and no RhinoCommon reference
- `RhinoApplication` resolves in the harness alone, so no other project names the app and no compile path reaches it
- `ProjectReference` items take `SetConfiguration="Configuration=Release"` under the plain modes, so host configurations share one library build

## [03]-[TEST_DESIGN]

### [03.1]-[ASSERTIONS]

Tests prove the code under test decides correctly, RhinoCommon's own behavior is McNeel's to test:
- Assert contract properties of each result (validity with its log, solidity, counts) and measures against an analytic or independent value
- State each rule the code owns (a second reconcile plans nothing) as a CsCheck property over generated inputs
- Name each branch the code owns (invalid input, degenerate size, boundary values) in theory data, properties cover the space between
- Check interpolations at an interior parameter (`Interpolate(I, R(θ), t) ≈ R(tθ)`), as a nearest-end implementation passes both end points
- Assert absence and refusal as values (`null`, `Guid.Empty`, an error message) when the code reports failure that way
- Break the subject once (drop a cap, scale an output) and watch each test fail
- Read written state back (object table, layer table, saved file) after each write
- View tests compare captures of one view taken before and after the change

### [03.2]-[TOLERANCES]

- Tolerances come from the operation: `ModelAbsoluteTolerance` and `ModelAngleToleranceRadians` for documents, the subject's argument for geometry
- Assertion tolerance scales with the quantity (area times length tolerance for a volume)
- `RhinoMath.ZeroTolerance` and `RhinoMath.SqrtEpsilon` bound floating error of exact arithmetic
- Generators place values on the model tolerance grid inside a model's range (integers times tolerance), as arbitrary doubles reach denormals
- Angle comparisons take a tolerance above `RhinoMath.SqrtEpsilon`, which `Vector3d.VectorAngle` of equal directions can exceed
- `Transform.GetQuaternion` returns true with a NaN quaternion for turns within 1.8° of 180°, so rotation cases fall on both sides of that band
- `Mesh.SolidOrientation` reads a cached flag that `Flip` leaves and `DuplicateMesh` copies, so tests read orientation from face normals
- Units stay explicit: set `ModelUnitSystem` on documents a test creates and convert with `RhinoMath.UnitScale`

### [03.3]-[DOCUMENTS]

- Each test creates its document with `RhinoDoc.CreateHeadless(null)` or `RhinoDoc.OpenHeadless(<file>)` inside `using` and names it by reference
- Document, plug-in, and command work runs on Rhino's main thread, and a tuple of observations returns to the test thread for its assertions
- Geometry construction and queries run on any thread
- `BeginUndoRecord` and `EndUndoRecord` group a change, `GetUndoRecords` proves grouping, and `Undo` proves reversal
- `ObjectCount(new ObjectEnumeratorSettings())` counts active objects, `Objects.Count` includes objects an undo removed
- `Audit` after each mutation sequence catches table defects no single object reports
- Files round trip through `Write3dmFile` with `SuppressDialogBoxes` and `File3dm.Read`, into a temporary folder the test deletes
- Failed tests attach their document, written as `.3dm`, to the test result through `TestContext.Current.AddAttachment`

### [03.4]-[ISOLATION]

- Tests run serially: command window, active document, plug-in registry, and exception reports are process-wide
- Class or collection fixtures load what a group of tests needs (Grasshopper 2, a plug-in)
- Test data (`.3dm`, `.gh`, `.ghz`) sits beside the tests with `CopyToOutputDirectory` and loads from `AppContext.BaseDirectory`
- Properties sample on one thread (`CsCheck_Threads` `1` as a `RuntimeEnvironmentVariable`)
- Property failures are defects the code always held: rerun the printed seed, pin the shrunk input as a `[Fact]`, fix the cause
- Properties that mutate a document create a headless document per sample, as a shared one keeps state into later samples and shrinks
- Tests requiring views, commands, or document events take `[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]`, which `Headless` filters out
- Timeouts bound waits (Grasshopper 2 solutions, hang dumps)

### [03.5]-[GROUPING]

- One test class per unit under test, sections per contract (geometry, document, outputs) under `// --- [GROUP]` dividers
- Test names state the contract (`PlacedSlabsShareOneUndoRecordAndSurviveSave`)
- Rhino-bound and Rhino-free tests sit in separate projects, the Rhino-bound project behind the install gate
