using Microsoft.CodeAnalysis;
using static Taraz.Analyzers.RulePages;

namespace Taraz.Analyzers.Rhino;

// --- [CONSTANTS] -----------------------------------------------------------------------

internal static class Categories {
    internal const string RhinoCommon = "Rhino.RhinoCommon";

    internal const string Grasshopper = "Rhino.Grasshopper";

    internal const string Eto = "Rhino.Eto";
}

// --- [MODELS] --------------------------------------------------------------------------

internal static class Descriptors {

    // --- [RHINO_COMMON]

    internal static readonly DiagnosticDescriptor s_activeDocument = Rule(
        "TRZ2004", Categories.RhinoCommon,
        "Active document used where Rhino passes one, use the passed document",
        "`{0}` acts on the active document, which can differ from `{1}`, use `{1}`",
        "Rhino for Mac changes its active document while a command runs. A member holding a `RhinoDoc` parameter, or a parameter with a `RhinoDoc` property, uses that document in place of `RhinoDoc.ActiveDoc`, `RhinoEtoApp.MainWindow`, and overloads that act on the active one. Comparisons with the active document stay.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_scriptRunner = Rule(
        "TRZ2005", Categories.RhinoCommon,
        "`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`",
        "Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`",
        "`RhinoApp.RunScript` executes synchronously within a command only when the command declares `Style.ScriptRunner`.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_displayModeOverride = Rule(
        "TRZ2007", Categories.RhinoCommon,
        "`SetDisplayModeOverride` result read, call it as a statement",
        "`{0}` returns false after storing the override, call it as a statement",
        "`ObjectAttributes.SetDisplayModeOverride` stores the override and returns false, so its call stands as a statement and no reader takes its result.");

    internal static readonly DiagnosticDescriptor s_macGuard = Rule(
        "TRZ2008", Categories.RhinoCommon,
        "macOS-breaking member outside a platform guard, guard or replace it",
        "`{0}` runs on macOS, where it {1}, {2}",
        "Members that break Rhino on macOS run after a platform test that excludes macOS, or in members and assemblies with platform attributes excluding it.");

    internal static readonly DiagnosticDescriptor s_emptyStringDelete = Rule(
        "TRZ2016", Categories.RhinoCommon,
        "Empty string written to a string table, call `Delete`",
        "`{0}.SetString` writes `{1}` in place of `Delete`, call `{0}.Delete(<key>)` or `{0}.Delete(<section>, <entry>)` for an absent value and `SetString` for a present one",
        "`StringTable` and `File3dmStringTable` keep an entry `SetString` writes as empty or null, so absence goes through `Delete`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_locationBeforeTwoPoint = Rule(
        "TRZ2018", Categories.RhinoCommon,
        "Camera located before a two-point projection, locate it after",
        "`{0}.ChangeToTwoPointPerspectiveProjection` levels an earlier camera location to target height, call `SetCameraLocation` or `SetCameraLocations` after the projection change",
        "`ViewportInfo` and `RhinoViewport` move a camera to its target height when their projection changes to two-point perspective, discarding the location set before it.");

    internal static readonly DiagnosticDescriptor s_singleFailureCode = Rule(
        "TRZ2019", Categories.RhinoCommon,
        "Result compared with one failure code, test the sign",
        "`{0}` result compared with `{1}` reads the other negative failure code as success, test `<result> >= 0` for success and `<result> < 0` for failure",
        "`Mesh.CollapseFacesByEdgeLength` returns `-1` or `-2` for failure and a count for success, so an equality test against one code misses the other.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_openHostState = Rule(
        "TRZ2020", Categories.RhinoCommon,
        "Host state opened and left open, close it on every path",
        "`{0}` opens host state that `{1}` closes, and a path out of its member skips `{1}`, close it in a `finally`, `use`, or `Bracket`",
        "`Push*` and `Pop*`, `BeginChange` and `EndChange`, `BeginUndoRecord` and `EndUndoRecord`, archive chunk `Begin*` and `End*`, display effect setters, and `SolutionServer.EnableSolutions` pair an open with a close. Rhino keeps such state open past a member that returns or fails between them, and a serial dropped from `BeginUndoRecord` closes nothing. An open inside a delegate argument closes where a sibling delegate argument of the same call holds its close.");

    internal static readonly DiagnosticDescriptor s_unsetSentinel = Rule(
        "TRZ2021", Categories.RhinoCommon,
        "Rhino unset sentinel read as absence or validity, test validity",
        "`{0}` reads `{1}` as {2}, decode Rhino absence at the boundary and hold it as `Option`",
        "Rhino absence decodes once into `Option`. Findings are an unset value as a parameter default or fallback, a comparison where Rhino provides a validity predicate, and `IsNaN` or `IsFinite` over a result with a finite unset value.");

