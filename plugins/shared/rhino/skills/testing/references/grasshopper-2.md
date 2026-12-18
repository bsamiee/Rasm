# [GRASSHOPPER_2]

Use `rhino:host` for Grasshopper 2 component, archive and solution contracts.

## [01]-[DOCUMENT_TESTS]

### [01.1]-[DOCUMENTS]

| [INDEX] | [MEMBER]                                                | [RESULT]                                                |
| :-----: | :------------------------------------------------------ | :------------------------------------------------------ |
|  [01]   | `Document.NewInertDocument()`                           | Document with no display, the form for tests            |
|  [02]   | `Document.NewInactiveDocument()`, `NewActiveDocument()` | Documents an editor shows                               |
|  [03]   | `Differences(Document a, Document b)`                   | `Count`, `All`, `Some(DiffType)` per object, wire, data |

- Use `.ghz` fixtures with explicit plug-in requirements so a missing component fails before the solve
- Set `trackFiles: false` when a fixture must leave recent-file history alone
- Keep `GrasshopperIO.IO.WriteNodeToByteArray` for binary nodes read by `ReadNodeFromByteArray`
- `Differences` of a document and its reopened save holds no `Object`, `Data`, or `Wire` entry when components store their state

### [01.2]-[COMPONENTS]

- Construct the plug-in's component and add it through `document.Objects.Add(component)`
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

- Start the inert document in `SolutionMode.Headless` and await the task without blocking the host dispatcher
- Exercise a superseded or canceled solve after a successful solve when the consumer reads retained output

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

## [02]-[FIXTURES]

- Fixture files hold their scenario: inputs on named sliders or panels, assert components, and an outcome in the file name (`test_<case>_error.ghz`)
- Use sparse or reordered branch paths when the code maps logical items across trees. Include a null slot when it affects mapping
- Use successive model documents when a solve depends on units, tolerances or a model binding
- Inspect inner component diagnostics for a cluster fixture even when the outer output tree has values
- Use a viewed fixture when the behavior needs drawing, pointer delivery or a presentation from a particular viewport
