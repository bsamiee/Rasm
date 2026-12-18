using System.Collections.Generic;
using System.Reflection;
using System.Runtime.Loader;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Thinktecture.CodeAnalysis.SmartEnums;

namespace Taraz.Tests;

public static class MetadataReferences {
    private static readonly FrozenDictionary<string, string> s_metadata = toSeq(typeof(MetadataReferences).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
        .Choose(static attribute => Optional(attribute.Value).Map(value => (attribute.Key, Value: value)))
        .ToFrozenDictionary(static entry => entry.Key, static entry => entry.Value, StringComparer.Ordinal);

    public static string RepositoryRoot => s_metadata[nameof(RepositoryRoot)];

    public static ReferenceAssemblies Framework { get; } = ReferencePack(s_metadata["TargetingPack"]);

    public static ReferenceAssemblies Runtime { get; } = ReferencePack(s_metadata["RuntimePack"]);

    public static ImmutableArray<MetadataReference> Packages { get; } = [.. s_metadata
        .Where(static entry => entry.Key.StartsWith("AdditionalReference.", StringComparison.Ordinal))
        .Select(static entry => MetadataReference.CreateFromFile(entry.Value))];

    public static ImmutableArray<DiagnosticAnalyzer> Analyzers { get; } = [.. DiagnosticAnalyzers([.. s_metadata
        .Where(static entry => entry.Key.StartsWith("AdditionalAnalyzer.", StringComparison.Ordinal))
        .Select(static entry => AssemblyLoadContext.Default.LoadFromAssemblyPath(entry.Value))])];

    public static ImmutableArray<Type> Generators { get; } = [.. typeof(SmartEnumSourceGenerator).Assembly.GetExportedTypes()
        .Where(static type => type.IsDefined(typeof(GeneratorAttribute), inherit: false))];

    public static ImmutableArray<string> TableDirectories { get; } = [.. s_metadata
        .Where(static entry => entry.Key.StartsWith("TableDirectory.", StringComparison.Ordinal))
        .Select(static entry => entry.Value)];

    public static (string Path, string Content) Table(Assembly assembly, string fileName) {
        string path = Path.Join(s_metadata[$"TableDirectory.{assembly.GetName().Name}"], fileName);
        return (path, File.ReadAllText(path));
    }

    internal static IEnumerable<DiagnosticAnalyzer> DiagnosticAnalyzers(IEnumerable<Assembly> assemblies)
        => assemblies
            .SelectMany(static assembly => assembly.GetExportedTypes())
            .Where(static type => !type.IsAbstract && type.IsDefined(typeof(DiagnosticAnalyzerAttribute), inherit: false))
            .Select(Activator.CreateInstance)
            .OfType<DiagnosticAnalyzer>();

    private static ReferenceAssemblies ReferencePack(string spec)
        => spec.Split('|') is [var package, var version, var framework]
            ? new(framework, new PackageIdentity(package, version), Path.Combine("ref", framework))
            : throw new InvalidDataException(spec);
}