    internal static readonly DiagnosticDescriptor s_scriptInEventWatcher = Rule(
        "TRZ2022", Categories.RhinoCommon,
        "Rhino script runs inside an event watcher, queue it for `Idle`",
        "Script runs in `{0}`, where Rhino refuses scripts, queue it for `RhinoApp.Idle`",
        "Rhino refuses `RunScript` and `RunMenuScript` inside a `RhinoDoc.DeleteRhinoObject` handler. An `Idle` handler runs the script after that handler returns.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_foreignTableIndex = Rule(
        "TRZ2023", Categories.RhinoCommon,
        "Table index of one Rhino document used in another, find its row in the target document",
        "`{0}` passes an index that `{1}` gave for another document, find its row by name or id in the target document",
        "Layer, material, linetype, dimension style, and instance definition indexes name a row of one document's table. An equal index in another document names another row or none.");

    internal static readonly DiagnosticDescriptor s_mainThreadDispatch = Rule(
        "TRZ2024", Categories.RhinoCommon,
        "UI dispatch depends on the Rhino main frame",
        "`{0}` depends on Rhino's main frame, test `RhinoApp.IsOnMainThread` and dispatch through Eto when off the main thread",
        "`RhinoApp.InvokeRequired` reads the native main frame and can be false on a worker under Rhino.Inside. `RhinoApp.InvokeOnUiThread` uses that same check.");

    internal static readonly DiagnosticDescriptor s_unattendedDialog = Rule(
        "TRZ2025", Categories.RhinoCommon,
        "Modal dialog guarded by one unattended mode, test `IsRunningUnattended`",
        "`{0}` blocks a run no user attends, and `{1}` covers one such mode, test `RhinoApp.IsRunningUnattended`",
        "`RhinoApp.IsRunningUnattended` holds for a headless run and for a batch run, which has a main window and no user. A modal call guarded by `IsRunningHeadless` or `IsRunningBatchMode` alone waits forever in the other mode.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_loadedPlugInId = Rule(
        "TRZ2026", Categories.RhinoCommon,
        "Successful plug-in load can return an empty ID",
        "Validate `{0}` or recover it through `PlugIn.IdFromPath` because the path load can succeed with an empty ID",
        "A successful path load and a populated plug-in ID are separate facts. Resolve or reject an empty ID before treating the result as an installed identity.");

    internal static readonly DiagnosticDescriptor s_definitionInUse = Rule(
        "TRZ2029", Categories.RhinoCommon,
        "References listed to test whether a definition is in use, call `InUse`",
        Replacement,
        "`InUse` answers from the instance definition, where `GetReferences` builds an object per reference to count them.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_meshAppend = Rule(
        "TRZ2030", Categories.RhinoCommon,
        "`Append` called per mesh, append the sequence",
        Replacement,
        "`Append` joins a sequence of meshes in one call, where a call per mesh copies the joined mesh each time.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_archivePart = Rule(
        "TRZ2031", Categories.RhinoCommon,
        "Whole archive read for one part, call the static reader",
        Replacement,
        "`File3dm` reads one part of an archive by itself, where `Read` loads every table and object into a model that needs disposal.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_uncheckedKeyRead = Rule(
        "TRZ2032", Categories.RhinoCommon,
        "Settings getter throws on a missing key, call its `TryGet` form",
        "`{0}` throws when its key is missing, call `{1}`",
        "`PersistentSettings` and `ArchivableDictionary` getters without a default throw for a key nothing stored. Each has a `TryGet*` member returning that outcome as a `bool`, and most have an overload taking a default.");

    internal static readonly DiagnosticDescriptor s_uncommittedChange = Rule(
        "TRZ2033", Categories.RhinoCommon,
        "Object attributes or geometry changed with no commit, call `CommitChanges`",
        "`{0}` changes a copy the document never receives, call `CommitChanges()` on `{1}` or pass it to `ModifyAttributes`",
        "Writes through `RhinoObject.Attributes` and `RhinoObject.Geometry` change a copy held by that object. `CommitChanges`, `ObjectTable.ModifyAttributes`, and `ObjectTable.Replace` move it into the document, and a path out of a member without one drops that change.");

    internal static readonly DiagnosticDescriptor s_untestedResult = Rule(
        "TRZ2034", Categories.RhinoCommon,
        "Result documented as null on failure used with no test, test it first",
        "`{0}` returns null on failure, and `{1}` reads its result with no null test, test that result first",
        "RhinoCommon documents many results as null on failure without a nullable annotation, so no compiler warning names a dereference or index of such a result.");

