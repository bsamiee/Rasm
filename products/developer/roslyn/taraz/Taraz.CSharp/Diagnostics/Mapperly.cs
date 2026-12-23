using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string MapperlyCategory = "Mapperly";

    public static readonly DiagnosticDescriptor MemberPathMapping = Create(
        "TNET1201", MapperlyCategory,
        "Mapping method returns a source member path, map the property",
        "Mapping method returns source member path `{0}`, state that full source path on the generated mapping through `MapProperty`",
        "Mapperly can map a source path directly when every segment participates in mapping and the projection preserves nullability and conversion policy.",
        [Fixable]);

    public static readonly DiagnosticDescriptor WrappedMappingResult = Create(
        "TNET1202", MapperlyCategory,
        "Mapping method holds a failure, map success types",
        "Mapping method {0}, {1}",
        "Taking or returning a result, running an effect, unwrapping a result or throwing inside a mapping combines data conversion with failure handling.");

    public static readonly DiagnosticDescriptor RedundantMemberMapping = Create(
        "TNET1203", MapperlyCategory,
        "Explicit property mapping repeats its mapper's naming strategy",
        "Mapperly already maps `{0}` to `{1}` by name, delete the explicit mapping",
        "MapProperty repeats the configured mapping when a readable source and writable target already match under the active naming strategy and no conversion option intervenes.",
        [Fixable]);
}
