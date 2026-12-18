using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Xunit;

namespace Taraz.Analyzers.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RegistrationTests {
    private static readonly DiagnosticDescriptor[] s_rules = [.. new[] { typeof(CSharpCodeFix).Assembly, typeof(RhinoCodeFix).Assembly }
        .SelectMany(static assembly => assembly.GetExportedTypes())
        .Where(static type => !type.IsAbstract && type.IsDefined(typeof(DiagnosticAnalyzerAttribute), inherit: false))
        .Select(Activator.CreateInstance)
        .OfType<DiagnosticAnalyzer>()
        .SelectMany(static analyzer => analyzer.SupportedDiagnostics)];

    [Fact]
    public void RuleIdsAreUniqueAcrossInstalledAnalyzers() {
        Assert.NotEmpty(s_rules);
        Assert.Distinct(s_rules.Select(static rule => rule.Id), StringComparer.Ordinal);
    }

    [Fact]
    public void EveryRuleHasItsPage()
        => Assert.Empty(s_rules.Where(static rule => !File.Exists(Page(rule))).Select(static rule => rule.HelpLinkUri));

    [Fact]
    public async Task TemplatesCompileUnderTheirOwnImports() {
        Compilation templates = TemplateRows.Compiled(new(await ReferencedAsync(), new([]), []), TestContext.Current.CancellationToken);

        Assert.Equal(
            typeof(CSharpCodeFix).Assembly.GetManifestResourceNames().Count(static name => name.EndsWith(".cs", StringComparison.Ordinal)) + 1,
            templates.SyntaxTrees.Count());
        Assert.DoesNotContain(templates.GetDiagnostics(TestContext.Current.CancellationToken), static found => found.Severity is DiagnosticSeverity.Error);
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
            from folder in s_rules.Select(static rule => Path.GetFullPath("../../buildTransitive", Page(rule))).Distinct(StringComparer.Ordinal)
            from list in Directory.EnumerateFiles(folder, "*.txt")
            from line in File.ReadLines(list)
            let id = line.Split(';')[0]
            where host.Members(id).IsEmpty
            select $"{Path.GetFileName(list)}: {id}");
    }

    private static string Page(DiagnosticDescriptor rule)
        => Path.Join([Stated("RepositoryRoot"), .. new Uri(rule.HelpLinkUri).Segments.SkipWhile(static segment => !segment.Contains('@', StringComparison.Ordinal)).Skip(1)]);

    private static async Task<Compilation> ReferencedAsync()
        => CSharpCompilation.Create(
            nameof(RegistrationTests),
            references: [
                .. await MetadataReferences.Runtime.ResolveAsync(LanguageNames.CSharp, TestContext.Current.CancellationToken),
                .. MetadataReferences.Packages,
            ],
            options: new(OutputKind.DynamicallyLinkedLibrary));

    private static string Stated(string key)
        => Assert.IsType<string>(typeof(RegistrationTests).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
            .Single(data => string.Equals(data.Key, key, StringComparison.Ordinal)).Value);
}