    internal static readonly DiagnosticDescriptor s_unremovedHandler = Rule(
        "TRZ2035", Categories.RhinoCommon,
        "Instance handler left on a static Rhino event, remove it when the instance ends",
        "`{1}` adds its own handler to static event `{0}` and never removes it, so Rhino keeps and calls each instance after it ends, remove it with `-=`",
        "Static Rhino events hold every handler until `-=` removes it. Eto widgets, `IDisposable` types, panels, display conduits, and Grasshopper 2 document objects end before their process does, so an instance handler left on such an event leaks its instance and runs on a dead one.");

    internal static readonly DiagnosticDescriptor s_ignoredArgument = Rule(
        "TRZ2036", Categories.RhinoCommon,
        "Argument the SDK drops, set what makes it count or delete it",
        "`{0}` drops `{1}` without `{2}`, so that argument changes nothing, write `{2}` or delete `{1}`",
        "`SweepTwoRail.PerformSweep`, `PerformSweepRefit`, and `PerformSweepRebuild` read rail parameters under `UseLegacySweeper` alone. `Mesh.Reduce` runs threaded or observed, never both: over `ReduceMeshParameters`, `threaded: true` runs without the cancellation token and progress reporter, and the overload taking both inline runs unthreaded whatever `threaded` holds. Each call accepts the argument and returns as if it were absent.");

    internal static readonly DiagnosticDescriptor s_literalTolerance = Rule(
        "TRZ2037", Categories.RhinoCommon,
        "Literal tolerance beside a document, read the tolerance in reach",
        "Literal `{0}` passed as `{1}` ignores the tolerance `{2}` holds, read it from `{2}`",
        "RhinoCommon and Grasshopper 2 results depend on model units, and a document or `IDataAccess` holds the tolerance its user set. A literal stays right for one unit system alone. Zero asks a member for its own default and stays.");

    internal static readonly DiagnosticDescriptor s_scriptedMember = Rule(
        "TRZ2038", Categories.RhinoCommon,
        "Script of a command an SDK member runs, call the member",
        "`{0}` scripts command `{1}`, call `{2}`",
        "A scripted command parses text, echoes to the command line, and returns no result of its work. `RhinoDoc.Export`, `ExportSelected`, `Import`, `Save`, `SaveAs`, `Purge`, `Undo`, and `Redo`, `ObjectTable.UnselectAll`, and `RhinoViewport.ZoomExtents` and `ZoomExtentsSelected` do that work and return its outcome.");

    internal static readonly DiagnosticDescriptor s_privatePointer = Rule(
        "TRZ2039", Categories.RhinoCommon,
        "Private RhinoCommon name bound where a public member exists, call the public member",
        "`{0}` binds a private RhinoCommon name that any build can change, call `{1}`",
        "`[UnsafeAccessor]`, `[UnsafeAccessorType]`, and imports of `rhcommon_c` bind names RhinoCommon keeps private and renames between builds. `Rhino.Runtime.Interop` returns native pointers, and a public member named for a private member, prefix and underscores aside, returns what it holds.");

