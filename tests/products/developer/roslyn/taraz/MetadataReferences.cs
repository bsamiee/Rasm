using System.Collections.Generic;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Thinktecture.CodeAnalysis.SmartEnums;

namespace Taraz.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

public static class MetadataReferences {
    private static string Metadata(string key) => typeof(MetadataReferences).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
        .Single(attribute => string.Equals(attribute.Key, key, StringComparison.Ordinal)).Value ?? throw new InvalidDataException(key);

    public static string TargetFramework { get; } = Metadata(nameof(TargetFramework));

    public static ImmutableArray<MetadataReference> Framework { get; } = References(nameof(Framework));

    public static ImmutableArray<MetadataReference> Standard { get; } = References(nameof(Standard));

    public static ImmutableArray<MetadataReference> Runtime { get; } = References(nameof(Runtime));

    public static ImmutableArray<MetadataReference> Packages { get; } = References(nameof(Packages));

    public static ImmutableArray<MetadataReference> Default { get; } = [.. Framework, .. Packages];

    public static ImmutableArray<DiagnosticAnalyzer> Analyzers { get; } = [.. DiagnosticAnalyzers(Files(nameof(Analyzers)).Select(Assembly.LoadFrom))];

    public static ImmutableArray<Type> Generators { get; } = [.. typeof(SmartEnumSourceGenerator).Assembly.GetExportedTypes()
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
