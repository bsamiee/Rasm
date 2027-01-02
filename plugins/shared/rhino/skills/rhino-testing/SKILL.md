---
name: rhino-testing
description: "Use when writing, running, or debugging tests of code that calls RhinoCommon or Grasshopper 2, covering in-process hosts, macOS setup, CI, and test design"
---

# [RHINO_TESTING]

Tests that call native Rhino through RhinoCommon need an installed, licensed Rhino. `Point3d` addition runs in managed code, while `Vector3d.Unitize` and `Point4d` equality call native code.

[REFERENCES]:
- [01]-[GRASSHOPPER_2](references/grasshopper-2.md): Grasshopper 2 documents, components, inputs, solutions, and file fixtures under test
- [02]-[CI](references/ci.md): Runner choice, licensing, Rhino installation, step order, and failures of Rhino test jobs

[TEMPLATES]:
- [01]-[TESTS_CSPROJ](templates/Rhino.Examples.Tests.csproj): Standalone Rhino and Grasshopper host project, including the SDK references and runtime settings
- [02]-[RHINOTESTHOST](templates/RhinoTestHost.cs): Entry point, Rhino's lifetime, main-thread dispatch, and per-test Rhino checks
- [03]-[DARWIN](templates/Darwin.cs): Scratch profile, license, run loop, and viewed documents on macOS
- [04]-[WINDOWS](templates/Windows.cs): Assembly resolution, message loop, and viewed documents on Windows
- [05]-[RHINOTESTS](templates/RhinoTests.cs): Capped and open extrusions, grouped undo, a 3DM round trip, and an `Interface` viewport capture
- [06]-[GRASSHOPPERTESTS](templates/GrasshopperTests.cs): Headless Grasshopper 2 solutions for a prism volume component with a closed or open profile
- [07]-[BACKGROUND](templates/background.m): Injected library keeping Rhino unfocused, refusing modal prompts, and redirecting preferences
- [08]-[MODAL_WINDOW_ORDERING](templates/modal_window_ordering.h): Private `NSApplication` category for ordering modal windows
- [09]-[COMPILE_FLAGS](templates/compile_flags.txt): Compiler flags of `background.m`, which the project, clangd and clang-tidy read
- [10]-[TESTCONFIG](templates/testconfig.json): Run policy beside the project, with TRX, dumps, and failing skips and warnings

The examples run against RhinoCommon and Grasshopper 2 directly. `ExtrusionTests` checks a grid of dimensions and its smallest solid. `PrismVolumeTests` supplies curve and height trees to the included component, then reads its output and error messages.

## [01]-[RUNNING]

### [01.1]-[HOSTS]

Pick host by platform and by what the code under test touches:

| [INDEX] | [HOST]             | [PLATFORMS]           | [FRAMEWORK] | [USE]                                                     |
| :-----: | :----------------- | :-------------------- | :---------- | :-------------------------------------------------------- |
|  [01]   | Template host      | Windows, macOS        | `xunit.v3`  | Documents, plug-ins, Grasshopper 2, per-test Rhino checks |
|  [02]   | Shared harness     | Windows, macOS, Linux | `xunit.v3`  | Template host, and `Headless` suites on Rhino for Linux   |
|  [03]   | Rhino.Testing      | Windows, Linux        | `NUnit`     | McNeel's in-process NUnit fixture and host settings       |
|  [04]   | Rhino-free project | Any                   | Any         | Logic whose calls reach no native Rhino code              |
|  [05]   | Running Rhino      | Windows, macOS        | None        | Commands, views, dialogs, and anything needing user input |

