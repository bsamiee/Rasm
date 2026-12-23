using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string EtoCategory = "Eto";

    public static readonly DiagnosticDescriptor CachedInstance = Create(
        "TRH0501", EtoCategory,
        "Restyle only fonts you own",
        "`{0}` holds the shared font from `{1}`, create an owned font before changing its style",
        "Eto shares its cached fonts across controls. Grasshopper also shares the standard `Sans` and `Mono` fonts. Create an owned font before changing its style.");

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

    public static readonly DiagnosticDescriptor ModifiedKey = Create(
        "TRH0504", EtoCategory,
        "Compare a shortcut with the combined key data",
        "`{0}` leaves out modifier keys, so `{1}` never matches, compare `KeyData`",
        "`Key` holds the bits of `KeyData` under `Keys.KeyMask`, and `IsKeyDown` and `IsKeyUp` compare their first argument with it. A value holding a modifier " +
        "equals `KeyData` alone. Pass modifiers to `IsKeyDown` and `IsKeyUp` through their second argument.");

    public static readonly DiagnosticDescriptor UncheckedCapture = Create(
        "TRH0505", EtoCategory,
        "Mouse capture outcome lost after storing gesture state",
        "`{0}` can fail after `{1}` is set, handle refusal before relying on a mouse release",
        "An inactive input source or a control leaving its window can refuse mouse capture. Cancel the gesture on refusal or commit its state only on success.");
}
