# [GRASSHOPPER]

Rhino 9 includes Grasshopper 1 (`Grasshopper.dll`, `GH_IO.dll`) and Grasshopper 2 (`Grasshopper2.dll`, `GrasshopperIO.dll`) as plug-ins. NuGet package `Grasshopper2` also holds `GrasshopperIO`.

## [01]-[GRASSHOPPER_2]

### [01.1]-[DOCUMENTS]

| [INDEX] | [MEMBER]                                                              | [RESULT]                                                |
| :-----: | :-------------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `Document.NewInertDocument()`                                         | Document with no display, the form for tests            |
|  [02]   | `Document.NewInactiveDocument()`, `NewActiveDocument()`               | Documents an editor shows                               |
|  [03]   | `new DocumentIO(null, false, false, false, false).Open(<path>)`       | `.ghz` read into `DocumentIO.Document`                  |
|  [04]   | `new DocumentIO(<document>, false, false, false, false).Save(<path>)` | `.ghz` written                                          |
|  [05]   | `Differences(Document a, Document b)`                                 | `Count`, `All`, `Some(DiffType)` per object, wire, data |

- `DocumentIO` defaults `trackFiles`, `reportErrors`, and `resolvePlugins` to `true`, and `resolvePlugins` opens a modal dialog for a missing plug-in
- Grasshopper 2 fixtures are `.ghz` files, as `.gh` and `.ghx` open through a migration dialog
- `Differences` of a document and its reopened save holds no `Object`, `Data`, or `Wire` entry when components store their state

### [01.2]-[COMPONENTS]

- Construct the plug-in's own component type (`new SlabVolumeComponent()`) and `document.Objects.Add(component)`
- Components of other plug-ins come from `ObjectProxies.FindById(<ioId>).Emit()` after `PluginServer.LoadAllScopedPlugins()`
- `document.Objects.FindComponent(<instanceId>)`, `FindParameter`, and `ActiveObjects` locate objects of an opened fixture
- `Connections.Connect(<source>, <target>)` connects an output parameter to an input parameter
- `PlugIn.LoadPlugIn(PlugIn.IdFromName(nameof(Grasshopper2)))` loads Grasshopper 2 before its first document
- `LoadAllScopedPlugins()` returns `(int loaded, int failed)`, and fixtures assert `failed` is zero

### [01.3]-[INPUTS]

`IParameter.PersistentDataWeak` takes a tree for every parameter class, generic (`NumberParameter : Parameter<double>`) or not (`CurveParameter : Parameter`):

```csharp
component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([outline]);
```

- `Garden.TreeFromArrays` builds one branch per array, `TreeFromPears` adds metadata to items, `TreeFromList(<path>, <items>)` fills one path
- `Requirement.MustExist` inputs stop `Process` from running when empty, and the component's messages prove that case

### [01.4]-[SOLUTIONS]

- `Solution.Start(<CancellationTokenSource>, SolutionMode.Headless)` starts on Rhino's main thread, and the test thread awaits its `Task<Solution>`
- `Solution.Phase` ends `Completed`, `Cancelled`, or `Faulted`, and a new solution cancels the one running
- Components run `Process` on worker threads in parallel by default (`ThreadingState.MultiThreaded`), so shared state fails under load alone

### [01.5]-[RESULTS]

Every document object exposes `State` (`ObjectSolutionState`) after a solution:

| [INDEX] | [MEMBER]               | [HOLDS]                                                            |
| :-----: | :--------------------- | :----------------------------------------------------------------- |
|  [01]   | `State.Phase`          | `Expired`, `Computing`, `Completed`, `Cancelled`, `Faulted`        |
|  [02]   | `State.Data.Tree()`    | `ITree` of a parameter, with `Paths`, `ItemCount`, `NonNullItems`  |
|  [03]   | `State.Data.Messages`  | `Errors`, `Warnings`, `Remarks`, `ErrorCount`, `WorstMessageLevel` |
|  [04]   | `State.FaultException` | Exception that faulted the object                                  |

- Outputs read from `component.Parameters.Output(<index>).State.Data.Tree()`, messages from `component.State.Data.Messages`
- `TryConvert<T>` turns a null item into `default(T)`, so assertions on values read `NonNullItems`
- `IDataAccess.AddError`, `AddWarning`, `AddRemark`, and the `Verify*` and `Rectify*` members add messages with `Text` and `Level`
- `.ghz` fixtures assert through `AssertParameter` objects of `G2ScriptComponents.rhp`: every item `true`, and no object above `MessageLevel.Remark`

## [02]-[GRASSHOPPER_1]

### [02.1]-[LOADING]

- `PlugIn.LoadPlugIn(PlugIn.IdFromName(nameof(Grasshopper)))` loads Grasshopper 1
- `RunHeadless()` of the `GH_RhinoScriptInterface` that `RhinoApp.GetPlugInObject(nameof(Grasshopper))` returns starts it with no window
- `.gha` files of the plug-in under test load through Rhino.Testing `RhinoSetupFixture.LoadGHA`, which calls the private `GH_ComponentServer.LoadGHA`
- Installed `.gha` libraries load with Grasshopper, and a clean component set replaces `Instances.ComponentServer` before parsing chosen assemblies
- Grasshopper 1 solves on Rhino's main thread, and a worker expires a solution through `RhinoApp.InvokeOnUiThread`

### [02.2]-[SOLVING]

One component without a document:
- Build each input parameter (`Param_Number`), call `CreateAttributes()`, and append values to `PersistentData`
- `component.Params.Input[<i>].AddSource(<param>)` connects each one
- `component.ExpireSolution(true)`, then `component.Params.Output[<i>].CollectData()` and read `VolatileData`

Components in a document:
- `new GH_Document { Enabled = true }`, `AddObject(<object>, false)`, then `AddSource` per connection
- `document.NewSolution(true, GH_SolutionMode.Silent)` solves synchronously without a progress window
- `GH_ActiveObject.RuntimeMessages(GH_RuntimeMessageLevel.Error)` lists errors of each object in `document.ActiveObjects()`
- `VolatileData.AllData(true)` lists items, `GH_Structure.TopologyDescription` and `DataDescription` state tree shape for one assertion

Components as functions:
- `Rhino.NodeInCode.Components.FindComponent(<name>)` gives a function, `Evaluate` returns outputs and messages, `Invoke` throws on the first warning

### [02.3]-[FILES]

- `GH_DocumentIO io = new(); io.Open(<path>)` then `io.Document`, with `Enabled = true` before `NewSolution`
- `GH_NumberSlider.TrySetSliderValue` sets a slider found by `NickName`, then `CollectData` and `ComputeData` on its targets
- Rhino.Testing `TestGrasshopper` passes when Context Bake, Context Print, and Assert components hold at least one `GH_Boolean`, each `true`
- `RunGrasshopper` solves a `.gh` file and returns a `GHReport` of component messages
- Round trip through `GH_DocumentIO.SaveQuiet(<path>)` and a reopen, or `GH_Archive.AppendObject` and `ExtractObject`, proves component serialization

## [03]-[FIXTURES]

- Fixture files hold their scenario: inputs on named sliders or panels, assert components, and an outcome in the file name (`test_<case>_error.ghz`)
- One fixture per behavior, small enough that a diff of `Differences` or an `.ghx` text diff names the change
- Components that solve need an installed Rhino, and Rhino-free tests cover types outside RhinoCommon