Logic whose calls reach no native Rhino code belongs in a Rhino-free project tested everywhere, managed RhinoCommon values and enums included, and Rhino-bound tests stay few and deep. Running Rhino through `rhino:rhino-host` suits interactive checks alone.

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
dotnet test --project Tests/Rhino.Examples.Tests.csproj
dotnet test --project Tests/Rhino.Examples.Tests.csproj -- --filter-class 'Tests.ExtrusionTests' --filter-method '*Undo*'
dotnet test --project Tests/Rhino.Examples.Tests.csproj --configuration Headless --no-build --results-directory <absolute-dir> --results-directory-layout per-module
dotnet test --project Tests/Rhino.Examples.Tests.csproj --config-file <discovery.json> --list-tests
dotnet test --project Tests/Rhino.Examples.Tests.csproj --configuration Headless --config-file <discovery.json> --list-tests
```

- `Microsoft.Testing.Platform.MSBuild` copies `testconfig.json` beside the assembly as `$(AssemblyName).testconfig.json`
- `TestingPlatformCommandLineArguments` adds the `Headless` trait filter
- `--filter-trait`, `--filter-namespace`, `--filter-not-*`, and `--filter-query` select tests
- `--list-tests` lists tests without booting Rhino and takes `--config-file` naming `{}`, as `report-trx` and `minimum-expected-tests` refuse listing
- Runs print one summary line per assembly, failed tests with their captured command window lines, and the TRX path

Exit codes decide what to read next:

| [INDEX] | [CODE] | [MEANING]                     | [READ]                                                  |
| :-----: | :----: | :---------------------------- | :------------------------------------------------------ |
|  [01]   |  `2`   | One or more tests failed      | Failure messages, `Standard output` of each failed test |
|  [02]   |  `3`   | Test run canceled             | Cancellation or watchdog log                            |
|  [03]   |  `5`   | Invalid command line          | Option named in the message                             |
|  [04]   |  `7`   | Test host exited unexpectedly | Crash sequence log, crash report, macOS `.ips` report   |
|  [05]   |  `8`   | Zero tests ran                | Filter or test discovery                                |
|  [06]   |  `9`   | Too few tests ran             | Module selection and `minimum-expected-tests`           |

### [01.3]-[RHINO_TESTING]

Rhino.Testing is McNeel's NUnit harness, configured by `Rhino.Testing.Configs.xml` beside the test assembly (`CopyToOutputDirectory`):
- `<Settings>` takes `RhinoSystemDirectory`, `LoadGrasshopper2`, `LoadEto`, `LoadRDK`, `CreateRhinoDoc`, and `CreateRhinoView`
- `<LoadPlugins><Plugin Location="..."/></LoadPlugins>` lists plug-ins to load
- `RhinoSystemDirectory` takes an absolute path, and an empty or missing one lets Rhino.Inside find the install
- Every machine reading the file gets the same values, as elements take no platform condition
- `[SetUpFixture]` subclass of `RhinoSetupFixture` boots Rhino once per run
- `[RhinoTestFixture]` boots Rhino at discovery for test cases with data naming RhinoCommon types
- `CreateRhinoDoc` sets `RhinoDoc.ActiveDoc` to one shared headless document, and tests writing a document create their own
- Rhino boots on the NUnit worker running the setup fixture, which becomes Rhino's main thread, so tests run there only with NUnit parallelism off

### [01.4]-[CHECKS]

Rhino catches exceptions inside its callbacks and writes command output to its command window alone, and these members report both to a test:

| [INDEX] | [CHECK]             | [MEMBER]                                        | [REPORTS]                                                     |
| :-----: | :------------------ | :---------------------------------------------- | :------------------------------------------------------------ |
|  [01]   | Swallowed exception | `HostUtils.OnExceptionReport`                   | Exceptions in `InvokeOnUiThread`, events, commands, plug-ins  |
|  [02]   | Command output      | `RhinoApp.CommandWindowCaptureEnabled`          | Lines `CapturedCommandWindowStrings(true)` drains on main     |
|  [03]   | Debug strings       | `HostUtils.SendDebugToCommandLine`              | `HostUtils.DebugString` lines in the captured output          |
|  [04]   | Object validity     | `IsValidWithLog(out string log)`                | First openNURBS defect, log goes in the assertion message     |
|  [05]   | Mesh defects        | `Mesh.Check(TextLog, ref MeshCheckParameters)`  | Degenerate faces, naked and non-manifold edges, intersections |
|  [06]   | Document integrity  | `RhinoDoc.Audit(TextLog, attemptRepair: false)` | Table and object defects of the whole document                |
|  [07]   | Undo grouping       | `RhinoDoc.GetUndoRecords()`                     | Undo records newest first, with descriptions                  |
|  [08]   | Added object        | `ObjectTable.Add*` return value                 | `Guid.Empty` on refusal                                       |

- For Brep diagnostics, run `IsValidTopology`, `IsValidGeometry`, then `IsValidTolerancesAndFlags`. Stop at the first failure and report its log
- `File3dm.IsValid` and `File3dm.Audit` pass for every file, so saved files are read back and their objects checked
- Template host fails each test that raised an `OnExceptionReport` event and writes captured lines to the test's output

### [01.5]-[DEBUGGING]

With `report-trx`, `hangdump`, or `crashdump` on, Microsoft.Testing.Platform runs tests in a child process, named by `--internal-testhostcontroller-pid`, where debuggers attach, and `--config-file` naming a file holding `{}` keeps one process:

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
- Use `rhino:rhino-debugging` for attaching to a test host

## [02]-[HOST]

### [02.1]-[INSTALL]

- Rhino for Mac installs as `Rhino <major>.app` in `/Applications` or `~/Applications`, and the host takes the major from `RhinoSdkLine`
- Rhino licenses on macOS and Windows desktops through the Rhino account signed in to the app once by hand
- `RhinoApplication` names `Rhino <major>.app` on macOS and `CoreDllPath` under `HKLM\SOFTWARE\McNeel\Rhinoceros\<major>.0\Install` on Windows
- Tests on macOS run on the .NET host inside Rhino, at `Contents/Frameworks/RhCore.framework/Resources/dotnet/<arch>/dotnet`
- Tests on Windows use Rhino's installed `System/runtimes/win-<arch>` to select the matching .NET host from `InstallLocation` under `HKLM\SOFTWARE\dotnet\Setup\InstalledVersions\<arch>` (32-bit view). An x64 Rhino installation on Windows Arm64 needs the x64 runtime

### [02.2]-[BOOT]

Template `Main` runs the test framework on a worker and Rhino on the process main thread, so tests reach Rhino's main thread through the host's entry alone:
1. `Resolver.Initialize` runs before discovery, as xUnit loads exported types
2. Assembly fixture requests startup, so listing tests leaves Rhino unloaded
3. Main thread subscribes to `RhinoApp.LicenseStateChanged`, then constructs one `RhinoCore`, its `WindowStyle` read from the mode
4. `RhinoApp.CanSave`, or an event with `CallingRhinoCommonAllowed`, releases the worker, and a later revocation is a host fault
5. Main thread pumps events until fixture teardown requests shutdown, then disposes `RhinoCore`
6. Teardown awaits that disposal, so xUnit reports its faults before the run status

Thread rules of the host:
- `RhinoApp.InvokeOnUiThread` runs work at once on Rhino's main thread and posts it from any other thread without waiting, so a worker awaits a task
- Callbacks `InvokeOnUiThread` posted run as one batch, and an exception in one drops every callback behind it in that batch
- Tests reach the main thread through the host's one entry, which completes each work item once in posting order with its exception in its task
- Host entries survive a foreign callback's exception by reposting their own queue on each `OnExceptionReport` event (`RhinoTestHost.OnMainThreadAsync`)
- `InvokeAndWait` shares one static completion flag and exception across callers, so concurrent callers read each other's results
- Startup waits are unlimited under a debugger, and the hang dump ends a process blocked in a native call

Boot on macOS:
- Headless `RhinoCore` initializes licensing, while a windowed one needs `RhinoApp.RefreshRhinoLicense()`
- `CFRunLoop.Main` runs on the main thread, and the main dispatch queue posts its `Stop`
- Full AppKit launch expects an application bundle and opens the test runner's arguments as documents
- Function `_exit` ends the process after reports are written, as Rhino's foreground threads can outlive disposal and abort a normal exit
- `RhinoDoc.Dispose()` closes headless documents alone, so a viewed test clears `Modified` and closes its `NSDocument`
- AppKit completes no document open in the test host, as no application runs there, so `RhinoDoc.Open` of a file never returns
- New floating views lay out on the next main loop turn, and opening a second one leaves the first with no screen rectangle
- Frames drawn right after objects are added can hold the far plane for them, and no host event marks the frame that holds their depth

Boot on Windows:
- `Resolver.Initialize` takes the parent folder of `CoreDllPath`
- Rhino.Inside resolves the Windows system assemblies. The host adds the managed plug-in directories, including the installed Grasshopper 2 folder
- Main thread pushes one `DispatcherFrame` on the WPF dispatcher Eto installs, and the run's completion clears its `Continue` from any thread
- `ComponentDispatcher.ThreadIdle` calls `RhinoCore.DoIdle()`. A `DispatcherTimer` at `ApplicationIdle` requests another turn while idle work remains
- Exceptions from `DoIdle` join the faults `OnExceptionReport` collects, failing the running test
- `DoEvents` dispatches only while a Rhino window is active, and Eto `RunIteration` returns with a wake message still posted
- Loops around `DoEvents` and `RunIteration` therefore never wait, skip `DoIdle`, and leave operations below `Background` unrun

Boot on Linux:
- `Resolver.Initialize` takes the folder of McNeel's `rhino3d` package: `/usr/lib/rhino3d` from apt, or its unpacked copy in a Nix store
- Rhino.Inside searches no `Plug-ins/<name>` folder there, so the host resolves plug-in assemblies (Grasshopper 2) from `Plug-ins`
- `RHINO_TOKEN` licenses `RhinoCore`, which starts headless alone
- Main thread waits for the run to complete, as Rhino has no event loop there
- Tests run on a .NET runtime outside the package, the system's or a shell's, as the package includes none

Headless Rhino for Mac behaves in ways tests meet:
- Every document is headless, `RhinoDoc.Create` included, so static `RhinoDoc` events stay silent
- `new EventWatcher(includeHeadlessDocuments: true)` receives events of headless documents, on any thread
- Commands prompting in a headless document crash the process or block the main thread, so tests call the code a command calls
- `PlugIn.LoadPlugIn(<path>)` registers the plug-in in the Rhino profile for later sessions, `PlugIn.LoadPlugIn(<guid>)` loads an installed one
- Startup prints `Could not find <assembly>` and `3DconnexionNavlib` lines that change nothing

Rhino on Linux behaves in ways tests meet:
- Every document is headless, `RhinoDoc.Create` included, and `Eto.Forms.Application.Instance` is null
- `RhinoApp.InvokeOnUiThread` runs its work on the calling thread, so hosts serialize Rhino work themselves
- `new Skin()` throws `EntryPointNotFoundException`, so a session binds a plug-in or no owner
- `RhinoApp.Version` ends in a revision of its own, below a Windows build of one day
- `doc.Export` to `.stp`, `.fbx`, `.pdf`, and `.svg` returns true and writes a 3dm file, and `Mesh.QuadRemesh` returns null
- `ViewCapture.CaptureToBitmap` returns a blank or null image, and `ViewCapture.CaptureToSvg` aborts the process
- Grasshopper 2 objects reaching `Grasshopper2.Eto.Drawing.StandardFonts` throw `TypeInitializationException`
- Attribute arguments of a type Linux lacks (an AppKit or Metal enum in `InlineData`) fail their whole class, so such rows sit in a member

### [02.3]-[PROFILE]

Rhino writes settings, logs, templates, and plug-in registration under its profile, so macOS runs use a scratch home:
- Scratch homes hold `RegInfo.json`, `License Manager`, and `keypairs` of the licensed profile, with `Library/Application Support` created first
- Before changing `HOME`, pass the original home in `HOST_USER_HOME` and the licensed profile’s Application Support folder in `HOST_APPLICATION_SUPPORT`
- Set `HOME` and `CFFIXED_USER_HOME` for both managed and native code before creating `RhinoCore`
- Keep the scratch profile through the runner's completion, then dispose it before terminating the host process
- `cfprefsd` reads the account's real home, so `background.m` redirects Rhino's preference domains to the scratch profile
- `background.m` prohibits activation and keeps document windows transparent and behind every window, with their display pipelines running
- Modal prompts are refused and fail the test they appear in, while a license refresh runs its progress session with no window
- Test hosts wait for `LicenseStateChanged` to report `CallingRhinoCommonAllowed` before licensed operations
- Tests launching desktop Rhino run it under `sandbox-exec` denying `cfprefsd` and owner home writes, as LaunchServices writes the real domain
- Desktop launches drop inherited `XDG_*_HOME` variables, as NuGet inside Rhino caches under `XDG_DATA_HOME` ahead of the scratch home

### [02.4]-[MSBUILD]

Rhino SDK packages compile without an installed Rhino. In `Directory.Build.props`, set the minimum SDK version and first excluded version for the host and its package references.

```xml
<PropertyGroup Label="Rhino SDK">
    <RhinoSdkLine>[$(MinimumRhinoSdk), $(NextRhinoSdk))</RhinoSdkLine>
