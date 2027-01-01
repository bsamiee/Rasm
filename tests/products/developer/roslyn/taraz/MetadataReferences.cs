using System.Collections.Generic;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Thinktecture.CodeAnalysis.SmartEnums;

namespace Taraz.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class MetadataReferences {
    internal static string TargetFramework { get; } = typeof(MetadataReferences).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
        .Single(static attribute => string.Equals(attribute.Key, nameof(TargetFramework), StringComparison.Ordinal)).Value ?? throw new InvalidDataException(nameof(TargetFramework));
    private static ImmutableArray<MetadataReference> Framework { get; } = References(nameof(Framework));
    internal static ImmutableArray<MetadataReference> Standard { get; } = References(nameof(Standard));
    internal static ImmutableArray<MetadataReference> Runtime { get; } = References(nameof(Runtime));
    internal static ImmutableArray<MetadataReference> Packages { get; } = References(nameof(Packages));
    internal static ImmutableArray<MetadataReference> Default { get; } = [.. Framework, .. Packages];

    internal static ImmutableArray<DiagnosticAnalyzer> Analyzers { get; } = [.. DiagnosticAnalyzers(Files(nameof(Analyzers)).Select(Assembly.LoadFrom))];

    internal static ImmutableArray<Type> Generators { get; } = [.. typeof(SmartEnumSourceGenerator).Assembly.GetExportedTypes()
        .Where(static type => type.IsDefined(typeof(GeneratorAttribute), inherit: false))];

    internal static IEnumerable<DiagnosticAnalyzer> DiagnosticAnalyzers(IEnumerable<Assembly> assemblies)
        => assemblies
            .SelectMany(static assembly => assembly.GetExportedTypes())
            .Where(static type => !type.IsAbstract && type.IsDefined(typeof(DiagnosticAnalyzerAttribute), inherit: false))
            .Select(Activator.CreateInstance)
            .OfType<DiagnosticAnalyzer>();

    private static IEnumerable<string> Files(string group)
        => Directory.EnumerateFiles(Path.Join(AppContext.BaseDirectory, "Fixtures", group), "*.dll").Order(StringComparer.Ordinal);

    private static ImmutableArray<MetadataReference> References(string group)
        => [.. Files(group).Select(static path => MetadataReference.CreateFromFile(path))];
}
