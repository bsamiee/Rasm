using Microsoft.CodeAnalysis;
using static Taraz.Analyzers.RulePages;

namespace Taraz.Analyzers.Rhino;

// --- [MODELS] --------------------------------------------------------------------------

internal static class Descriptors {
    private const string RhinoCommon = "Rhino.RhinoCommon";
    private const string Eto = "Rhino.Eto";
    private const string Grasshopper = "Rhino.Grasshopper";

    // --- [RHINO_COMMON]

    internal static readonly DiagnosticDescriptor s_activeDocument = Rule(
        "TRZ2004", RhinoCommon,
        "Use the document supplied by the host",
        "`{0}` acts on the active document, which can differ from `{1}`, use `{1}`",
        "Rhino for Mac can change the active document during a command. Use the one accessible document or event document when choosing a window, calling " +
        "a document overload or setting sweep tolerances. Comparing identities is safe.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_scriptRunner = Rule(
        "TRZ2005", RhinoCommon,
        "A script command needs `Style.ScriptRunner`",
        "Command `{0}` runs a Rhino script without `Style.ScriptRunner`, add it to `[CommandStyle]`",
        "`RunScript` and `RunMenuScript` can execute in the calling command through helpers or inline dispatch. Use `Style.ScriptRunner` for synchronous execution.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_displayModeOverride = Rule(
        "TRZ2007", RhinoCommon,
        "A display mode override requires a mode",
        "`{0}` dereferences a null mode, call `RemoveDisplayModeOverride` to clear the override",
        "Both overloads read the display mode ID. Supply a mode to set the override or use the removal overload for the intended viewport. The Boolean " +
        "result comes from Rhino's native setter.");

    internal static readonly DiagnosticDescriptor s_macGuard = Rule(
        "TRZ2008", RhinoCommon,
        "Protect calls that can fail on macOS",
        "`{0}` runs on macOS, where it {1}, {2}",
        "Operating system predicates, runtime platform comparisons and platform attributes can exclude macOS. A read of the floating state is safe. " +
        "Setting it to false can destroy the view, and a document window can open after the document call returns.");

    internal static readonly DiagnosticDescriptor s_locationBeforeTwoPoint = Rule(
        "TRZ2018", RhinoCommon,
        "Set the camera location after switching to two-point perspective",
        "`{0}.ChangeToTwoPointPerspectiveProjection` can adjust the camera position, set the intended location after the projection changes",
        "Changing to two-point perspective can adjust the frustum, camera location and direction. When the position matters, restore it on the same " +
        "viewport on every successful path.");

    internal static readonly DiagnosticDescriptor s_singleFailureCode = Rule(
        "TRZ2019", RhinoCommon,
        "Contradictory mesh failure tests",
        "`{0}` cannot return both failure codes, so `{1}` is always {2}",
        "`Mesh.CollapseFacesByEdgeLength` distinguishes two negative failure codes. Compare them separately or test the sign for any failure. Joining two " +
        "equalities with AND or two inequalities with OR gives a constant answer.");

    internal static readonly DiagnosticDescriptor s_openHostState = Rule(
        "TRZ2020", RhinoCommon,
        "Close the host state on every exit",
        "`{0}` opens host state that can outlive this operation, pair it with `{1}` on the same receiver",
        "Pair display stack pushes, render changes, archive chunks and log indentation with their matching operations. End an undo record on the document " +
        "that issued its serial. Restore redraw, undo and solution switches from their earlier state. Use a finally block or a resource release that " +
        "covers all the work. Rhino resets per-object drawing effects itself.");

    internal static readonly DiagnosticDescriptor s_unsetSentinel = Rule(
        "TRZ2021", RhinoCommon,
        "Rhino unset values are finite sentinels",
        "`{0}` treats `{1}` as {2}, test for the Rhino sentinel before using it",
        "A finite sentinel can pass a floating-point finiteness test. Recognize the SDK's unset result before doing arithmetic or comparing magnitudes. " +
        "It is valid to test or pass an explicit sentinel.");