</PropertyGroup>
```

`Directory.Packages.props` versions each SDK package by one property, and the template names packages without versions:

```xml
<PackageVersion Include="Grasshopper2" Version="$(RhinoSdkLine)" />
<PackageVersion Include="RhinoCommon"  Version="$(RhinoSdkLine)" />
```

Copy the [template folder](templates/) to `Tests/`, including [Directory.Build.props](templates/Directory.Build.props) to select `Interface` before SDK evaluation. The project derives the required host build and major version from the lower bound of `RhinoSdkLine`.

Template project and its `testconfig.json` hold every other setting:

| [INDEX] | [SETTING]                                       | [VALUE]                          | [EFFECT]                                            |
| :-----: | :---------------------------------------------- | :------------------------------- | :-------------------------------------------------- |
|  [01]   | `RhinoCommon`, `Grasshopper2`, `System.Drawing.Common` | Compile references only          | Rhino supplies the assemblies at run time          |
|  [02]   | `RhinoSdkLine` lower bound                      | `RhinoSdkBuild`, `RhinoSdkMajor` | Oldest Rhino accepted, app it resolves              |
|  [03]   | `TargetFrameworks`, `EnableWindowsTargeting`    | `net10.0;net10.0-windows`        | Rhino 9's runtime, both built on every OS           |
|  [04]   | `IsTestProject`, `IsTestingPlatformApplication` | `false` off framework's OS       | `net10.0` tests on macOS, `-windows` on Windows     |
|  [05]   | `XunitAutoGeneratedEntryPoint`                  | `false`                          | Host's own `Main`                                   |
|  [06]   | `Configurations`, `RhinoMode` option            | `Interface;Headless;Debug`       | `guard-malloc` on macOS, `Debug` in `Interface`     |
|  [07]   | `Optimize`                                      | `true`                           | In `Interface` and `Headless` alone                 |
|  [08]   | `Microsoft.WindowsDesktop.App.Ref`              | `ExcludeAssets="all"`            | `System.Windows.Forms` RhinoCommon names            |
|  [09]   | `RuntimeEnvironmentVariable`                    | `DYLD_INSERT_LIBRARIES`          | Background and `libgmalloc` libraries               |
|  [10]   | `commandLineOptions` of `testconfig.json`       | TRX, hang dump, crash dump       | Skips, warnings, and empty modules fail the run     |
|  [11]   | `RunCommand`, `RunArguments`                    | `exec <dll>`                     | Tests run on the runtime Rhino uses                 |

- `Microsoft.VisualStudio.Threading.Only` provides the joinable task context for xUnit and the main thread. Match `Microsoft.Testing.Extensions.TrxReport` to the crash and hang dump extensions in the package catalog
- Target `FilterRhinoRuntimeAssets` drops copy-local assemblies an installed Rhino includes, and SDK-only builds succeed without Rhino
- Names the shared framework also holds keep their copy, as the host loads the framework assembly unless the app carries a higher version
- Target `MirrorRhinoRuntimeOptions` copies `configProperties` of Rhino's `dotnetstart.<major>.runtimeconfig.json` into the test runtime configuration
- Target `ResolveRhinoApplication` runs before `ComputeRunArguments` and fails on a missing Rhino or a stale copy of its assemblies
- Copy `background.m`, `modal_window_ordering.h` and `compile_flags.txt` beside `Rhino.Examples.Tests.csproj`. On macOS, `BuildBackground` rebuilds the library when any of them changes
- With NuGet lock files enabled, both target frameworks share the project lock file

### [02.5]-[SHARED_HARNESS]

In workspaces with a `RhinoHost` harness, run suites locally through Nx.

- Enter the development shell once before the first restore. It links the daily SDK packages at `.cache/nuget-local`, which every later restore reads
- Run portable suites with `nx test <project>` and hosted suites with `nx test-host <project>`
- For windowless in-process runs, use `nx test-host <project> -c headless`
- Put suites in a folder named `rhino`, which selects the harness and its entry point. An empty `<TestHost />` leaves a suite without a host
- `BeforeMicrosoftNETSdkTargets` loads the harness after the project body and before the SDK's targets, so the harness reads what the project states
- State `SupportedPlatforms` in folder props when plug-ins run on one OS. Other suites build both in-process frameworks into one lock
- Mac and Linux builds run the plain framework and Windows builds the Windows framework
- Matching builds on macOS and Windows select a `RuntimeIdentifier`, and Linux builds keep none, so the lock holds no Linux target
- Suites on Linux run `Headless` on the shell's .NET under `DOTNET_ROOT`, without plug-in references, benchmarks, or inserted libraries
- `Interface` runs on macOS and Windows alone, through `NxPlatforms`
- Tests Rhino on Linux cannot run take `[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]`, which runs there filter out
- One `runtimes/win-*` directory beside Rhino's core DLL selects its architecture, `win-x64` on Arm64 Windows included
- Other frameworks still compile. `CopyLocalLockFileAssemblies=false` skips package and native files, `FilterRhinoReferenceCopies` every other copy
- `Interface`, `Headless` and `guard-malloc` share one library build through `SetConfiguration="Configuration=Release"` on project references
- On the matching framework, `ResolveRhinoSuppliedFiles` lists assemblies Rhino supplies and both filters drop their copies
- `MirrorRhinoRuntimeOptions` imports Rhino's runtime settings from the installed application
- Give each inserted library, including the background library, a `NativeLibrary` item with `Inserted="true"`. Its native project builds it
- Set `OutputItemType="RhinoPlugIn"` on the plug-in project reference. The suite compiles against its body DLL and receives the shell path through the `RhinoPlugIn` runtime option
- Reference the package `Grasshopper2` in suites of components, and the harness loads Grasshopper 2 before their first case
- Set `RhinoInProcess=false` for installed-app drivers. They share app discovery and profile seeding and start desktop Rhino themselves
- Name a suite `<Assembly>.Pure.Tests`, or set `RhinoRuntimeAssetsOnly=true`, to read Rhino assemblies without starting Rhino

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

- Tests without a view open `RhinoDoc.CreateHeadless(null)` or `RhinoDoc.OpenHeadless(<file>)` inside `using`, named by reference
- Tests needing a view or the active document run in `Interface` mode on a viewed document the host opens and closes (`RhinoProcess.Viewed`)
- Document, plug-in and command work runs on Rhino’s main thread. Assert live state in the posted callback or return immutable observations to the test thread
- Worker threads use thread-safe geometry operations on private inputs, and a call needs the main thread where its SDK documentation or source says so
- Reading `RhinoDoc.ActiveDoc` needs no main thread, and a non-straight loft takes the active document's tolerance, or 0.01 with none
- `BeginUndoRecord` and `EndUndoRecord` group a change, `GetUndoRecords` proves grouping, and `Undo` proves reversal
- `ObjectCount(new ObjectEnumeratorSettings())` counts active objects, `Objects.Count` includes objects an undo removed
- `Audit` after each mutation sequence catches table defects no single object reports
- Files round trip through `Write3dmFile` with `SuppressDialogBoxes` and `File3dm.Read`, into a temporary folder the test deletes
- Failed tests attach their document, written as `.3dm`, to the test result through `TestContext.Current.AddAttachment`

### [03.4]-[ISOLATION]

- Tests run serially: command window, active document, plug-in registry, and exception reports are process-wide
- Load a plug-in once for the tests that use it. The Grasshopper 2 example awaits a shared `AsyncLazyInitializer`
- Test data (`.3dm`, `.ghz`) sits beside the tests with `CopyToOutputDirectory` and loads from `AppContext.BaseDirectory`
- Properties sample on one thread (`CsCheck_Threads` `1` as a `RuntimeEnvironmentVariable`)
- Property failures rerun from the printed seed, and the shrunk input names the owner: a code defect gets a pinned `[Fact]` and its fix
- Shrunk inputs a generator, fixture, or expected value got wrong get fixed in the test, with no `[Fact]` pinned
- Properties that mutate a document create a headless document per sample, as a shared one keeps state into later samples and shrinks
- Tests requiring views, commands, or document events take `[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]`, which `Headless` filters out
- Hang dumps and job timeouts contain a stuck process, and a test passes on an event or value its subject completes
- Test timeouts abandon an await while its work keeps running, holding Rhino's main thread for every later test

### [03.5]-[GROUPING]

- One test class per unit under test, sections per contract (geometry, document, outputs) under `// --- [GROUP]` dividers
- Test names state the contract (`ExtrusionsShareOneUndoRecordAndSurviveSave`)
- Rhino-bound and Rhino-free tests sit in separate projects, the Rhino-bound project behind the install gate
