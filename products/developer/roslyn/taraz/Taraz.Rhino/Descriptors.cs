using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {

    // --- [RHINO_COMMON]

    public static readonly DiagnosticDescriptor ActiveDocument = Create(
        "TRZ2004", nameof(Rhino.RhinoCommon),
        "Use the document supplied by the host",
        "`{0}` uses the active document, which can differ from `{1}`, {2}",
        "Rhino for Mac can change the active document during a command, and a headless document is never the active one in a window. Use the one accessible document " +
        "when choosing a window, calling a document overload, setting sweep tolerances or sectioning geometry and objects. Comparing identities and falling back from a null document are safe.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ScriptRunner = Create(
        "TRZ2005", nameof(Rhino.RhinoCommon),
        "A script command needs `Style.ScriptRunner`",
        "Command `{0}` runs a Rhino script without `Style.ScriptRunner`, add it to `[CommandStyle]`",
        "`RunScript` and `RunMenuScript` can execute in the calling command through helpers or inline dispatch. Use `Style.ScriptRunner` for synchronous execution.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MacGuard = Create(
        "TRZ2008", nameof(Rhino.RhinoCommon),
        "Protect calls that can fail on macOS",
        "`{0}` runs on macOS, where it {1}, {2}",
        "Operating system predicates, runtime platform comparisons, platform guard members and platform attributes can exclude macOS. A read of the floating state " +
        "or size is safe. Setting the floating state to false can destroy the view, a document window can open after the document call returns, and the front " +
        "window decides the active document unless Rhino runs headless.");

    public static readonly DiagnosticDescriptor LocationBeforeTwoPoint = Create(
        "TRZ2018", nameof(Rhino.RhinoCommon),
        "Set the camera location after switching to two-point perspective",
        "`{0}.ChangeToTwoPointPerspectiveProjection` can adjust the camera position, set the intended location after the projection changes",
        "Changing to two-point perspective can adjust the frustum, camera location and direction. When the position matters, restore it on the same " +
        "viewport on every successful path.");

    public static readonly DiagnosticDescriptor OpenHostState = Create(
        "TRZ2020", nameof(Rhino.RhinoCommon),
        "Close the host state on every exit",
        "`{0}` opens host state that can outlive this operation, pair it with `{1}` on the same receiver",
        "Pair display stack pushes, render changes, dynamic fields, archive chunks, log indentation and Metal encoders with their matching operations. " +
        "End an undo record on the document that issued its serial. Restore redraw, undo and solution switches from their earlier state. Use a finally " +
        "block or a resource release registered with the acquisition. Rhino resets per-object drawing effects itself.");

    public static readonly DiagnosticDescriptor UnsetSentinel = Create(
        "TRZ2021", nameof(Rhino.RhinoCommon),
        "Rhino unset values are finite sentinels",
        "`{0}` treats `{1}` as {2}, test for the Rhino sentinel before using it",
        "A finite sentinel can pass a floating-point finiteness test, and `Point3d.DistanceTo` returns zero for an unset point. Recognize the SDK's unset " +
        "result before doing arithmetic or comparing magnitudes. It is valid to test or pass an explicit sentinel.");

    public static readonly DiagnosticDescriptor ScriptInEventWatcher = Create(
        "TRZ2022", nameof(Rhino.RhinoCommon),
        "Post scripts after the event watcher returns",
        "Rhino refuses scripts in `{0}`, post the work to `RhinoApp.Idle` or the UI queue",
        "`DeleteRhinoObject` sets the event watcher flag while it invokes handlers. Rhino UI dispatch and Eto Invoke can run inline. A worker can start " +
        "before the handler returns. Idle or asynchronous UI posting defers the script.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor ForeignTableIndex = Create(
        "TRZ2023", nameof(Rhino.RhinoCommon),
        "Resolve a table index in the target document",
        "`{0}` passes an index that `{1}` gave for another document, find its row by name or id in the target document",
        "A table index identifies a layer, material, linetype, dimension style, instance definition, group, hatch pattern or section style within one document. " +
        "Resolve the component in the destination table before reusing its index. A document identity guard can establish that the tables belong to the same document.");

    public static readonly DiagnosticDescriptor MainThreadDispatch = Create(
        "TRZ2024", nameof(Rhino.RhinoCommon),
        "Dispatch UI work from the worker branch",
        "`{0}` runs on a worker path, dispatch this call to the Rhino UI thread",
        "`RhinoApp.InvokeRequired` is true on a worker and false on the UI thread, including under Rhino.Inside. `!RhinoApp.IsOnMainThread` also " +
        "identifies a worker. A call that needs the UI thread must run inside the dispatched action. A guard outside a callback does not determine its thread.");

    public static readonly DiagnosticDescriptor UnattendedDialog = Create(
        "TRZ2025", nameof(Rhino.RhinoCommon),
        "Guard modal dialogs against both unattended modes",
        "`{1}` covers only one unattended mode, use `RhinoApp.IsRunningUnattended` before `{0}`",
        "Headless and batch runs both lack a user to answer a dialog. Either the combined property or tests excluding both modes cover the call. The fix " +
        "changes only a direct mode test that controls the dialog alone.",
        [Fixable]);

    public static readonly DiagnosticDescriptor LoadedPlugInId = Create(
        "TRZ2026", nameof(Rhino.RhinoCommon),
        "Plug-in ID from a path load used untested, test it first",
        "`{0}` can be `Guid.Empty` after a successful path load, test it or read the ID with `PlugIn.IdFromPath`",
        "The path overload initializes its output to `Guid.Empty`. Test the returned ID or resolve the path before returning the ID as proof of a " +
        "successful load. Equality checks can use operators or `Guid.Equals`.");

    public static readonly DiagnosticDescriptor DefinitionInUse = Create(
        "TRZ2029", nameof(Rhino.RhinoCommon),
        "Use `InUse` to test for instance references",
        Replacement,
        "`InUse` answers the existence question for the same reference level without materializing a reference array. Calls that need the count or the " +
        "references still use `GetReferences`.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ArchivePart = Create(
        "TRZ2031", nameof(Rhino.RhinoCommon),
        "Dispose the archive after reading its metadata",
        "`{0}` leaves its `File3dm` undisposed, {1}",
        "Both `Read` and `ReadSettings` return disposable models. Scope the model with `using` or choose a dedicated reader whose failure behavior fits the caller.");

    public static readonly DiagnosticDescriptor UncheckedKeyRead = Create(
        "TRZ2032", nameof(Rhino.RhinoCommon),
        "Settings getter throws on a missing key, call its `TryGet` form",
        "`{0}` throws when its key is missing, call `{1}`",
        "Getters without a default can throw when a key is absent. Establish presence in the same dictionary or child collection, handle the exception, " +
        "or use the matching `TryGet` form.");

    public static readonly DiagnosticDescriptor UncommittedChange = Create(
        "TRZ2033", nameof(Rhino.RhinoCommon),
        "Persist changes to the document object",
        "A path leaves the `{0}` edit on `{1}` unsaved, store it with `{2}`",
        "Changes to object attributes and geometry can affect a copy. Commit the same object or store the edited value with `ModifyAttributes` or " +
        "`Replace`. A texture read from a material is a copy that its setter stores. User string writes take effect immediately and detached copies have " +
        "independent lifetimes.");

    public static readonly DiagnosticDescriptor UntestedResult = Create(
        "TRZ2034", nameof(Rhino.RhinoCommon),
        "Handle the SDK failure result before using it",
        "`{0}` can return {2}, and `{1}` uses its result with no test, test that result first",
        "Some SDK methods and properties return null without a nullable annotation. Curve joins can return empty arrays, spatial searches can return a negative " +
        "index and mesh collapse can return a negative count. Check the result that reaches the dereference, subscript, allocation or argument.");

    public static readonly DiagnosticDescriptor IgnoredArgument = Create(
        "TRZ2036", nameof(Rhino.RhinoCommon),
        "Meet the conditions for the selected SDK operation",
        "`{0}` cannot use `{1}` reliably unless {2}",
        "Mesh reduction observers require unthreaded mode. Explicit rail parameters require the legacy sweeper. Request mesh reports before the call and " +
        "give concurrent operations separate output storage. Overlap intervals and endpoints require an overlap event. A curve projected to a plane " +
        "perpendicular to World XY needs a plane for the orientation calculation. Point checksums omit coordinates and file insertion copies only the " +
        "position. A new viewport override can return false on success. Block definition deletion checks top-level references and breaks a definition that " +
        "contains the deleted one. Brep geometry checks need valid topology, and tolerance checks need valid geometry. A variational patch reads the " +
        "continuity of edge constraints. The base child slot setter accepts the variant a render parameter reader returns. A turned box needs all eight " +
        "corners. A mirrored plane keeps a right-handed frame, so its normal faces the other side. Rotation grips take a radius in pixels. Arcs and " +
        "revolutions keep their type under an uneven transform. Viewport items leave by the group they were added with. A component waits for every " +
        "required input, hidden ones included.");

    public static readonly DiagnosticDescriptor ScriptedMember = Create(
        "TRZ2038", nameof(Rhino.RhinoCommon),
        "A direct SDK member can perform the scripted command",
        "`{0}` scripts `{1}`, call `{2}`",
        "A script of one command, its file path and Enter performs a document or viewport operation an SDK member supplies. Scripts with other options, " +
        "command cancellation, echo or menu history do more than the member.");

    public static readonly DiagnosticDescriptor PrivatePointer = Create(
        "TRZ2039", nameof(Rhino.RhinoCommon),
        "Use the public equivalent of a private host binding",
        "`{0}` depends on private host implementation, use `{1}`",
        "A public SDK operation can replace a private pointer, value read or native call when it preserves the requested access. Inspecting metadata, " +
        "requesting a writable reference and obtaining a const pointer have different contracts.");

    public static readonly DiagnosticDescriptor VectorAngle = Create(
        "TRZ2040", nameof(Rhino.RhinoCommon),
        "Use `Vector3d.VectorAngle` for the equivalent angle calculation",
        Replacement,
        "`VectorAngle` unitizes copies of both vectors, returns `RhinoMath.UnsetValue` if either fails and clamps the dot product before taking its arc " +
        "cosine. A bare arc cosine has a different contract.",
        [Fixable]);

    public static readonly DiagnosticDescriptor UnrecordedEdit = Create(
        "TRZ2042", nameof(Rhino.RhinoCommon),
        "Record document edits made from viewport controls",
        "`{0}` edits the document from `{1}` with no undo record, edit inside `OnRunCommand` or record the change on the target document",
        "Viewport input handlers run outside commands. Rhino records edits inside a command or an active undo record on the edited document. Use " +
        "`RhinoDocUndoRecord` or pair `BeginUndoRecord` and `EndUndoRecord` around the write. `BeginUndoRecord` returns zero when it opens no record.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor BlockedRelease = Create(
        "TRZ2043", nameof(Rhino.RhinoCommon),
        "Avoid blocking a release on UI work",
        "`{0}` can block {1} waiting for the UI thread, post the work and return",
        "Waiting on a pending task that needs the UI thread can deadlock a release running there. A synchronous dispatch in a finalizer, or in the part of " +
        "`Dispose(bool)` a finalizer reaches, can stall all finalization. Completed tasks and bounded waits do not establish an indefinite wait.");

    public static readonly DiagnosticDescriptor HeadlessEvent = Create(
        "TRZ2044", nameof(Rhino.RhinoCommon),
        "The event subscription skips the matched headless document",
        "`{0}` cannot deliver the document created by `{1}`, use `EventWatcher` with `includeHeadlessDocuments` enabled",
        "Static events and watchers excluding headless documents cannot match a handler's comparison against a document opened or created headlessly. Subscribe to the corresponding " +
        "watcher event and dispose the watcher when finished.");

    public static readonly DiagnosticDescriptor VariantCast = Create(
        "TRZ2046", nameof(Rhino.RhinoCommon),
        "A render parameter needs a conversion before its type is tested or cast",
        "`{0}` can return an internal Rhino variant that `{1}` rejects, use a supported conversion",
        "The built-in render parameter readers return an internal object that implements `IConvertible`. A cast to the parameter's type throws, and an `as` " +
        "conversion or type pattern never matches. Handle missing values and use a supported conversion for the expected parameter type.");

    public static readonly DiagnosticDescriptor ConstructedPlugIn = Create(
        "TRZ2047", nameof(Rhino.RhinoCommon),
        "Read the plug-in instance Rhino created",
        "`{0}` constructs a plug-in, which Rhino alone creates, read the instance Rhino loaded",
        "The plug-in manager constructs plug-ins during assembly loading. Direct construction, generic construction and `Activator.CreateInstance` all " +
        "invoke the same guarded constructor.");

    public static readonly DiagnosticDescriptor UnusableRegistration = Create(
        "TRZ2048", nameof(Rhino.RhinoCommon),
        "Rhino cannot use this registration as supplied",
        "`{0}` uses `{1}`, which {2}, so Rhino {3}",
        "Panels need a public concrete top-level type, a GUID and a public constructor taking no arguments, `uint`, `RhinoDoc` or `Guid` and `RhinoDoc`. " +
        "A successful plug-in load can register an exported default-constructible provider again. A discarded conduit that was never enabled draws nothing. " +
        "Rhino reads the description of a custom object before the document holds it, and the base description needs the document object.");

    public static readonly DiagnosticDescriptor StaleComponentIndex = Create(
        "TRZ2049", nameof(Rhino.RhinoCommon),
        "Resolve the index after editing the collection",
        "`{0}` indexes `{2}` using a position recorded before `{1}`, resolve the index again",
        "Compacting a Brep or mesh renumbers its components. Removing a named view shifts later positions. Resolve the index after the edit and before " +
        "subscripting the edited collection.");

    public static readonly DiagnosticDescriptor CurveDirection = Create(
        "TRZ2050", nameof(Rhino.RhinoCommon),
        "Compare curve directions with `Curve.DoDirectionsMatch`",
        Replacement,
        "A closed curve starts and ends at one point, so its matched and crossed endpoint distances are equal and their comparison ignores direction. " +
        "`DoDirectionsMatch` also compares closed curves.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SingleUseInstance = Create(
        "TRZ2051", nameof(Rhino.RhinoCommon),
        "Value built for one use, hold it across calls",
        "`{0}` builds {1}, {2}",
        "`Region.ContainsFast` builds a lookup table on its first call, which a region tested once discards. `TryCopyFrameBuffer` fills an array its caller owns " +
        "and `VideoWriter.AddFrame` keeps no reference to it, so one array serves every frame of a recording.");

    public static readonly DiagnosticDescriptor ActiveCountBound = Create(
        "TRZ2052", nameof(Rhino.RhinoCommon),
        "Table index bounded by `ActiveCount`, bound it by `Count`",
        "`{0}` leaves out deleted entries that keep their index, and `{1}` reads by index, bound the index with `Count` and test `IsDeleted`",
        "Deleted table entries keep their index. `ActiveCount` is the number of remaining entries, so an index bounded by it misses the " +
        "last entries once one is deleted.");

    public static readonly DiagnosticDescriptor UnpassedOptions = Create(
        "TRZ2053", nameof(Rhino.RhinoCommon),
        "File options set and never passed, pass them to the import or export",
        "`{0}` sets file options that no call receives, pass `{0}.ToDictionary()` to the import or export",
        "File options take effect through the dictionary an import or export receives. A call with the path alone never reads them.");

    public static readonly DiagnosticDescriptor TypeBeforeResolver = Create(
        "TRZ2054", nameof(Rhino.RhinoCommon),
        "RhinoCommon used in the method that starts its resolver",
        "`{0}` needs RhinoCommon before `{1}` can resolve it, move the RhinoCommon code to a method called afterwards",
        "Rhino.Inside loads RhinoCommon from the installed Rhino through a handler `Resolver.Initialize` registers. The runtime compiles a whole method body " +
        "before it runs, so a body that initializes the resolver, itself or through a call, cannot use RhinoCommon members.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor AbsentHostRead = Create(
        "TRZ2055", nameof(Rhino.RhinoCommon),
        "Rhino state read where the host may be absent",
        "`{0}` calls Rhino's native library on a path where `HostUtils.RunningInRhino` can be false, read it after that test succeeds",
        "`HostUtils.RunningInRhino` is false when a call into the native library fails, and the `RhinoApp` properties that read native state throw there. A body " +
        "that tests it also runs outside Rhino, so each of these reads needs the test to have succeeded first.");

    // --- [ETO]

    public static readonly DiagnosticDescriptor CachedInstance = Create(
        "TRZ2201", nameof(Rhino.Eto),
        "Restyle only fonts you own",
        "`{0}` holds the shared font from `{1}`, create an owned font before changing its style",
        "SystemFonts and Fonts cache each font and share it with the rest of Rhino, so a style set on one changes every control that draws with it. " +
        "Resolution-independent text needs a font Grasshopper or the caller constructs.");

    public static readonly DiagnosticDescriptor BackgroundControl = Create(
        "TRZ2202", nameof(Rhino.Eto),
        "Dispatch worker access to UI members",
        "`{1}` can run `{0}` on a worker, dispatch the access to the UI thread",
        "Pool callbacks, threads, timers, parallel loops, tasks on the default scheduler and code after `ConfigureAwait(false)` can reach UI members or " +
        "`RhinoDoc.RuntimeData` from a worker. A watcher that includes headless documents can also run there. A UI dispatch protects the access, and so does a " +
        "main-thread guard until the next `ConfigureAwait(false)`.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor PlatformTwin = Create(
        "TRZ2203", nameof(Rhino.Eto),
        "Platform behavior written by hand, call the Grasshopper member",
        "`{0}` misses what `{1}` handles, call `{1}`, as {2}",
        "`HasCommand` and `IsControl` implement specific platform modifier selections. A physical Control key test can be intentional. " +
        "Measure Grasshopper fonts in logical pixels and schedule redraws through Grasshopper during a solution.");

    public static readonly DiagnosticDescriptor ModifiedKey = Create(
        "TRZ2204", nameof(Rhino.Eto),
        "Compare a shortcut with the combined key data",
        "`{0}` leaves out modifier keys, so `{1}` never matches, compare `KeyData`",
        "`Key` holds the bits of `KeyData` under `Keys.KeyMask`, and `IsKeyDown` and `IsKeyUp` compare their first argument with it. A value holding a modifier " +
        "equals `KeyData` alone. Pass modifiers to `IsKeyDown` and `IsKeyUp` through their second argument.");

    public static readonly DiagnosticDescriptor UncheckedCapture = Create(
        "TRZ2205", nameof(Rhino.Eto),
        "Mouse capture outcome lost after storing gesture state",
        "`{0}` can fail after `{1}` is set, handle refusal before relying on a mouse release",
        "An inactive input source or a control leaving its window can refuse mouse capture. Cancel the gesture on refusal or commit its state only on success.");

    // --- [GRASSHOPPER]

    public static readonly DiagnosticDescriptor UiThreadRead = Create(
        "TRZ2301", nameof(Rhino.Grasshopper),
        "Marshal UI access from a solver thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, set `ThreadingState.UiSingleThreaded` for `Process` or marshal the read to Rhino's UI thread",
        "Grasshopper dispatches `Process` according to the component's threading mode. Single-threaded work can still run on a solver thread. Animation " +
        "progress callbacks also run away from the UI. A document the code opens headlessly requires no UI access.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UiThreadSolve = Create(
        "TRZ2302", nameof(Rhino.Grasshopper),
        "`StartWait` on the UI thread, call `Start` or move it to a pool thread",
        "`{0}` solves on its calling thread, and `{1}` runs on the UI thread, call `Start` or wrap it in `Task.Run`",
        "`SolutionServer.StartWait` runs a solution on its caller's thread. A command, dispatched callback, Eto control event or `Process` of a UI " +
        "single-threaded component must start the solution without holding up the UI thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DroppedTreeEdit = Create(
        "TRZ2303", nameof(Rhino.Grasshopper),
        "Result of an immutable tree edit dropped, use the result",
        "`{0}` returns a new `{1}` and leaves its receiver unchanged, use the result",
        "Tree, twig, path, modifier and metadata edits return immutable results. Retain the resulting value or pass it to the next operation.");

    public static readonly DiagnosticDescriptor MutatedInput = Create(
        "TRZ2304", nameof(Rhino.Grasshopper),
        "Duplicate borrowed geometry before editing it",
        "`{0}` changes the instance shared through `{1}`, edit a duplicate",
        "Input data can expose shared geometry through item, twig and tree readers and collection views. Setting a property or calling a mutating method " +
        "on the geometry or a list of its components can affect other readers. `Deform.ToMorph` returns a cached morph, and `CreateMorph` returns one to configure.");

    public static readonly DiagnosticDescriptor UnbudgetedParallel = Create(
        "TRZ2305", nameof(Rhino.Grasshopper),
        "`Parallel` loop inside `Process`, call `ParallelBudget`",
        "`{0}` takes pool threads outside its solver's budget, call `ParallelBudget.For`",
        "Grasshopper already schedules component work in parallel. Nested parallel loops and executed parallel queries can consume threads outside its " +
        "budget. Use `ParallelBudget.For` to share the available budget.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UnstoredObject = Create(
        "TRZ2306", nameof(Rhino.Grasshopper),
        "Preserve the document object's serialization contract",
        "`{0}` cannot reliably round-trip its base state, register a concrete type with a reader constructor and forward the reader and writer",
        "Grasshopper IO needs a constructible type with a single-parameter constructor accepting the reader. The reader can reach the base through " +
        "another constructor. Every returning store path must forward the original writer. Discovery alone cannot close a generic host.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MismatchedAccess = Create(
        "TRZ2307", nameof(Rhino.Grasshopper),
        "Match the declared parameter access",
        "`{0}` at index {1} meets a parameter declared `Access.{2}`, which throws `AccessException`, call `{3}`",
        "The item, twig and tree members of `IDataAccess` must match the access of the input they read or the output they write. `GetPears` and `GetIPears` " +
        "accept item and twig access. A parameter with `AccessVariability` changes access at runtime, so test `AccessIn` or `AccessOut` before choosing the member.");

    public static readonly DiagnosticDescriptor UnitScalingResult = Create(
        "TRZ2308", nameof(Rhino.Grasshopper),
        "Unit scale applied only when it equals one, apply it on every path",
        "`{0}` guards multiplication by a factor known to equal one, apply the factor for non-unit scales",
        "Both installed `GetUnitScaling` overloads return true when the factor equals one. The Boolean result is useful for testing identity. Apply the " +
        "factor unconditionally or in the non-identity branch.");

    public static readonly DiagnosticDescriptor RejectedDeclaration = Create(
        "TRZ2309", nameof(Rhino.Grasshopper),
        "Grasshopper cannot use this declaration",
        "`{0}` {1}, so Grasshopper 2 {2}",
        "Conversion registration requires a supported signature, merit and a pair no other method converts. A plug-in assembly needs a `Guid` attribute, " +
        "and an assistant derives `TypeAssistant<T>` and overrides both halves of a pair. Settings need a supported value type, a file, a nonblank name and a " +
        "static field. Invalid constant formats, overwritten sandbox subscriptions, generated user names and null or duplicate registrations also lose data or fail.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor SolveWrite = Create(
        "TRZ2310", nameof(Rhino.Grasshopper),
        "Bake document changes outside the solution",
        "`{0}` writes the Rhino document from `{1}`, which reruns on every solution, bake the result through `BakeContext`",
        "A solution can repeat whenever upstream data changes. Posting an object, table or script edit to the UI thread changes its thread but still " +
        "schedules an edit on each solution. Bake on request. A document the code opens headlessly can be edited.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UncancelledSolve = Create(
        "TRZ2311", nameof(Rhino.Grasshopper),
        "Observe solution cancellation in long-running loops",
        "The loop reached from `{0}` has no observed solution cancellation, check `Solution.Token` in the loop",
        "Check the solution's cancellation token, or a parameter or linked source that receives it, in each unbounded loop or a helper it invokes. Reading the " +
        "token elsewhere in the component does not make a loop cancellable.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor CollapsedTree = Create(
        "TRZ2312", nameof(Rhino.Grasshopper),
        "Persistent data rebuilt on one path",
        "`{0}` puts every item of `{1}` on one path, edit it with `ConvertPears` or `WithSite`, or call `Flatten`",
        "`AllItems`, `AllPears` and their non-null forms list a tree without its paths, and `Garden` puts a list on a single path. Writing that tree back to the " +
        "parameter it came from drops the branches a user stored. `ConvertPears` keeps paths, nulls and metadata, and `Flatten` states a wanted flattening.");

    public static readonly DiagnosticDescriptor MismatchedItem = Create(
        "TRZ2313", nameof(Rhino.Grasshopper),
        "Read the item type the parameter holds",
        "`GetItem<{0}>` at index {1} reads a parameter holding `{2}` and always returns false, read `{2}`",
        "`GetItem` tests the stored item against its type argument without a conversion. An `int` item also reads as an enumeration. Read the parameter's own type " +
        "and convert the value, or call `GetPear`, which converts.");
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RhinoTemplateRule() : TemplateAnalyzer(Descriptors.DefinitionInUse, Descriptors.VectorAngle, Descriptors.CurveDirection);

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(RhinoCodeFix))]
public sealed class RhinoCodeFix() : TextChangeCodeFixProvider(typeof(Descriptors));
