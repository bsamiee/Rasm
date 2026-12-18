using System.Reflection;
using System.Runtime.Loader;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Testing;
using Thinktecture.CodeAnalysis.SmartEnums;

namespace Taraz.Analyzers.Tests.Verifiers;

public static class AdditionalMetadataReferences {
    private static readonly FrozenDictionary<string, string> s_stated = toSeq(typeof(AdditionalMetadataReferences).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
        .Choose(static held => Optional(held.Value).Map(value => (held.Key, Value: value)))
        .ToFrozenDictionary(static held => held.Key, static held => held.Value, StringComparer.Ordinal);

    internal static string RepositoryRoot => s_stated[nameof(RepositoryRoot)];

    public static ReferenceAssemblies Framework { get; } = Pack(s_stated["TargetingPack"]);

    public static ReferenceAssemblies Runtime { get; } = Pack(s_stated["RuntimePack"]);

    public static ImmutableArray<MetadataReference> Packages { get; } = [.. s_stated
        .Where(static reference => reference.Key.StartsWith("AdditionalReference.", StringComparison.Ordinal))
        .Select(static reference => MetadataReference.CreateFromFile(reference.Value))];

    public static ImmutableArray<DiagnosticAnalyzer> Analyzers { get; } = [.. s_stated
        .Where(static analyzer => analyzer.Key.StartsWith("AdditionalAnalyzer.", StringComparison.Ordinal))
        .SelectMany(static analyzer => AssemblyLoadContext.Default.LoadFromAssemblyPath(analyzer.Value).GetExportedTypes())
        .Where(static type => !type.IsAbstract && type.IsDefined(typeof(DiagnosticAnalyzerAttribute), inherit: false))
        .Select(Activator.CreateInstance)
        .OfType<DiagnosticAnalyzer>()];

    public static ImmutableArray<Type> Generators { get; } = [.. typeof(SmartEnumSourceGenerator).Assembly.GetExportedTypes()
        .Where(static type => type.IsDefined(typeof(GeneratorAttribute), inherit: false))];

    private static ReferenceAssemblies Pack(string stated)
        => stated.Split('|') is [var package, var version, var framework]
            ? new(framework, new PackageIdentity(package, version), Path.Combine("ref", framework))
            : throw new InvalidDataException(stated);

    public static ImmutableArray<MetadataReference> Without(Assembly assembly)
        => Packages.Remove(Packages.Single(reference => string.Equals(Path.GetFileName(reference.Display), assembly.ManifestModule.Name, StringComparison.Ordinal)));
}
