using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Thinktecture.CodeAnalysis.SmartEnums;

namespace Taraz.Analyzers.Tests.Verifiers;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class AdditionalMetadataReferences {
    private static readonly FrozenDictionary<string, string> s_stated = toSeq(typeof(AdditionalMetadataReferences).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>())
        .Choose(static held => Optional(held.Value).Map(value => (held.Key, Value: value)))
        .ToFrozenDictionary(static held => held.Key, static held => held.Value, StringComparer.Ordinal);

    private static readonly string[] s_targetingPack = s_stated["TargetingPack"].Split('|');

    public static ReferenceAssemblies Framework { get; } = new(s_targetingPack[2], new PackageIdentity(s_targetingPack[0], s_targetingPack[1]), Path.Combine("ref", s_targetingPack[2]));

    public static ImmutableArray<MetadataReference> Packages { get; } = [.. s_stated
        .Where(static reference => reference.Key.StartsWith("AdditionalReference.", StringComparison.Ordinal))
        .Select(static reference => MetadataReference.CreateFromFile(reference.Value))];

    public static ImmutableArray<Type> Generators { get; } = [.. typeof(SmartEnumSourceGenerator).Assembly.GetExportedTypes()
        .Where(static type => type.IsDefined(typeof(GeneratorAttribute), inherit: false))];

    public static ImmutableArray<MetadataReference> Without(Assembly assembly)
        => Packages.Remove(Packages.Single(reference => string.Equals(Path.GetFileName(reference.Display), assembly.ManifestModule.Name, StringComparison.Ordinal)));

    internal static void Configure(AnalyzerTest<DefaultVerifier> test) {
        test.ReferenceAssemblies = Framework;
        test.DisabledDiagnostics.AddRange(["CS1701", "CS1702"]);
        test.TestState.DocumentationMode = DocumentationMode.Parse;
        test.CompilerDiagnostics = CompilerDiagnostics.Warnings;
    }

    internal static Solution AddPackages(Solution solution, ImmutableArray<MetadataReference> packages) =>
        packages.IsEmpty
            ? solution
            : solution.ProjectIds.Aggregate(solution, (current, id) => current.AddMetadataReferences(id, packages));
}
