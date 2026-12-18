extern alias rhino;

using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RegistrationTests {
    private static readonly RuleHost s_code = new();

    private static readonly rhino::Taraz.Analyzers.RuleHost s_rhino = new();

    private static readonly DiagnosticDescriptor[] s_rules = [.. s_code.SupportedDiagnostics, .. s_rhino.SupportedDiagnostics];

    [Fact]
    public void RuleIdsAreUniqueAcrossInstalledAnalyzers() {
        Assert.NotEmpty(s_rules);
        Assert.Distinct(s_rules.Select(static rule => rule.Id), StringComparer.Ordinal);
    }

    [Fact]
    public void EveryRuleHasItsPage()
        => Assert.Empty(s_rules.Where(static rule => !File.Exists(Page(rule))).Select(static rule => rule.HelpLinkUri));

    [Fact]
    public async Task HostsResolveEveryId() {
        Compilation packages = await ReferencedAsync();
        Host code = new(packages, new([]), s_code.SupportedDiagnostics);
        rhino::Taraz.Analyzers.Host rhino = new(packages, new([]), s_rhino.SupportedDiagnostics);

        Assert.NotEmpty(s_code.Sources.SelectMany(source => source.Rules(code, TestContext.Current.CancellationToken)).ToImmutableArray());
        Assert.NotEmpty(s_rhino.Sources.SelectMany(source => source.Rules(rhino, TestContext.Current.CancellationToken)).ToImmutableArray());
        Assert.Empty(code.Missing);
        Assert.Empty(rhino.Missing);
    }

    [Fact]
    public async Task TemplatesCompileUnderTheirOwnImports() {
        Compilation packages = await ReferencedAsync();
        Compilation[] templates = [
            TemplateRows.Compiled(new(packages, new([]), []), TestContext.Current.CancellationToken),
            rhino::Taraz.Analyzers.TemplateRows.Compiled(new(packages, new([]), []), TestContext.Current.CancellationToken),
        ];

        Assert.Equal(
            new[] { typeof(Host).Assembly, typeof(rhino::Taraz.Analyzers.Host).Assembly }
                .Select(static family => family.GetManifestResourceNames().Count(static name => name.EndsWith(".cs", StringComparison.Ordinal)) + 1),
            templates.Select(static compiled => compiled.SyntaxTrees.Count()));
        Assert.DoesNotContain(
            templates.SelectMany(static compiled => compiled.GetDiagnostics(TestContext.Current.CancellationToken)),
            static found => found.Severity is DiagnosticSeverity.Error);
    }

    [Fact]
    public async Task TemplateRowsMissingFromTheRuleTableAreRegistrationFaults() {
        Host host = new(await ReferencedAsync(), new([]), []);

        Assert.NotEmpty(new TemplateRule().Rules(host, TestContext.Current.CancellationToken).ToImmutableArray());
        Assert.Contains(Descriptors.s_fill.Id, host.Missing, StringComparer.Ordinal);
    }

    [Fact]
    public async Task ListedIdsResolve() {
        Host host = new(await ReferencedAsync(), new([]), [.. s_rules]);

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
                .. await AdditionalMetadataReferences.Runtime.ResolveAsync(LanguageNames.CSharp, TestContext.Current.CancellationToken),
                .. AdditionalMetadataReferences.Packages,
            ],
            options: new(OutputKind.DynamicallyLinkedLibrary));

    private static string Stated(string key)
        => Assert.IsType<string>(typeof(RegistrationTests).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>()
            .Single(data => string.Equals(data.Key, key, StringComparison.Ordinal)).Value);
}
