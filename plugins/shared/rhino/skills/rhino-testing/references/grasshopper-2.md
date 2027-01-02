# [GRASSHOPPER_2]

NuGet package `Grasshopper2` supplies references for `Grasshopper2.dll` and `GrasshopperIO.dll`, and the running Rhino host supplies both implementations.

## [01]-[DOCUMENT_TESTS]

### [01.1]-[DOCUMENTS]

| [INDEX] | [MEMBER]                                                              | [RESULT]                                                |
| :-----: | :-------------------------------------------------------------------- | :------------------------------------------------------ |
|  [01]   | `Document.NewInertDocument()`                                         | Document with no display, the form for tests            |
|  [02]   | `Document.NewInactiveDocument()`, `NewActiveDocument()`               | Documents an editor shows                               |
|  [03]   | `new DocumentIO(null, false, false, false, false).Open(<path>)`       | `.ghz` read into `DocumentIO.Document`                  |
|  [04]   | `new DocumentIO(<document>, false, false, false, false).Save(<path>)` | `.ghz` written                                          |
|  [05]   | `Differences(Document a, Document b)`                                 | `Count`, `All`, `Some(DiffType)` per object, wire, data |

- `DocumentIO` defaults `trackFiles`, `reportErrors`, and `resolvePlugins` to `true`, and `resolvePlugins` opens a modal dialog for a missing plug-in
- Use `.ghz` fixtures with explicit plug-in requirements so a missing component fails before the solve
- Write `.ghz` archives with `DocumentIO.Save` and reopen with `DocumentIO.Open`
- Keep `GrasshopperIO.IO.WriteNodeToByteArray` for binary nodes read by `ReadNodeFromByteArray`
- `Differences` of a document and its reopened save holds no `Object`, `Data`, or `Wire` entry when components store their state

### [01.2]-[COMPONENTS]

- Construct a component and add it with `document.Objects.Add(component)`. The [prism example](../templates/GrasshopperTests.cs) defines its own `PrismVolume` and adds it to an inert document.
- Components of other plug-ins come from `ObjectProxies.FindById(<ioId>).Emit()` after `PluginServer.LoadAllScopedPlugins()`
- `document.Objects.FindComponent(<instanceId>)`, `FindParameter`, and `ActiveObjects` locate objects of an opened fixture
- `Connections.Connect(<source>, <target>)` connects an output parameter to an input parameter
- `PlugIn.LoadPlugIn(Grasshopper2.Folders.GrasshopperPluginId)` loads Grasshopper 2 before its first document
- `LoadAllScopedPlugins()` returns `(int loaded, int failed)`, and fixtures assert `failed` is zero

### [01.3]-[INPUTS]

`CurveParameter` accepts several kinds of curves and stores them in a `Tree<object>`. `NumberParameter` stores a `Tree<double>`. Supply each input in its own tree.

```csharp
component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList<object>([outline]);
component.Parameters.Input(1).PersistentDataWeak = Garden.TreeFromList([height]);
```

- `IDataAccess.GetCurve` pairs an input with its curve assistant. `ToRhinoCurve()` can return the input itself. Dispose only a conversion that owns a new curve.
- `Garden.TreeFromArrays` builds one branch per array, `TreeFromPears` adds metadata to items, `TreeFromList(<path>, <items>)` fills one path
- `Requirement.MustExist` inputs stop `Process` from running when empty, and the component's messages prove that case

### [01.4]-[SOLUTIONS]

- `Solution.Start(<CancellationTokenSource>, SolutionMode.Headless)` starts on Rhino's main thread, and the test thread awaits its `Task<Solution>`
- `Solution.Phase` ends `Completed`, `Cancelled`, or `Faulted`, and a new solution cancels the one running
- Components run `Process` on worker threads in parallel by default (`ThreadingState.MultiThreaded`), so shared state fails under load alone
- `State.Data` keeps the last successful output through a later cancelled or faulted solve, so a cancelled solve after a success tests retained output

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

## [02]-[NAMED_INPUTS]

Evaluate a saved graph with a duplicate inside a `Cluster` on a fresh inert document. Set `RelayMessages` and call `EnsureMaps` before binding inputs.

- Pair each inner `Listen` and `Shout` with its outer parameter by index, gaps in both maps preserved
- Use exact `UserName` values as keys and reject duplicates
- Supply `ITree` values through the outer parameter's `PersistentDataWeak`. Check unknown inputs before mutating the document
- Read the output parameter state only after the solution ends. Distinguish no mapped output, no tree, an empty branch and a null item
- Exercise cancellation during a solve and release both documents on failure
- Keep a fixture with reordered branches, which fails output code reading a branch index as part identity

## [03]-[FIXTURES]

- Fixture files hold their scenario: inputs on named sliders or panels, assert components, and an outcome in the file name (`test_<case>_error.ghz`)
- Keep each fixture small enough for `Differences` to identify the changed object, wire or data
- Components that solve need an installed Rhino, and Rhino-free tests cover types outside RhinoCommon
