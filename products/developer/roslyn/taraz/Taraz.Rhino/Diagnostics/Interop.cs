using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string InteropCategory = "Interop";

    public static readonly DiagnosticDescriptor UntestedResult = Create(
        "TRH0401", InteropCategory,
        "Handle the SDK failure result before using it",
        "`{0}` can return {2}, and `{1}` uses its result with no test, test that result first",
        "Some SDK methods and properties return null without a nullable annotation. Curve joins and Brep queries can return empty arrays, spatial searches can return a negative " +
        "index and mesh collapse can return a negative count. Check the result that reaches the dereference, subscript, allocation or argument.");

    public static readonly DiagnosticDescriptor IgnoredArgument = Create(
        "TRH0402", InteropCategory,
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
        "required input, hidden ones included. Use supported field types, write channels for output and leave borrowed native objects with their owner.");

    public static readonly DiagnosticDescriptor PrivatePointer = Create(
        "TRH0403", InteropCategory,
        "Use the public equivalent of a private host binding",
        "`{0}` depends on private host implementation, use `{1}`",
        "A public SDK operation can replace a private pointer, value read or native call when it preserves the requested access. Inspecting metadata, " +
        "requesting a writable reference and obtaining a const pointer have different contracts.");

    public static readonly DiagnosticDescriptor VariantCast = Create(
        "TRH0404", InteropCategory,
        "A render parameter needs a conversion before its type is tested or cast",
        "`{0}` can return an internal Rhino variant that `{1}` rejects, use a supported conversion",
        "The built-in render parameter readers return an internal object that implements `IConvertible`. A cast to the parameter's type throws, and an `as` " +
        "conversion or type pattern never matches. Handle missing values and use a supported conversion for the expected parameter type.");

    public static readonly DiagnosticDescriptor UnpassedOptions = Create(
        "TRH0405", InteropCategory,
        "File options set and never passed, pass them to the import or export",
        "`{0}` sets file options that no call receives, pass `{0}.ToDictionary()` to the import or export",
        "File options take effect through the dictionary an import or export receives. A call with the path alone never reads them.");

    public static readonly DiagnosticDescriptor AbsentHostRead = Create(
        "TRH0406", InteropCategory,
        "Rhino state read where the host may be absent",
        "`{0}` calls Rhino's native library on a path where `HostUtils.RunningInRhino` can be false, read it after that test succeeds",
        "`HostUtils.RunningInRhino` is false when a call into the native library fails, and the `RhinoApp` properties that read native state throw there. A body " +
        "that tests it also runs outside Rhino, so each of these reads needs the test to have succeeded first.");

    public static readonly DiagnosticDescriptor BannedSymbol = Create(
        "TRH0407", InteropCategory,
        "Banned Rhino or Grasshopper symbol used, use its replacement",
        "`{0}` is banned: {1}",
        "The symbol is listed in BannedSymbols.Rhino.txt with the reason and replacement.");
}
