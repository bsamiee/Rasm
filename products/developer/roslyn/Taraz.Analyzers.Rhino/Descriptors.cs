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
    internal static readonly DiagnosticDescriptor s_activeDocument = Rule(
        "TRZ2004", Categories.RhinoCommon,
        "`ActiveDoc` read in a member Rhino passes a document, read the parameter",
        "`RhinoDoc.ActiveDoc` can differ from document `{0}` Rhino runs this member for, write `{0}`",
        "Overrides of RhinoCommon and Grasshopper 2 members with a `RhinoDoc` parameter read it in place of `RhinoDoc.ActiveDoc`, outside comparisons and functions that run later.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_scriptRunner = Rule(
        "TRZ2005", Categories.RhinoCommon,
        "`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`",
        "Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`",
        "`RhinoApp.RunScript` executes synchronously within a command only when the command declares `Style.ScriptRunner`.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixed]);

    internal static readonly DiagnosticDescriptor s_displayModeOverride = Rule(
        "TRZ2007", Categories.RhinoCommon,
        "`SetDisplayModeOverride` result read, call it as a statement",
        "`{0}` returns false after storing the override, call it as a statement",
        "`ObjectAttributes.SetDisplayModeOverride` stores the override and returns false, so its call stands as a statement and no reader takes its result.");

    internal static readonly DiagnosticDescriptor s_macGuard = Rule(
        "TRZ2008", Categories.RhinoCommon,
        "macOS-breaking member outside a platform guard, guard or replace it",
        "`{0}` runs on macOS, where it {1}, {2}",
        "Members that break Rhino on macOS run after a platform test that excludes macOS, or in members and assemblies whose platform attributes exclude it.");

    internal static readonly DiagnosticDescriptor s_discardedUndoSerial = Rule(
        "TRZ2015", Categories.RhinoCommon,
        "Undo record serial discarded, pass it to `EndUndoRecord`",
        "`{0}` discards the undo record serial `EndUndoRecord` takes, hold it and pass it to `EndUndoRecord` on every exit through `use(<begin>, <end>)` or a `finally`",
        "`RhinoDoc.BeginUndoRecord` returns the serial `EndUndoRecord` closes, so a discarded serial leaves the record open.");

    internal static readonly DiagnosticDescriptor s_emptyStringDelete = Rule(
        "TRZ2016", Categories.RhinoCommon,
        "Empty string written to a string table, call `Delete`",
        "`{0}.SetString` writes `{1}` in place of `Delete`, call `{0}.Delete(<key>)` or `{0}.Delete(<section>, <entry>)` for an absent value and `SetString` for a present one",
        "`StringTable` and `File3dmStringTable` keep an entry `SetString` writes as empty or null, so absence goes through `Delete`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_loadProtectionBesideOut = Rule(
        "TRZ2017", Categories.RhinoCommon,
        "Load protection result read beside its out value, read one",
        "`{0}` result read beside `{1}`, an out value the host sets `true` for every `false` result, write `_ = <call>` and read `{1}` alone, or pass `out _` and read the result alone",
        "`IsLoadProtected` and `GetLoadProtection` set their `out` value for every `false` result, so reading both answers one question twice with contradicting values.");

    internal static readonly DiagnosticDescriptor s_locationBeforeTwoPoint = Rule(
        "TRZ2018", Categories.RhinoCommon,
        "Camera located before a two-point projection, locate it after",
        "`{0}.ChangeToTwoPointPerspectiveProjection` levels an earlier camera location to target height, call `SetCameraLocation` or `SetCameraLocations` after the projection change",
        "`ViewportInfo` and `RhinoViewport` move the camera to the target height when the projection changes to two-point perspective, discarding the location set before it.");

    internal static readonly DiagnosticDescriptor s_singleFailureCode = Rule(
        "TRZ2019", Categories.RhinoCommon,
        "Result compared with one failure code, test the sign",
        "`{0}` result compared with `{1}` reads the other negative failure code as success, test `<result> >= 0` for success and `<result> < 0` for failure",
        "`Mesh.CollapseFacesByEdgeLength` returns `-1` or `-2` for failure and a count for success, so an equality test against one code misses the other.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_unclearedObjectEffect = Rule(
        "TRZ2020", Categories.RhinoCommon,
        "Display object effect left set, reset it after the draw",
        "`{0}.{1}` leaves amount `{2}` on the display pipeline, restore the earlier state on every exit from the callback",
        "`DisplayPipelineAttributes` color fade, dither transparency, and diagonal hatch effects persist on the attributes for the rest of the frame once a draw callback sets them.");

    internal static readonly DiagnosticDescriptor s_unsetSentinel = Rule(
        "TRZ2021", Categories.RhinoCommon,
        "Rhino unset sentinel read as absence or validity, test validity",
        "`{0}` reads `{1}` as {2}, decode Rhino absence at the boundary and carry it through `Option`",
        "Carry Rhino absence through an option. The rule reports an unset value as a parameter default or fallback, comparisons where Rhino provides a validity predicate, and `IsNaN` or `IsFinite` over a result whose unset value is finite.");

    internal static readonly DiagnosticDescriptor s_scriptInEventWatcher = Rule(
        "TRZ2022", Categories.RhinoCommon,
        "Rhino script runs inside an event watcher, enqueue it for Idle",
        "`RhinoApp.RunScript` runs in `{0}`, where Rhino refuses scripts. Enqueue it for `RhinoApp.Idle`.",
        "Rhino refuses scripts inside the `RhinoDoc.DeleteRhinoObject` watcher. An `Idle` handler runs the script after the watcher returns.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_foreignInstanceIndex = Rule(
        "TRZ2023", Categories.RhinoCommon,
        "Instance definition index belongs to another Rhino document",
        "`{0}` passes an instance definition index from a different document, resolve the definition by ID in the destination table before placing it",
        "An instance definition index identifies a row in one Rhino document. The same row number in another document may identify a different definition.");

    internal static readonly DiagnosticDescriptor s_mainThreadDispatch = Rule(
        "TRZ2024", Categories.RhinoCommon,
        "UI dispatch depends on the Rhino main frame",
        "`{0}` depends on Rhino's main frame, test `RhinoApp.IsOnMainThread` and dispatch through Eto when off the main thread",
        "`RhinoApp.InvokeRequired` reads the native main frame and can be false on a worker under Rhino.Inside. `RhinoApp.InvokeOnUiThread` uses that same check.");

    internal static readonly DiagnosticDescriptor s_unattendedDialog = Rule(
        "TRZ2025", Categories.RhinoCommon,
        "Modal dialog skips only one unattended Rhino mode",
        "`{0}` can block in an unattended run, guard the modal call with `RhinoApp.IsRunningUnattended`",
        "Rhino can run a batch with a main window and no user. Test `RhinoApp.IsRunningUnattended` before calling a modal API that requires dismissal.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_loadedPlugInId = Rule(
        "TRZ2026", Categories.RhinoCommon,
        "Successful plug-in load can return an empty ID",
        "Validate `{0}` or recover it through `PlugIn.IdFromPath` because the path load can succeed with an empty ID",
        "A successful path load and a populated plug-in ID are separate facts. Resolve or reject an empty ID before treating the result as an installed identity.");

    internal static readonly DiagnosticDescriptor s_renderChange = Rule(
        "TRZ2027", Categories.RhinoCommon,
        "Render change closes only through an effect finalizer",
        "Register one `{1}` on the same receiver per `{0}` during acquisition in a bracketed resource scope",
        "`IO.Finally` can omit its finalizer when the receiver is already failed and cancellation can skip evaluation. Register the counted Rhino release with resource acquisition.");

    internal static readonly DiagnosticDescriptor s_droppedGeometry = Rule(
        "TRZ2028", Categories.RhinoCommon,
        "Geometry call's success dropped while its `out` value is read, test it",
        "`{0}` returns false without computing `{1}`, test it before reading `{1}`",
        "`Curve.ClosestPoint`, `Surface.FrameAt`, `Transform.GetQuaternion`, and every `Rhino.Geometry` call of their shape return false on failure and leave a zero or unset value in the `out` argument, which later arithmetic reads as a result.");

    internal static readonly DiagnosticDescriptor s_cachedInstance = Rule(
        "TRZ2201", Categories.Eto,
        "Cached Eto instance disposed, read it without a release",
        "`{0}` disposes the instance `{1}` caches for every caller, read it without a release",
        "Fonts, brushes, pens, cursors, and icons from `SystemFonts`, `Fonts`, `Brushes`, `Pens`, `Cursors`, and `SystemIcons` reach no `Dispose` call, `using`, or LanguageExt `use`, as Eto returns one cached instance to every caller.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_uiThreadRead = Rule(
        "TRZ2301", Categories.Grasshopper,
        "UI or document read in a solver-thread `Process`, run on the UI thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread",
        "Grasshopper 2 dispatches `Process` using the component's threading mode after `PreProcess`. `SingleThreaded` still runs on a solver thread, and explicitly scheduled background work leaves the UI thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);
}
