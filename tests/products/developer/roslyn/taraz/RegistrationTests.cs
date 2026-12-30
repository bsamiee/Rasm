using System.Collections.Generic;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Taraz.CSharp;
using Taraz.Rhino;
using Xunit;

namespace Taraz.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RegistrationTests {
    private static readonly DiagnosticDescriptor[] s_rules = [.. MetadataReferences
        .DiagnosticAnalyzers([typeof(CSharpCodeFix).Assembly, typeof(RhinoCodeFix).Assembly])
        .SelectMany(static analyzer => analyzer.SupportedDiagnostics)];

    [Fact]
    public void RuleIdsAreUniqueAcrossInstalledAnalyzers() {
        Assert.NotEmpty(s_rules);
        Assert.Distinct(s_rules.Select(static rule => rule.Id), StringComparer.Ordinal);
    }

    [Fact]
    public void EveryRuleHasItsPage()
        => Assert.Empty(s_rules
            .Where(static rule => !File.Exists(Path.Join([
                AppContext.BaseDirectory,
                .. new Uri(rule.HelpLinkUri).Segments.SkipWhile(static segment => !segment.Contains('@', StringComparison.Ordinal)).Skip(1),
            ])))
            .Select(static rule => rule.HelpLinkUri));

    [Fact]
    public void TemplatesCompileUnderTheirOwnImports() {
        Compilation templates = TemplateRows.Compile(new(Referenced(), new([]), [])).Compilation;

        Assert.DoesNotContain(templates.GetDiagnostics(TestContext.Current.CancellationToken), static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error);
    }

    [Fact]
    public void TemplateRowsMissingFromTheRuleTableAreRegistrationFaults() {
        CompilationStart host = new(Referenced(), new([]), []);

        Assert.NotEmpty(new TemplateRule().Actions(host, TestContext.Current.CancellationToken).ToImmutableArray());
        Assert.Contains(Descriptors.Fill.Id, host.Unresolved, StringComparer.Ordinal);
    }

    [Fact]
    public void ListedIdsResolve() {
        CompilationStart host = new(Referenced(), new([]), [.. s_rules]);

        Assert.Empty(
            from assembly in new[] { typeof(CSharpCodeFix).Assembly, typeof(RhinoCodeFix).Assembly }
            from resource in assembly.GetManifestResourceNames()
            where resource.StartsWith("Tables/", StringComparison.Ordinal) && resource.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
            from id in TableIds(assembly, resource)
            where host.Members(id).IsEmpty
            select $"{resource}: {id}");
    }

    private static IEnumerable<string> TableIds(System.Reflection.Assembly assembly, string resource) {
        using Stream stream = assembly.GetManifestResourceStream(resource) ?? throw new InvalidDataException(resource);
        using StreamReader reader = new(stream);
        while (reader.ReadLine() is { } line) {
            string row = line.Trim();
            if (row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)) yield return row.Split(';')[0].Trim();
        }
    }

    private static CSharpCompilation Referenced()
        => CSharpCompilation.Create(
            nameof(RegistrationTests),
            references: [.. MetadataReferences.Runtime, .. MetadataReferences.Packages],
            options: new(OutputKind.DynamicallyLinkedLibrary));
}
