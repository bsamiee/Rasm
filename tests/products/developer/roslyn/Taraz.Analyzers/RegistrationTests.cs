extern alias rhino;

using System.Collections.Generic;
using System.Reflection;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RegistrationTests {
    private const string CompilerTypes = "namespace System.Runtime.CompilerServices { internal interface IUnion { object? Value { get; } } }";

    private static readonly Assembly[] s_families = [typeof(Host).Assembly, typeof(rhino::Taraz.Analyzers.RuleHost).Assembly];

    private static readonly DiagnosticDescriptor[] s_rules = [
        .. from family in s_families
           from type in family.ExportedTypes
           where type.IsDefined(typeof(DiagnosticAnalyzerAttribute))
           from rule in Assert.IsType<DiagnosticAnalyzer>(Activator.CreateInstance(type), exactMatch: false).SupportedDiagnostics
           select rule,
    ];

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

        Assert.All(s_families, family => {
            Type declared = family.DefinedTypes.Single(static type => string.Equals(type.FullName, typeof(Host).FullName, StringComparison.Ordinal));
            object? host = Activator.CreateInstance(declared, packages, new AnalyzerOptions([]));
            object[] rules = [
                .. from source in family.DefinedTypes
                   where !source.IsAbstract && source.IsSubclassOf(typeof(AnalyzerReference)) && source.GetConstructor([]) is not null
                   from method in source.GetMethods(BindingFlags.Instance | BindingFlags.NonPublic)
                   where method.IsVirtual && method.GetParameters() is [{ ParameterType: var read }] && read.Equals(declared)
                   from rule in Assert.IsType<IEnumerable<object>>(method.Invoke(Activator.CreateInstance(source), [host]), exactMatch: false)
                   select rule,
            ];

            Assert.NotEmpty(rules);
            Assert.Empty(Assert.IsType<ImmutableArray<string>>(declared.GetProperty(nameof(Host.Missing), BindingFlags.Instance | BindingFlags.NonPublic)?.GetValue(host)));
        });
    }

    [Fact]
    public async Task ListedIdsResolve() {
        Compilation packages = await ReferencedAsync();

        Assert.Empty(
            from folder in s_rules.Select(static rule => Path.GetFullPath("../../buildTransitive", Page(rule))).Distinct(StringComparer.Ordinal)
            from list in Directory.EnumerateFiles(folder, "*.txt")
            from line in File.ReadLines(list)
            let id = line.Split(';')[0]
            where DocumentationCommentId.GetSymbolsForDeclarationId(id, packages).IsEmpty
            select $"{Path.GetFileName(list)}: {id}");
    }

    private static string Page(DiagnosticDescriptor rule)
        => Path.Join([Stated("RepositoryRoot"), .. new Uri(rule.HelpLinkUri).Segments.SkipWhile(static segment => !segment.Contains('@', StringComparison.Ordinal)).Skip(1)]);

    private static async Task<Compilation> ReferencedAsync()
        => CSharpCompilation.Create(
            nameof(RegistrationTests),
            [CSharpSyntaxTree.ParseText(CompilerTypes, cancellationToken: TestContext.Current.CancellationToken)],
            [
                .. await AdditionalMetadataReferences.Framework.ResolveAsync(LanguageNames.CSharp, TestContext.Current.CancellationToken),
                .. AdditionalMetadataReferences.Packages,
                MetadataReference.CreateFromFile(Stated("PlatformReference")),
            ]);

    private static string Stated(string key)
        => Assert.IsType<string>(typeof(RegistrationTests).Assembly.GetCustomAttributes<AssemblyMetadataAttribute>().Single(data => string.Equals(data.Key, key, StringComparison.Ordinal)).Value);
}
