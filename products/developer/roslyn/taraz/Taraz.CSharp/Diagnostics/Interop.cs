using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string InteropCategory = "Interop";

    public static readonly DiagnosticDescriptor MissingAccessorTarget = Create(
        "TNET0701", InteropCategory,
        "`UnsafeAccessor` names a member its target does not have",
        "`{0}` names {1} `{2}`, and `{3}` in `{4}` has none with that shape, so its first call throws",
        "The accessor must match a member in the implementation assembly by kind, name, generic arity, parameters and return passing mode. " +
            "Reference assemblies can omit private members.");

    public static readonly DiagnosticDescriptor TypeNameText = Create(
        "TNET0702", InteropCategory,
        "Type name stored as text, store the type",
        "`{0}` stores a CLR type name in `{1}`, store the `Type` or value and render its name where a person reads it",
        "A record can hold the Type or the value itself across parameter forwarding, into methods returning it in an effect, option or sequence too. " +
            "Errors, exceptions and types a serializer writes keep a name, as their text leaves the process.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor StaticAppKitState = Create(
        "TNET0703", InteropCategory,
        "AppKit state built in a static initializer, build it on the main thread",
        "`{0}` builds AppKit state through `{1}` in a static initializer, which runs on whichever thread first touches its type, build it on the main thread where it is read",
        "A static initializer or constructor can run before NSApplication exists or off the main thread. Members marked `ThreadSafe` are left alone.");

    public static readonly DiagnosticDescriptor DesktopAfterSta = Create(
        "TNET0704", InteropCategory,
        "Desktop selected after COM creates a window",
        "Attach `{0}` to the new desktop before entering the single-threaded apartment",
        "Starting a thread in a single-threaded apartment gives it a hidden COM window. SetThreadDesktop cannot move a thread that owns a window to a different desktop.");
}
