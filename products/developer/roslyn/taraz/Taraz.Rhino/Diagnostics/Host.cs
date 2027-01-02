using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string HostCategory = "Host";

    public static readonly DiagnosticDescriptor ActiveDocument = Create(
        "TRH0101", HostCategory,
        "Use the document supplied by the host",
        "`{0}` uses the active document, which can differ from `{1}`, {2}",
        "Rhino for Mac can change the active document during a command, and a headless document is never the active one in a window. Use the one accessible document " +
        "when choosing a window, calling a document overload, setting sweep tolerances or sectioning geometry and objects. Comparing identities and falling back from a null document are safe.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ScriptRunner = Create(
        "TRH0102", HostCategory,
        "A script command needs `Style.ScriptRunner`",
        "Command `{0}` runs a Rhino script without `Style.ScriptRunner`, add it to `[CommandStyle]`",
        "`RunScript` and `RunMenuScript` can execute in the calling command through helpers or inline dispatch. Use `Style.ScriptRunner` for synchronous execution.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MacGuard = Create(
        "TRH0103", HostCategory,
        "Protect calls that can fail on macOS",
        "`{0}` runs on macOS, where it {1}, {2}",
        "Operating system predicates, runtime platform comparisons, platform guard members and platform attributes can exclude macOS. A read of the floating state " +
        "or size is safe. Setting the floating state to false can destroy the view, a document window can open after the document call returns, and the front " +
        "window decides the active document unless Rhino runs headless.");

    public static readonly DiagnosticDescriptor ScriptInEventWatcher = Create(
        "TRH0104", HostCategory,
        "Defer scripts and command input until the handler returns",
        "Defer command input or scripts until the handler for `{0}` returns",
        "`RhinoDoc.DeleteRhinoObject` and `CommandLineEvents` set the event watcher flag during delivery. Rhino UI dispatch and Eto Invoke can run inline. A worker can start " +
        "before the handler returns. Idle or asynchronous UI posting defers the script.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MainThreadDispatch = Create(
        "TRH0105", HostCategory,
        "Dispatch UI work from the worker branch",
        "`{0}` runs on a worker path, dispatch this call to the Rhino UI thread",
        "Use `RhinoApp.IsOnMainThread` to identify the main thread. A call that needs the UI thread must run inside the dispatched action. A guard outside a callback does not determine its thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UnattendedDialog = Create(
        "TRH0106", HostCategory,
        "Guard modal dialogs against both unattended modes",
        "`{1}` covers only one unattended mode, use `RhinoApp.IsRunningUnattended` before `{0}`",
        "Headless and batch runs both lack a user to answer a dialog. Either the combined property or tests excluding both modes cover the call. The fix " +
        "changes only a direct mode test that controls the dialog alone.",
        [Fixable]);

    public static readonly DiagnosticDescriptor LoadedPlugInId = Create(
        "TRH0107", HostCategory,
        "Plug-in ID from a path load used untested, test it first",
        "`{0}` can be `Guid.Empty` after a successful path load, check the ID and any fallback from `PlugIn.IdFromPath`",
        "The path overload initializes its output to `Guid.Empty`. Test the returned ID or resolve the path before returning the ID as proof of a " +
        "successful load. Equality checks can use operators or `Guid.Equals`.");

    public static readonly DiagnosticDescriptor ScriptedMember = Create(
        "TRH0108", HostCategory,
        "A direct SDK member can perform the scripted command",
        "`{0}` scripts `{1}`, use `{2}` in this synchronous command",
        "A direct member runs immediately. A script can queue the same operation for a later turn. Scripts with other options, " +
        "command cancellation, echo or menu history do more than the member.");

    public static readonly DiagnosticDescriptor BlockedRelease = Create(
        "TRH0109", HostCategory,
        "Avoid blocking a release on UI work",
        "`{0}` can block {1} waiting for the UI thread, post the work and return",
        "Waiting on a pending task that needs the UI thread can deadlock a release running there. A synchronous dispatch in a finalizer, or in the part of " +
        "`Dispose(bool)` a finalizer reaches, can stall all finalization. Completed tasks and bounded waits do not establish an indefinite wait.");

    public static readonly DiagnosticDescriptor HeadlessEvent = Create(
        "TRH0110", HostCategory,
        "The event subscription skips the matched headless document",
        "`{0}` cannot deliver the document created by `{1}`, use `EventWatcher` with `includeHeadlessDocuments` enabled",
        "Static events and watchers excluding headless documents cannot match a handler's comparison against a document opened or created headlessly. Subscribe to the corresponding " +
        "watcher event and dispose the watcher when finished.");

    public static readonly DiagnosticDescriptor ConstructedPlugIn = Create(
        "TRH0111", HostCategory,
        "Read the plug-in instance Rhino created",
        "`{0}` bypasses normal plug-in loading, read the registered instance instead",
        "The plug-in manager constructs plug-ins during assembly loading. Direct construction enters a guarded constructor. HostUtils.CreatePlugIn bypasses normal loading.");

    public static readonly DiagnosticDescriptor UnusableRegistration = Create(
        "TRH0112", HostCategory,
        "Rhino cannot use this registration as supplied",
        "`{0}` uses `{1}`, which {2}, so Rhino {3}",
        "Panels need a public concrete top-level type, a GUID and a public constructor taking no arguments, `uint`, `RhinoDoc` or `Guid` and `RhinoDoc`. " +
        "A successful plug-in load can register an exported default-constructible provider again. A discarded conduit that was never enabled draws nothing. " +
        "Rhino reads the description of a custom object before the document holds it, and the base description needs the document object.");

    public static readonly DiagnosticDescriptor TypeBeforeResolver = Create(
        "TRH0113", HostCategory,
        "RhinoCommon used in the method that starts its resolver",
        "`{0}` needs RhinoCommon before `{1}` can resolve it, move the RhinoCommon code to a method called afterwards",
        "Rhino.Inside loads RhinoCommon from the installed Rhino through a handler `Resolver.Initialize` registers. The runtime compiles a whole method body " +
        "before it runs, so a body that initializes the resolver, itself or through a call, cannot use RhinoCommon members.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor EarlyPlugInIdentity = Create(
        "TRH0114", HostCategory,
        "Read plug-in identity after construction",
        "Rhino assigns `{0}` after construction, use `OnLoad` or the type's assembly metadata",
        "During construction the current plug-in's ID is empty and its host metadata references are unset.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor PlugInEntry = Create(
        "TRH0115", HostCategory,
        "Expose one constructible Rhino plug-in with the declared assembly identity",
        "Rhino plug-in discovery is unreliable because {0}",
        "A Rhino entry assembly needs one exported, concrete, closed plug-in with a public parameterless constructor and a matching nonempty assembly GUID.",
        [WellKnownDiagnosticTags.CompilationEnd]);
}