    internal static readonly DiagnosticDescriptor s_scriptInEventWatcher = Rule(
        "TRZ2022", RhinoCommon,
        "Post scripts after the event watcher returns",
        "Rhino refuses scripts in `{0}`, post the work to `RhinoApp.Idle` or the UI queue",
        "`DeleteRhinoObject` sets the event watcher flag while it invokes handlers. Rhino UI dispatch and Eto Invoke can run inline. A worker can start " +
        "before the handler returns. Idle or asynchronous UI posting defers the script.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_foreignTableIndex = Rule(
        "TRZ2023", RhinoCommon,
        "Resolve a table index in the target document",
        "`{0}` passes an index that `{1}` gave for another document, find its row by name or id in the target document",
        "A table index identifies a layer, material, linetype, dimension style or instance definition within one document. Resolve the component in the " +
        "destination table before reusing its index. A document identity guard can establish that the tables belong to the same document.");

    internal static readonly DiagnosticDescriptor s_mainThreadDispatch = Rule(
        "TRZ2024", RhinoCommon,
        "Dispatch UI work from the worker branch",
        "`{0}` runs on a worker path, dispatch this call to the Rhino UI thread",
        "`RhinoApp.InvokeRequired` is true on a worker and false on the UI thread, including under Rhino.Inside. `!RhinoApp.IsOnMainThread` also " +
        "identifies a worker. A call that needs the UI thread must run inside the dispatched action. A guard outside a callback does not determine its thread.");

    internal static readonly DiagnosticDescriptor s_unattendedDialog = Rule(
        "TRZ2025", RhinoCommon,
        "Guard modal dialogs against both unattended modes",
        "`{1}` covers only one unattended mode, use `RhinoApp.IsRunningUnattended` before `{0}`",
        "Headless and batch runs both lack a user to answer a dialog. Either the combined property or tests excluding both modes cover the call. The fix " +
        "changes only a direct mode test that controls the dialog alone.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_loadedPlugInId = Rule(
        "TRZ2026", RhinoCommon,
        "A successful path load can leave the plug-in ID empty",
        "Validate `{0}` or recover it through `PlugIn.IdFromPath` because the path load can succeed with an empty ID",
        "The path overload initializes its output to `Guid.Empty`. Test the returned ID or resolve the path before returning the ID as proof of a " +
        "successful load. Equality checks can use operators or `Guid.Equals`.");

    internal static readonly DiagnosticDescriptor s_definitionInUse = Rule(
        "TRZ2029", RhinoCommon,
        "Use `InUse` to test for instance references",
        Replacement,
        "`InUse` answers the existence question for the same reference level without materializing a reference array. Calls that need the count or the " +
        "references still use `GetReferences`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_meshAppend = Rule(
        "TRZ2030", RhinoCommon,
        "A mesh batch contains null input",
        "`{0}` passes {1} to the batch `Append` overload, which requires a sequence of non-null meshes",
        "The batch overload enumerates the sequence and rejects null elements. The single-mesh overload skips null, so replacing a loop can change its behavior.");

    internal static readonly DiagnosticDescriptor s_archivePart = Rule(
        "TRZ2031", RhinoCommon,
        "Dispose the archive after reading its metadata",
        "`{0}` leaves its `File3dm` undisposed, {1}",
        "Both `Read` and `ReadSettings` return disposable models. Scope the model with `using` or choose a dedicated reader whose failure behavior fits the caller.");

    internal static readonly DiagnosticDescriptor s_uncheckedKeyRead = Rule(
        "TRZ2032", RhinoCommon,
        "Settings getter throws on a missing key, call its `TryGet` form",
        "`{0}` throws when its key is missing, call `{1}`",
        "Getters without a default can throw when a key is absent. Establish presence in the same dictionary or child collection, handle the exception, " +
        "or use the matching `TryGet` form.");

    internal static readonly DiagnosticDescriptor s_uncommittedChange = Rule(
        "TRZ2033", RhinoCommon,
        "Persist changes to the document object",
        "A path leaves the `{0}` edit on `{1}` uncommitted, call `CommitChanges` or store the changed value through the object table",
        "Changes to object attributes and geometry can affect a copy. Commit the same object or persist the edited payload with `ModifyAttributes` or " +
        "`Replace`. User string writes take effect immediately and detached copies have independent lifetimes.");

    internal static readonly DiagnosticDescriptor s_untestedResult = Rule(
        "TRZ2034", RhinoCommon,
        "Handle the SDK failure result before using it",
        "`{0}` returns {2} on failure, and `{1}` reads its result with no test, test that result first",
        "Some SDK calls return null without a nullable annotation. Curve joins can return empty arrays, spatial searches can return a negative index and " +
        "mesh collapse can return a negative count. Check the result that reaches the dereference, subscript or allocation.");

