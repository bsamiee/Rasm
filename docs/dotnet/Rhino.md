# [RHINO]

C# that runs inside Rhino: plug-ins, commands, document edits, and Grasshopper 2 components.

Use [functional C#](../functional/CSharp.md) for the form code takes, [DotNet](../DotNet.md) for plug-in project files, `rhino:rhino-host` for members answering otherwise than their documentation, and `rhino:rhino-testing` for suites. `TRH` findings link the rule page stating the host fact and its rebuild.

## [01]-[DECLARATIONS]

Plug-ins declare what they offer as definition records, and libraries call the host:
- One `internal` type implements `IDefined<PlugInDefinition>`, its static `Definition` listing commands, views, and effects run at load
- The package compiles the host entry class from source. Put commands, views and registrations on the definition. Rhino registers commands during load
- Command bodies receive the document and run mode and return one `IO<Unit>`, which the library runs, reports, and turns into a `Result`
- Command names state what a person does, in the form Rhino names its own, and `Presentation` holds caption, help, and icon
- Properties of a state are stated once and serve prompt options, macros, panels, options pages, menus, and widgets
- Captions are translated once, in `messages/<language>.json`, for prompts, panels, menus, and toolbars
- Panels are `PanelDefinition` records, and the library makes the class Rhino constructs for each document
- `[Guid]` of a panel's state type never changes, as Rhino keeps its place under it and the library its layout
- Libraries hold behavior any plug-in could use, and products hold presentation, defaults, and choice of implementations

```csharp
internal abstract class SurveyPlugIn : IDefined<PlugInDefinition> {
    public static PlugInDefinition Definition { get; } = new() { Commands = [Stations.Command] };
}
internal static class Stations {
    private static readonly Prompt<Seq<Guid>> s_picked = Prompt.Of("Select curves", new ObjectRequest(ObjectType.Curve),
        static picks => IO.pure(picks.Map(static pick => pick.ObjectId).Strict()));
    public static CommandDefinition Command { get; } = new("MarkStations", static run =>
        from ids in run.Ask(s_picked)
        from units in DocumentUnits.Read(run.Document)
        from points in ids.MapM(id => Placed(run.Document, id, Quantities.As(UnitsNet.Length.FromMeters(5d), units.Length)))
        from _ in run.Commit("Mark stations", ObjectEdits.Add(run.Document, points.Flatten().Map(static at => new GeometryPair(new Rhino.Geometry.Point(at), None))))
        select unit);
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
- `Scopes.Acquired` disposes what an effect made once its scope ends, and `Scopes.Transfer` hands it to the caller on success
- Native calls bind through generated headers, and a status or pointer becomes a result in the same statement

## [03]-[DOCUMENTS]

- Documents arrive with the run, event, or argument, and `DocumentSource.Use` opens any other, closing a headless one after its body
- Windows it opens stay open. `Close` ends one with the scope on macOS alone, and refuses a file already open
- Files are read before Rhino opens them, off the main thread, so a newer or damaged one fails with its path and reason. `AllowDamage` opens what is left
- `DocumentFiles.Convert` works through many files while a person goes on in Rhino. `stop` ends it after the model at hand, with the result of each
- Edits of one operation run inside one commit named for what the person did, which is one undo record
- `run.Commit` serves a command, and `Commits.Commit(doc, name, edit)` a panel, widget, or event
- Commits join a record already open, and library edits are commits, so a commit around them gives one step
- Failed edits put back every object they changed, also inside another record or with undo recording off, which records nothing
- Compute before the commit, so a refused input or a failed solve reaches no write
- Values Rhino has no undo for (page order, state behind a panel) go through `UndoRecords.Write`, which writes the old one back
- Geometry read from an object belongs to the document. Edit a duplicate, and replace the object with it
- Objects are addressed by id and table rows by reference, as an index changes with the table and means nothing in another document
- Units and tolerances are read from the document per operation
- Lengths a person states are `UnitsNet.Length`, and kernels take `double` in document units
- Values kept with a document sit in typed user data or a document slot, and settings of a person in preferences
- Per-document state ends with its document, so no static table holds a `RhinoDoc`

## [04]-[EVENTS]

- Events are values: `DocumentEvents.<Event>.In(doc).Within(react)` subscribes for the current scope and unsubscribes at its end
- `+` joins events. `Signal()` drops their arguments and keeps each occurrence. `Signal(perTurn: true)` gives one notification per main-loop turn
- `PerTurn()` collects the arguments of a turn in order. `PerTurn(seed, add)` folds them into one result as they arrive
- Handlers read what changed and queue work (`Delivery.Posted`), as an edit inside a table event can re-enter the operation that raised it
- State read from a document also follows its undo event, as undo changes it with no edit of yours
- `Within(react, Delivery.Latest)` suits work that takes time. It runs off the main thread, once for the events of a turn, and a newer event ends the older run
- `first | second` hears the second event where Rhino cannot raise the first. `| HostEvent.Empty<T>()` keeps silent there, as on Windows for most events of a render
- `In(doc)` hears its document headless or not, and events of every document take headless ones in through `WithHeadless()`. Rhino raises events of tables and attributes for documents in a window alone
- `doc.Follow(body)` ends what it opened when the document closes or the scope ends, whichever comes first
- `doc.WhileOpen(work)` stops long work whose document closes and fails with that document, so no late result reaches another one
- Conduits, widgets, and watchers a plug-in starts at load end with its session, and those a document starts end with that document

## [05]-[PREVIEWS]

Previews show a change before a person accepts it and leave the document as it was:
- Draw over the view through a conduit, or change how an object is drawn. Added objects, layers, and attributes reach undo and saved files
- Hold one requested value per document. A new value replaces the drawing, none clears it, and an equal one redraws nothing
- Open the preview in the scope of its panel, command, or drag, so a cancel, a failure, and a closing document all clear it
- Clear it once a drawn object is replaced or deleted, and draw again on a changed attribute, layer, or unit
- Run slow work off the main thread, coarse first, and show a result only while its request is still the current one
- Previews that must write to the document take `DocumentHold`, which pauses undo recording and restores values and the modified flag
- Accepting runs the previewed operation in one commit

## [06]-[GEOMETRY]

- Operations are records holding their settings, run over a subject under tolerances, fidelity, progress, and cancellation
- Commands, components, and stored values run the same operation record, so its settings have one declaration
- Results own the geometry they hold and dispose it. Acquire them in a scope, and transfer the pieces a caller keeps
- Warnings, refused items, and source indices come back beside the geometry in the result
- Tolerances of the document reach every host call that takes one, and no constant stands in for them
- Closed forms (`Line`, `Arc`, `Sphere`) stay values until a host call needs a `Curve` or `Brep`

## [07]-[GRASSHOPPER]

Components are functions, and their parameters and result become ports:
- `IDefined<ObjectDefinition>` types hold a `ComponentDefinition` of one fixed id and one static function. Ids never change, as files store them
- Parameter types decide access: `T` reads an item, `Seq<T>` or `Twig<T>` a branch, `Tree<T>` a tree, and `Option<T>` a value that can be missing
- Records spread into one port per property, and tuples name their output ports
- Solves supply `Tolerances`, `LengthUnit`, `CultureInfo`, `CancellationToken`, and `IProgress<double>` parameters, which take no input port
- Functions return `T`, `Fin<T>`, or `IO<T>`. `Reported<T>` adds remarks and warnings to a value, and `Previewed<T>` a drawing on the model
- `Seq<Fin<T>>` writes the items that succeeded and warns for each that failed, where one failed `Fin<Seq<T>>` writes nothing
- `Seq<Iteration<T>>` takes every iteration of a solve in one call, as a GPU pass needs. With `KeepsIterations` it holds only those whose inputs changed, so no row reads another
- Functions stay pure, as a solve reruns after every upstream change. Bakes and document edits are actions a person starts
- Geometry on an input belongs to the component upstream. Duplicate it before an edit
- Take the narrowest access the result depends on. With `T` the solver pairs inputs, runs items in parallel, and stops between them on a cancel
- Functions taking a `Tree<T>` run once, so they loop with `tree.ConvertItems(change, token: token)` or `ParallelBudget.For`
- `Parallel.For` takes threads the solver has given to other components. Long loops and host calls taking a token get the `CancellationToken`

```csharp
internal abstract class Inset : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6f1c2a54, 0x8d3e, 0x4b7a, 0x9c, 0x51, 0x2e, 0x7f, 0x30, 0x84, 0xd6, 0x1b),
        static Fin<Curve> (Curve rail, double inset, Tolerances tolerances)
            => Fault.Unless(rail.GetLength() - 2d * inset > tolerances.Absolute, RhinoReason.OutOfRange, inset)
                .Bind(_ => Conversions.Required(rail.Trim(CurveEnd.Both, inset), subject: inset)));
}
```

## [08]-[PLATFORMS]

- On the Mac and Ogden, `windows rhino` opens Rhino in the Parallels guest. Pass an absolute Mac path to a shared model and any published plug-in directories. Directories extend `RHINO_PACKAGE_DIRS` for that launch
- [Host suites](../DotNet.md) run locally by default. For a guest run, start Windows with `windows start`, pass `--windows=only` to `nx test-host` on the Mac and suspend Windows with `windows suspend`
- Libraries compile against SDK packages on every OS and run in Rhino on macOS and Windows, and headless on Linux
- `OperatingSystem.IsMacOS()` guards AppKit and Metal calls in the body making them, as platform analysis reads no guard through a lambda
- Code run outside Rhino tests `HostUtils.RunningInRhino` before a member that enters native code
- Decisions worth a test sit in functions taking values, so a suite runs them without a host

## [09]-[SMELLS]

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
|  [09]   | Temporary object or layer standing in for a preview          | Drawing held by a scope                     |
