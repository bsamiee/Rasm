# [RHINO]

C# that runs inside Rhino: plug-ins, commands, document edits, and Grasshopper 2 components.

Use [functional C#](../functional/CSharp.md) for the form code takes, [DotNet](../DotNet.md) for plug-in project files, `rhino:host` for members answering otherwise than their documentation, and `rhino:testing` for suites. `TRH` findings link the rule page stating the host fact and its rebuild.

## [01]-[DECLARATIONS]

Plug-ins declare what they offer as definition records, and libraries call the host:
- One `internal` type implements `IDefined<PlugInDefinition>`, its static `Definition` listing commands, views, and effects run at load
- Shell generator writes the `PlugIn` and loader types Rhino discovers, so no code subclasses `PlugIn`, `Command`, or `Component`
- Command bodies receive the document and run mode and return one `IO<Unit>`, which the library runs, reports, and turns into a `Result`
- Command names state what a person does, in the form Rhino names its own, and `Presentation` holds caption, help, and icon
- Properties of a state are stated once and serve prompt options, scripted values, panels, and widgets
- Panels are `public` with a constructor Rhino can call, as Rhino constructs them by reflection
- Libraries hold behavior any plug-in could use, and products hold presentation, defaults, and choice of implementations

```csharp
internal abstract class SurveyPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() { Commands = [Stations.Command] };
}
internal static class Stations {
    private static readonly Prompt<Seq<ObjRef>, Seq<Guid>> s_picked = Prompt.Of("Select curves", new ObjectRequest(ObjectType.Curve),
        static picks => IO.pure(picks.Map(static pick => pick.ObjectId).Strict()));
    public static CommandDefinition Command { get; } = new("MarkStations", new CommandInput.Document(static run =>
        from ids in s_picked.Ask(run.Document)
        from units in DocumentUnits.Read(run.Document)
        from points in ids.MapM(id => Placed(run.Document, id, Quantities.As(UnitsNet.Length.FromMeters(5d), units.Length)))
        from _ in run.Commit("Mark stations", ObjectEdits.Add(run.Document, points.Flatten().Map(static at => new GeometryPair(new Rhino.Geometry.Point(at), None))))
        select unit));
    private static IO<Seq<Point3d>> Placed(RhinoDoc doc, Guid id, double spacing)
        => from held in Calls.Of(() => doc.Objects.FindId(id)?.Geometry as Curve).OnMainThread
           from parameters in Calls.Of(() => held.DivideByLength(spacing, includeEnds: true)).OnMainThread
           select toSeq(parameters).Map(held.PointAt).Strict();
}
```

## [02]-[HOST_CALLS]

Each host call converts its answer where it is made, so code past the call holds typed results alone:

| [INDEX] | [HOST_ANSWER]                                     | [CONVERSION]                                                 |
| :-----: | :------------------------------------------------ | :----------------------------------------------------------- |
|  [01]   | `null` on failure                                 | `Calls.Of`, failing with the text of the Rhino call          |
|  [02]   | `null` as a normal answer                         | `Calls.Maybe`, an `Option`                                   |
|  [03]   | `false` on failure                                | `Calls.Accepted`, with its `out` value where it has one      |
|  [04]   | Array that can be `null`, short, or hold `null`   | `Calls.Many` with the least count accepted                   |
|  [05]   | Unset value (`-1`, `Guid.Empty`, `Point3d.Unset`) | `Conversions.Present`, and `Conversions.Unset` on the way in |
|  [06]   | Expected refusal                                  | `RhinoReason` with the subject refused                       |

- `.OnMainThread` runs an effect on Rhino's main thread, and every read or write of a document, view, table, or Eto control takes it
- Pure geometry on values the caller owns can run on any thread
- Effects waiting on work queued to the main thread never block it. Compose the wait into the effect
- Native calls bind through generated headers, and a status or pointer becomes a result in the same statement

## [03]-[DOCUMENTS]

- Documents arrive with the run, event, or argument, and `DocumentSource.Use` opens any other. It closes what it created or read headless
- Edits of one operation run inside one commit named for what the person did, which is one undo record
- Commits join a record already open, and a failed edit undoes the record it opened. Documents with undo recording off record nothing
- Geometry read from an object belongs to the document. Edit a duplicate, and replace the object with it
- Objects are addressed by id and table rows by reference, as an index changes with the table and means nothing in another document
- Units and tolerances are read from the document per operation
- Lengths a person states are `UnitsNet.Length`, and kernels take `double` in document units
- Values kept with a document sit in typed user data or a document slot, and settings of a person in preferences
- Per-document state ends with its document, so no static table holds a `RhinoDoc`

## [04]-[EVENTS]

- Events are values: `DocumentEvents.<Event>.In(doc).Within(react)` subscribes for the current scope and unsubscribes at its end
- `+` joins events, `Signal()` drops their arguments, and `PerTurn()` runs one reaction for every event of a main-loop turn
- Handlers read what changed and queue work, as an edit inside a table event can re-enter the operation that raised it
- `In(doc)` hears its document headless or not. Events of every document leave headless ones out unless `WithHeadless()` asks for them
- `doc.Follow(body)` ends what it opened when the document closes or the scope ends, whichever comes first
- `doc.WhileOpen(work)` stops long work whose document closes and fails with that document, so no late result reaches another one
- Conduits, widgets, and watchers a plug-in starts at load end with its session, and those a document starts end with that document

## [05]-[GEOMETRY]

- Operations are records holding their settings, run over a subject under tolerances, fidelity, progress, and cancellation
- Commands, components, and stored values run the same operation record, so its settings have one declaration
- Results own the geometry they hold and dispose it. Acquire them in a scope, and transfer the pieces a caller keeps
- Warnings, refused items, and source indices come back beside the geometry in the result
- Tolerances of the document reach every host call that takes one, and no constant stands in for them
- Closed forms (`Line`, `Arc`, `Sphere`) stay values until a host call needs a `Curve` or `Brep`

## [06]-[GRASSHOPPER]

Components are functions, and their parameters and result become ports:
- `IDefined<ObjectDefinition>` types hold a `ComponentDefinition` of one fixed id and one static function. Ids never change, as files store them
- Parameter types decide access: `T` reads an item, `Seq<T>` or `Twig<T>` a branch, `Tree<T>` a tree, and `Option<T>` a value that can be missing
- Records spread into one port per property, and tuples name their output ports
- Solves supply `Tolerances`, `LengthUnit`, `CultureInfo`, `CancellationToken`, and `IProgress<double>` parameters, which take no input port
- Functions return `T`, `Fin<T>`, or `IO<T>`, and `Reported<T>` adds remarks and warnings to a value
- Functions stay pure, as a solve reruns after every upstream change. Bakes and document edits are actions a person starts
- Geometry on an input belongs to the component upstream. Duplicate it before an edit
- Solver already runs items in parallel, so a function starts no parallel loop of its own, and long loops read their `CancellationToken`

```csharp
internal abstract class Inset : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6f1c2a54, 0x8d3e, 0x4b7a, 0x9c, 0x51, 0x2e, 0x7f, 0x30, 0x84, 0xd6, 0x1b),
        static Fin<double> (double length, double inset, Tolerances tolerances)
            => Fault.Unless(length - 2d * inset > tolerances.Absolute, RhinoReason.OutOfRange, inset).Map(_ => length - 2d * inset));
}
```

## [07]-[PLATFORMS]

- Libraries compile against SDK packages on every OS and run in Rhino on macOS and Windows, and headless on Linux
- `OperatingSystem.IsMacOS()` guards AppKit and Metal calls in the body making them, as platform analysis reads no guard through a lambda
- Code run outside Rhino tests `HostUtils.RunningInRhino` before a member that enters native code
- Decisions worth a test sit in functions taking values, so a suite runs them without a host

## [08]-[SMELLS]

| [INDEX] | [SMELL]                                                      | [REBUILD]                                   |
| :-----: | :----------------------------------------------------------- | :------------------------------------------ |
|  [01]   | Class deriving from `PlugIn`, `Command`, or `Component`      | Definition record                           |
|  [02]   | `RhinoApp.RunScript` for an operation the SDK has            | SDK member, or the operation of the library |
|  [03]   | `RhinoDoc.ActiveDoc`                                         | Document of the run or event                |
|  [04]   | Undo record opened and closed by hand                        | Commit                                      |
|  [05]   | `0.001` or `1e-6` as a tolerance                             | Tolerance of the document                   |
|  [06]   | Handler added in a constructor and removed in `Dispose`      | Event value under `Within`                  |
|  [07]   | Command reading geometry, computing, and writing in one body | Pure function between a read and a commit   |
|  [08]   | Component and command each holding the same settings         | One operation record both run               |