    internal static readonly DiagnosticDescriptor s_unremovedHandler = Rule(
        "TRZ2035", RhinoCommon,
        "Remove the subscribed delegate from the static event",
        "`{1}` leaves its handler on `{0}`, unsubscribe that delegate before the instance ends",
        "A static event retains its subscriber. Detaching a different delegate from the same event leaves the original subscriber alive.");

    internal static readonly DiagnosticDescriptor s_ignoredArgument = Rule(
        "TRZ2036", RhinoCommon,
        "Meet the conditions for the selected SDK operation",
        "`{0}` cannot use `{1}` reliably unless {2}",
        "Mesh reduction observers require unthreaded mode. Explicit rail parameters require the legacy sweeper. Request mesh reports before the call and " +
        "give concurrent operations separate output storage. Overlap intervals and endpoints require an overlap event. A curve projected to a plane " +
        "perpendicular to World XY needs a plane for the orientation calculation. Point checksums omit coordinates and file insertion copies only the " +
        "position. A new viewport override can return false on success.");

    internal static readonly DiagnosticDescriptor s_literalTolerance = Rule(
        "TRZ2037", RhinoCommon,
        "The matrix solver requires a nonnegative tolerance",
        "`{0}` is invalid for `{1}` in `{2}`, supply a nonnegative tolerance",
        "`Matrix.BackSolve` and `BackSolvePoints` accept nonnegative zero tolerances. A document in scope places no restriction on an explicit tolerance.");

    internal static readonly DiagnosticDescriptor s_scriptedMember = Rule(
        "TRZ2038", RhinoCommon,
        "A direct SDK member can perform the scripted command",
        "`{0}` scripts `{1}`, consider calling `{2}` directly",
        "A complete Rhino command token can identify a document, viewport or rendering operation. Scripts that request command cancellation, echo or menu " +
        "history also perform UI work.");

    internal static readonly DiagnosticDescriptor s_privatePointer = Rule(
        "TRZ2039", RhinoCommon,
        "Use the public equivalent of a private host binding",
        "`{0}` depends on private host implementation, use `{1}`",
        "A public SDK operation can replace a private pointer, value read or native call when it preserves the requested access. Inspecting metadata, " +
        "requesting a writable reference and obtaining a const pointer have different contracts.");

    internal static readonly DiagnosticDescriptor s_vectorAngle = Rule(
        "TRZ2040", RhinoCommon,
        "Use `Vector3d.VectorAngle` for the equivalent angle calculation",
        Replacement,
        "`VectorAngle` unitizes copies of both vectors, returns `RhinoMath.UnsetValue` if either fails and clamps the dot product before taking its arc " +
        "cosine. A bare arc cosine has a different contract.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_meshesShaded = Rule(
        "TRZ2041", RhinoCommon,
        "Batch repeated draws of the same mesh",
        Replacement,
        "`DrawMeshesShaded` can reorder meshes with different attributes. Repeating the same mesh with the same material on one pipeline avoids changing " +
        "the relative order of distinct geometry.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_unrecordedEdit = Rule(
        "TRZ2042", RhinoCommon,
        "Record document edits made from viewport controls",
        "No undo record is evident for `{0}` from `{1}`, edit inside `OnRunCommand` or record the change on the target document",
        "Viewport input handlers run outside commands. Rhino records edits inside a command or an active document undo record. Use `RhinoDocUndoRecord` " +
        "or pair `BeginUndoRecord` and `EndUndoRecord` around the write.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_blockedRelease = Rule(
        "TRZ2043", RhinoCommon,
        "Avoid blocking a release on UI work",
        "`{0}` can block {1} waiting for the UI thread, post the work and return",
        "Waiting on pending work posted by `Application.InvokeAsync` can deadlock a release running on the UI thread. A synchronous dispatch in a " +
        "finalizer can stall all finalization. Completed tasks and bounded waits do not establish an indefinite wait.");

