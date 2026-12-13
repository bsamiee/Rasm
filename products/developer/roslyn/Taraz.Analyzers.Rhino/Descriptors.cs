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
    internal static readonly DiagnosticDescriptor s_activeDocument = new(
        "TRZ2004",
        "`ActiveDoc` read in a member Rhino passes a document, read the parameter",
        "`RhinoDoc.ActiveDoc` can differ from document `{0}` Rhino runs this member for, write `{0}`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Overrides of RhinoCommon and Grasshopper 2 members with a `RhinoDoc` parameter read it in place of `RhinoDoc.ActiveDoc`, outside comparisons and functions that run later.",
        Link());

    internal static readonly DiagnosticDescriptor s_scriptRunner = new(
        "TRZ2005",
        "`RunScript` in command without `ScriptRunner` style, add `Style.ScriptRunner`",
        "Command `{0}` calls `RhinoApp.RunScript` without `Style.ScriptRunner`, add `Style.ScriptRunner` to `[CommandStyle]` on `{0}`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`RhinoApp.RunScript` executes synchronously within a command only when the command declares `Style.ScriptRunner`.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_displayModeOverride = new(
        "TRZ2007",
        "`SetDisplayModeOverride` result read, discard through `_ =`",
        "`{0}` returns false after storing the override, discard its result with `_ =`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`ObjectAttributes.SetDisplayModeOverride` results go to a discard or an expression statement.",
        Link());

    internal static readonly DiagnosticDescriptor s_macGuard = new(
        "TRZ2008",
        "macOS-breaking member outside a platform guard, guard or replace it",
        "`{0}` runs on macOS, where it {1}, {2}",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Members that break Rhino on macOS run after a platform test that excludes macOS, or in members and assemblies whose platform attributes exclude it.",
        Link());

    internal static readonly DiagnosticDescriptor s_discardedUndoSerial = new(
        "TRZ2015",
        "Undo record serial discarded, pass it to `EndUndoRecord`",
        "`{0}` discards the undo record serial `EndUndoRecord` takes, hold it and pass it to `EndUndoRecord` on every exit through `use(<begin>, <end>)` or a `finally`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`RhinoDoc.BeginUndoRecord` returns the serial `EndUndoRecord` closes, so a discarded serial leaves the record open.",
        Link());

    internal static readonly DiagnosticDescriptor s_emptyStringDelete = new(
        "TRZ2016",
        "Empty string written to a string table, call `Delete`",
        "`{0}.SetString` writes `{1}` in place of `Delete`, call `{0}.Delete(<key>)` or `{0}.Delete(<section>, <entry>)` for an absent value and `SetString` for a present one",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`StringTable` and `File3dmStringTable` keep an entry `SetString` writes as empty or null, so absence goes through `Delete`.",
        Link());

    internal static readonly DiagnosticDescriptor s_loadProtectionBesideOut = new(
        "TRZ2017",
        "Load protection result read beside its out value, read one",
        "`{0}` result read beside `{1}`, an out value the host sets `true` for every `false` result, write `_ = <call>` and read `{1}` alone, or pass `out _` and read the result alone",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IsLoadProtected` and `GetLoadProtection` set their `out` value for every `false` result, so reading both answers one question twice with contradicting values.",
        Link());

    internal static readonly DiagnosticDescriptor s_locationBeforeTwoPoint = new(
        "TRZ2018",
        "Camera located before a two-point projection, locate it after",
        "`{0}.ChangeToTwoPointPerspectiveProjection` levels an earlier camera location to target height, call `SetCameraLocation` or `SetCameraLocations` after the projection change",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`ViewportInfo` and `RhinoViewport` move the camera to the target height when the projection changes to two-point perspective, discarding the location set before it.",
        Link());

    internal static readonly DiagnosticDescriptor s_singleFailureCode = new(
        "TRZ2019",
        "Result compared with one failure code, test the sign",
        "`{0}` result compared with `{1}` reads the other negative failure code as success, test `<result> >= 0` for success and `<result> < 0` for failure",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Mesh.CollapseFacesByEdgeLength` returns `-1` or `-2` for failure and a count for success, so an equality test against one code misses the other.",
        Link());

    internal static readonly DiagnosticDescriptor s_unclearedObjectEffect = new(
        "TRZ2020",
        "Display object effect left set, reset it after the draw",
        "`{0}.{1}` leaves amount `{2}` on the display pipeline, restore the earlier state on every exit from the callback",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`DisplayPipelineAttributes` color fade, dither transparency, and diagonal hatch effects persist on the attributes for the rest of the frame once a draw callback sets them.",
        Link());

    internal static readonly DiagnosticDescriptor s_unsetSentinel = new(
        "TRZ2021",
        "Rhino unset sentinel read as absence or validity, test validity",
        "`{0}` reads `{1}` as {2}, decode Rhino absence at the boundary and carry it through `Option`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Carry Rhino absence through an option. The rule reports an unset value as a parameter default or fallback, and comparisons where Rhino provides a validity predicate.",
        Link());

    internal static readonly DiagnosticDescriptor s_scriptInEventWatcher = new(
        "TRZ2022",
        "Rhino script runs inside an event watcher, enqueue it for Idle",
        "`RhinoApp.RunScript` runs in `{0}`, where Rhino refuses scripts. Enqueue it for `RhinoApp.Idle`.",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Rhino refuses scripts inside the `RhinoDoc.DeleteRhinoObject` watcher. An `Idle` handler runs the script after the watcher returns.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_foreignInstanceIndex = new(
        "TRZ2023",
        "Instance definition index belongs to another Rhino document",
        "`{0}` passes an instance definition index from a different document, resolve the definition by ID in the destination table before placing it",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An instance definition index identifies a row in one Rhino document. The same row number in another document may identify a different definition.",
        Link());

    internal static readonly DiagnosticDescriptor s_mainThreadDispatch = new(
        "TRZ2024",
        "UI dispatch depends on the Rhino main frame",
        "`{0}` depends on Rhino's main frame, test `RhinoApp.IsOnMainThread` and dispatch through Eto when off the main thread",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`RhinoApp.InvokeRequired` reads the native main frame and can be false on a worker under Rhino.Inside. `RhinoApp.InvokeOnUiThread` uses that same check.",
        Link());

    internal static readonly DiagnosticDescriptor s_unattendedDialog = new(
        "TRZ2025",
        "Modal dialog skips only one unattended Rhino mode",
        "`{0}` can block in an unattended run, guard the modal call with `RhinoApp.IsRunningUnattended`",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Rhino can run a batch with a main window and no user. Test `RhinoApp.IsRunningUnattended` before calling a modal API that requires dismissal.",
        Link());

    internal static readonly DiagnosticDescriptor s_loadedPlugInId = new(
        "TRZ2026",
        "Successful plug-in load can return an empty ID",
        "Validate `{0}` or recover it through `PlugIn.IdFromPath` because the path load can succeed with an empty ID",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A successful path load and a populated plug-in ID are separate facts. Resolve or reject an empty ID before treating the result as an installed identity.",
        Link());

    internal static readonly DiagnosticDescriptor s_renderChange = new(
        "TRZ2027",
        "Render change closes only through an effect finalizer",
        "Register one `{1}` on the same receiver per `{0}` during acquisition in a bracketed resource scope",
        Categories.RhinoCommon,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO.Finally` can omit its finalizer when the receiver is already failed and cancellation can skip evaluation. Register the counted Rhino release with resource acquisition.",
        Link());

    internal static readonly DiagnosticDescriptor s_cachedInstance = new(
        "TRZ2201",
        "Cached Eto instance disposed, read it without a release",
        "`{0}` disposes the instance `{1}` caches for every caller, read it without a release",
        Categories.Eto,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Fonts, brushes, pens, cursors, and icons from `SystemFonts`, `Fonts`, `Brushes`, `Pens`, `Cursors`, and `SystemIcons` reach no `Dispose` call, `using`, or LanguageExt `use`, as Eto returns one cached instance to every caller.",
        Link());

    internal static readonly DiagnosticDescriptor s_uiThreadRead = new(
        "TRZ2301",
        "UI or document read in a solver-thread `Process`, run on the UI thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread",
        Categories.Grasshopper,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Grasshopper 2 dispatches `Process` using the component's threading mode after `PreProcess`. `SingleThreaded` still runs on a solver thread, and explicitly scheduled background work leaves the UI thread.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);
}
