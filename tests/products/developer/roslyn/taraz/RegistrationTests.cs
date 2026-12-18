using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Xunit;

namespace Taraz.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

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
                MetadataReferences.RepositoryRoot,
                .. new Uri(rule.HelpLinkUri).Segments.SkipWhile(static segment => !segment.Contains('@', StringComparison.Ordinal)).Skip(1),
            ])))
            .Select(static rule => rule.HelpLinkUri));

    [Fact]
    public async Task TemplatesCompileUnderTheirOwnImports() {
        Compilation templates = TemplateRows.Compile(new(await ReferencedAsync(), new([]), []), TestContext.Current.CancellationToken);

        Assert.Equal(
            typeof(CSharpCodeFix).Assembly.GetManifestResourceNames().Count(static name => name.EndsWith(".cs", StringComparison.Ordinal)) + 1,
            templates.SyntaxTrees.Count());
        Assert.DoesNotContain(templates.GetDiagnostics(TestContext.Current.CancellationToken), static diagnostic => diagnostic.Severity is DiagnosticSeverity.Error);
    }

    [Fact]
    public async Task TemplateRowsMissingFromTheRuleTableAreRegistrationFaults() {
        CompilationStart host = new(await ReferencedAsync(), new([]), []);

        Assert.NotEmpty(new TemplateRule().Actions(host, TestContext.Current.CancellationToken).ToImmutableArray());
        Assert.Contains(Descriptors.Fill.Id, host.Unresolved, StringComparer.Ordinal);
    }

    [Fact]
    public async Task ListedIdsResolve() {
        CompilationStart host = new(await ReferencedAsync(), new([]), [.. s_rules]);

        Assert.Empty(
            from directory in MetadataReferences.TableDirectories
            from list in Directory.EnumerateFiles(directory, "*.txt")
            from line in File.ReadLines(list)
            let id = line.Split(';')[0]
            where host.Members(id).IsEmpty
            select $"{Path.GetFileName(list)}: {id}");
    }

    private static async Task<Compilation> ReferencedAsync()
        => CSharpCompilation.Create(
            nameof(RegistrationTests),
            references: [
                .. await MetadataReferences.Runtime.ResolveAsync(LanguageNames.CSharp, TestContext.Current.CancellationToken),
                .. MetadataReferences.Packages,
            ],
            options: new(OutputKind.DynamicallyLinkedLibrary));
}