    internal static readonly DiagnosticDescriptor s_vectorAngle = Rule(
        "TRZ2040", Categories.RhinoCommon,
        "`Acos` of a dot product, call `Vector3d.VectorAngle`",
        Replacement,
        "`Math.Acos` returns NaN for a dot product that rounding pushes past 1, and `Vector3d.VectorAngle` clamps that product first.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_meshesShaded = Rule(
        "TRZ2041", Categories.RhinoCommon,
        "`DrawMeshShaded` per mesh with one material, call `DrawMeshesShaded`",
        Replacement,
        "`DrawMeshesShaded` uploads a sequence of meshes sharing one `GrasshopperDisplayMaterial` as one buffer, where a call per mesh uploads each mesh by itself on every redraw.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_unrecordedEdit = Rule(
        "TRZ2042", Categories.RhinoCommon,
        "Document written from a mouse method, write it in `OnRunCommand`",
        "`{0}` writes the document from `{1}`, outside any command, so no undo record holds that change, call `RunCommand` and write in `OnRunCommand`",
        "Mouse methods of a `UserInterfaceObjectBase` run outside a command. `RunCommand` runs `OnRunCommand` inside one, where Rhino records each document write for undo, and `BeginUndoRecord` with `EndUndoRecord` records writes elsewhere.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    // --- [ETO]

    internal static readonly DiagnosticDescriptor s_cachedInstance = Rule(
        "TRZ2201", Categories.Eto,
        "Cached Eto instance disposed, read it without a release",
        "`{0}` disposes the instance `{1}` caches for every caller, read it without a release",
        "Fonts, brushes, pens, cursors, and icons from `SystemFonts`, `Fonts`, `Brushes`, `Pens`, `Cursors`, `SystemIcons`, and `StandardFonts` reach no `Dispose` call, `using`, or LanguageExt `use`, as each returns one cached instance to every caller.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_backgroundControl = Rule(
        "TRZ2202", Categories.Eto,
        "Eto control touched off the UI thread, dispatch that access",
        "`{0}` touches an Eto control inside `{1}`, which runs on a pool thread, wrap it in `Application.Instance.Invoke` or `AsyncInvoke`",
        "Eto controls belong to the UI thread. A member of a type derived from `Eto.Widget` read or written inside `Task.Run` or a `ThreadPool` callback races that thread, and `Application.Invoke`, `InvokeAsync`, `AsyncInvoke`, and `RhinoApp.InvokeOnUiThread` move such an access onto it.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    // --- [GRASSHOPPER]

    internal static readonly DiagnosticDescriptor s_uiThreadRead = Rule(
        "TRZ2301", Categories.Grasshopper,
        "UI or document read in a solver-thread `Process`, run on the UI thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread",
        "Grasshopper 2 dispatches `Process` by its component's threading mode after `PreProcess`. `SingleThreaded` still runs on a solver thread, and `AnimationServer.Progress` handlers run on an animation thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_uiThreadSolve = Rule(
        "TRZ2302", Categories.Grasshopper,
        "`StartWait` on the UI thread, call `Start` or move it to a pool thread",
        "`{0}` solves on its calling thread, and `{1}` runs on the UI thread, call `Start` or wrap it in `Task.Run`",
        "`SolutionServer.StartWait` solves on its calling thread, and Grasshopper 2 documents it as never to be called on the UI thread. Commands, Eto event handlers, and dispatched delegates run there.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_droppedTreeEdit = Rule(
        "TRZ2303", Categories.Grasshopper,
        "Result of an immutable tree edit dropped, use the result",
        "`{0}` returns a new `{1}` and leaves its receiver unchanged, use the result",
        "`Tree<T>`, `Twig<T>`, `Path`, `Paths`, `Modifiers`, and `MetaData` are immutable, so each editing method returns a changed copy. A call standing as a statement changes nothing.");

    internal static readonly DiagnosticDescriptor s_mutatedInput = Rule(
        "TRZ2304", Categories.Grasshopper,
        "Input geometry changed in place, change a duplicate",
        "`{0}` writes geometry that `{1}` gave by reference, which other components read, call it on a `Duplicate`",
        "`GetItem`, `GetTwig`, and `GetTree` return references to data every reader of that output shares. A `GeometryBase` method that writes its receiver changes what other readers get, and a `Duplicate*` call gives a private copy.");

    internal static readonly DiagnosticDescriptor s_unbudgetedParallel = Rule(
        "TRZ2305", Categories.Grasshopper,
        "`Parallel` loop inside `Process`, call `ParallelBudget`",
        "`{0}` takes pool threads outside its solver's budget, call `ParallelBudget.For`",
        "Grasshopper 2 already iterates components in parallel, so `Parallel.For` and `AsParallel` inside `Process` multiply thread use per iteration. `ParallelBudget.For` shares one thread budget among nested loops.");

    internal static readonly DiagnosticDescriptor s_unstoredObject = Rule(
        "TRZ2306", Categories.Grasshopper,
        "Document object cannot be stored and read back, add the `IReader` constructor and `Store`",
        "`{0}` lacks a constructor taking `IReader` that chains `base(reader)`, or a `Store` override calling `base.Store`, so copy, save, and open lose its state",
        "Grasshopper 2 copies, saves, and opens a document object through `Store(IWriter)` and a constructor taking `IReader`. A type without that constructor, or one that skips its base read or `base.Store`, returns without what its base types wrote.");

    internal static readonly DiagnosticDescriptor s_mismatchedAccess = Rule(
        "TRZ2307", Categories.Grasshopper,
        "Input read under another `Access` than it declares, match the declaration",
        "`{0}` reads input {1} declared `Access.{2}`, which throws `AccessException`, call `{3}`",
        "`GetItem`, `GetTwig`, and `GetTree` throw `AccessException` unless their input parameter declares `Access.Item`, `Access.Twig`, or `Access.Tree` in `AddInputs`.");

    internal static readonly DiagnosticDescriptor s_unitScalingResult = Rule(
        "TRZ2308", Categories.Grasshopper,
        "`GetUnitScaling` result read as a need to scale, apply the factor",
        "`{0}` returns `true` for a factor of 1, against its documentation, apply the factor and drop that result",
        "Documentation of both `IDataAccess.GetUnitScaling` overloads states `true` where a scaling factor is needed, and at 9.4 each returns `scale.Equals(1.0)`. A branch on that result scales exactly when no scaling is due.");
}
