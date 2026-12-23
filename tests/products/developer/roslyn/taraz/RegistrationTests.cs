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
        Compilation templates = TemplateRows.Compile(new(Referenced(), new([]), []), TestContext.Current.CancellationToken);

        Assert.Equal(
            typeof(CSharpCodeFix).Assembly.GetManifestResourceNames().Count(static name => name.EndsWith(".cs", StringComparison.Ordinal)) + 1,
            templates.SyntaxTrees.Count());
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
            from directory in MetadataReferences.TableDirectories
            from list in Directory.EnumerateFiles(directory, "*.txt")
            from line in File.ReadLines(list)
            let id = line.Split(';')[0]
            where host.Members(id).IsEmpty
            select $"{Path.GetFileName(list)}: {id}");
    }

    private static CSharpCompilation Referenced()
        => CSharpCompilation.Create(
            nameof(RegistrationTests),
            references: [.. MetadataReferences.Runtime, .. MetadataReferences.Packages],
            options: new(OutputKind.DynamicallyLinkedLibrary));
}