    internal static readonly DiagnosticDescriptor s_headlessEvent = Rule(
        "TRZ2044", RhinoCommon,
        "Static events skip the matched headless document",
        "`{0}` cannot deliver the document created by `{1}`, use `EventWatcher` with `includeHeadlessDocuments` enabled",
        "A static document event cannot match a handler's comparison against a document opened or created headlessly. Subscribe to the corresponding " +
        "watcher event and dispose the watcher when finished.");

    internal static readonly DiagnosticDescriptor s_refusedArgument = Rule(
        "TRZ2045", RhinoCommon,
        "The SDK refuses the supplied argument",
        "`{0}` takes `{1}` for `{2}`, where it {3}",
        "Each Arguments file identifies a member, its parameter, a rejected value or combination and the reason. Bind arguments by parameter. A vertical " +
        "bar separates alternatives and an ampersand joins conditions, including numeric bounds and symbol or type tests.");

    internal static readonly DiagnosticDescriptor s_variantCast = Rule(
        "TRZ2046", RhinoCommon,
        "Unboxing a render parameter bypasses its conversion",
        "`{0}` can return an internal Rhino variant, use a supported conversion instead of unboxing it with `{1}`",
        "The built-in render parameter readers return an internal object that implements `IConvertible`. Unboxing it as a numeric type fails. Handle " +
        "missing values and use a supported conversion for the expected parameter type.");

    internal static readonly DiagnosticDescriptor s_constructedPlugIn = Rule(
        "TRZ2047", RhinoCommon,
        "Read the plug-in instance Rhino created",
        "`{0}` constructs a plug-in, which Rhino alone creates, read the instance Rhino loaded",
        "The plug-in manager constructs plug-ins during assembly loading. Direct construction, generic construction and `Activator.CreateInstance` all " +
        "invoke the same guarded constructor.");

    internal static readonly DiagnosticDescriptor s_unusableRegistration = Rule(
        "TRZ2048", RhinoCommon,
        "Rhino cannot use this registration as supplied",
        "`{0}` uses `{1}`, which {2}, so Rhino {3}",
        "Panels need a public concrete top-level type, a GUID and a public constructor taking no arguments, `uint`, `RhinoDoc` or `Guid` and `RhinoDoc`. " +
        "A successful plug-in load can register an exported default-constructible provider again. A discarded conduit that was never enabled draws nothing.");

    internal static readonly DiagnosticDescriptor s_staleComponentIndex = Rule(
        "TRZ2049", RhinoCommon,
        "Resolve the index after editing the collection",
        "`{0}` indexes `{2}` using a position recorded before `{1}`, resolve the index again",
        "Topology edits can renumber Brep components. Removing a named view can shift later positions. Resolve the index before reusing it to subscript the edited collection.");

    // --- [ETO]

    internal static readonly DiagnosticDescriptor s_cachedInstance = Rule(
        "TRZ2201", Eto,
        "Keep shared drawing resources alive",
        "`{0}` can release the shared instance from `{1}`, leave disposal to its owner",
        "Eto caches fonts, brushes, pens, cursors and icons. The two-argument Grasshopper Sans and Mono factories also share fonts. The render pipeline " +
        "owns the CPU channel of a post effect. Remove a release automatically only when every reaching resource is shared and the edit preserves acquisition.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_backgroundControl = Rule(
        "TRZ2202", Eto,
        "Dispatch worker access to UI members",
        "`{1}` can run `{0}` on a worker, dispatch the access to the UI thread",
        "Task.Run, pool callbacks, threads and tasks scheduled on the default scheduler can reach UI members from a worker. A watcher that includes " +
        "headless documents can also run there. A UI dispatch or a proven main-thread guard protects the access.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_platformTwin = Rule(
        "TRZ2203", Eto,
        "Use platform font metrics, keyboard modifiers and redraw scheduling",
        "For `{0}`, use `{1}` because {2}",
        "Changing resolution handling mutates a cached font shared with other callers. Use an owned font for that operation. `HasCommand` and `IsControl` " +
        "implement specific platform modifier selections. A physical Control key test can be intentional. " +
        "Measure Grasshopper fonts in logical pixels and schedule redraws through Grasshopper during a solution.");

    // --- [GRASSHOPPER]

