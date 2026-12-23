using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string EtoCategory = "Eto";

    public static readonly DiagnosticDescriptor BackgroundControl = Create(
        "TRH0502", EtoCategory,
        "Dispatch worker access to UI members",
        "`{1}` can run `{0}` on a worker, dispatch the access to the UI thread",
        "Pool callbacks, threads, timers, parallel loops, tasks on the default scheduler and code after `ConfigureAwait(false)` can reach UI members or " +
        "`RhinoDoc.RuntimeData` from a worker. A watcher that includes headless documents can also run there. A UI dispatch protects the access, and so does a " +
        "main-thread guard until the next `ConfigureAwait(false)`.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor PlatformTwin = Create(
        "TRH0503", EtoCategory,
        "Platform behavior written by hand, call the Grasshopper member",
        "`{0}` misses what `{1}` handles, call `{1}`, as {2}",
        "`HasCommand` and `IsControl` implement specific platform modifier selections. A physical Control key test can be intentional. " +
        "Measure Grasshopper fonts in logical pixels and schedule redraws through Grasshopper during a solution.");
}