    internal static readonly DiagnosticDescriptor s_uiThreadRead = Rule(
        "TRZ2301", Grasshopper,
        "Marshal UI access from a solver thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread",
        "Grasshopper dispatches `Process` according to the component's threading mode. Single-threaded work can still run on a solver thread. Animation " +
        "progress callbacks also run away from the UI. Creating a headless document alone requires no UI access.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_uiThreadSolve = Rule(
        "TRZ2302", Grasshopper,
        "`StartWait` on the UI thread, call `Start` or move it to a pool thread",
        "`{0}` solves on its calling thread, and `{1}` runs on the UI thread, call `Start` or wrap it in `Task.Run`",
        "`SolutionServer.StartWait` runs a solution on its caller's thread. A command, dispatched callback or Eto control event must start the solution " +
        "without holding up the UI thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_droppedTreeEdit = Rule(
        "TRZ2303", Grasshopper,
        "Result of an immutable tree edit dropped, use the result",
        "`{0}` returns a new `{1}` and leaves its receiver unchanged, use the result",
        "Tree, twig, path, modifier and metadata edits return immutable results. Retain the resulting value or pass it to the next operation.");

    internal static readonly DiagnosticDescriptor s_mutatedInput = Rule(
        "TRZ2304", Grasshopper,
        "Duplicate borrowed geometry before editing it",
        "`{0}` changes the geometry shared through `{1}`, edit a duplicate",
        "Input data can expose shared geometry through item, twig and tree readers and collection views. Setting a property or calling a mutating method " +
        "can affect other readers.");

    internal static readonly DiagnosticDescriptor s_unbudgetedParallel = Rule(
        "TRZ2305", Grasshopper,
        "`Parallel` loop inside `Process`, call `ParallelBudget`",
        "`{0}` takes pool threads outside its solver's budget, call `ParallelBudget.For`",
        "Grasshopper already schedules component work in parallel. Nested parallel operations can consume threads outside its budget. Use " +
        "`ParallelBudget.For` to share the available budget.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_unstoredObject = Rule(
        "TRZ2306", Grasshopper,
        "Preserve the document object's serialization contract",
        "`{0}` cannot reliably round-trip its base state, register a concrete type with a reader constructor and forward the reader and writer",
        "Grasshopper IO needs a constructible type with a single-parameter constructor accepting the reader. The reader can reach the base through " +
        "another constructor. Every returning store path must forward the original writer. Discovery alone cannot close a generic host.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_mismatchedAccess = Rule(
        "TRZ2307", Grasshopper,
        "Match the declared input access",
        "`{0}` reads input {1} declared `Access.{2}`, which throws `AccessException`, call `{3}`",
        "The item, twig and tree readers must match the input access declared for that position. Resolve the layout for the component receiving the data, " +
        "including topological additions. A dynamic layout may not determine the access.");

    internal static readonly DiagnosticDescriptor s_unitScalingResult = Rule(
        "TRZ2308", Grasshopper,
        "The scale is applied only when it equals one",
        "`{0}` guards multiplication by a factor known to equal one, apply the factor for non-unit scales",
        "Both installed `GetUnitScaling` overloads return true when the factor equals one. The Boolean result is useful for testing identity. Apply the " +
        "factor unconditionally or in the non-identity branch.");

    internal static readonly DiagnosticDescriptor s_rejectedDeclaration = Rule(
        "TRZ2309", Grasshopper,
        "Grasshopper cannot use this conversion, setting or registration",
        "`{0}` {1}, so Grasshopper 2 {2}",
        "Conversion registration requires a supported signature and merit. Settings need a supported value type, a file and a nonblank name. Invalid " +
        "constant formats, overwritten sandbox subscriptions and null or duplicate registrations can also lose data or fail.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_solveWrite = Rule(
        "TRZ2310", Grasshopper,
        "Bake document changes outside the solution",
        "`{0}` writes the Rhino document from `{1}`, which reruns on every solution, bake the result through `BakeContext`",
        "A solution can repeat whenever upstream data changes. Posting a document edit to the UI thread changes its thread but still schedules an edit on " +
        "each solution. Bake on request.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_uncancelledSolve = Rule(
        "TRZ2311", Grasshopper,
        "Observe solution cancellation in long-running loops",
        "The loop reached from `{0}` has no observed solution cancellation, check `Solution.Token` in the loop",
        "Check the solution's cancellation token in each unbounded loop or a helper it invokes. Reading the token elsewhere in the component does not make a loop cancellable.",
        [WellKnownDiagnosticTags.CompilationEnd]);
}
