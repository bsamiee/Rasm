using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Host(Compilation compilation, AnalyzerOptions options) {
    private readonly ConcurrentDictionary<string, ImmutableArray<ISymbol>> _resolved = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private readonly ConditionalWeakTable<ControlFlowGraph, Flow> _flows = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation Whole
        => Table(static host => CSharpCompilation.Create(
            host.Compilation.AssemblyName, references: host.Compilation.References,
            options: new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All)));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Missing
        => [.. _resolved.Where(static row => row.Value.IsEmpty).Select(static row => row.Key).OrderBy(static id => id, StringComparer.Ordinal)];

    internal INamedTypeSymbol? Type(string id) => Resolved(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Resolved(id))];

    internal T Table<T>(Func<Host, T> build) where T : class => (T)_tables.GetOrAdd(typeof(T), _ => build(this));

    internal ImmutableArray<ISymbol> Releases
        => field.IsDefault
            ? field = Members([
                .. Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("taraz.release_members", out string? stated)
                    ? stated.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static id => id.Trim())
                    : [],
            ])
            : field;

    internal bool Defined(IMethodSymbol method)
        => Table(static host => new DefinedOutputs(host)).Methods is { IsEmpty: false } methods && Fulfilled(method).Any(member => methods.Contains(Declaration(member)));

    private ImmutableArray<ISymbol> Resolved(string id) => _resolved.GetOrAdd(id, Found);

    private ImmutableArray<ISymbol> Found(string id) {
        int dot = id.LastIndexOf('.');
        return dot > 0 && id.StartsWith("O:", StringComparison.Ordinal)
            ? [
                .. Visible($"T:{id[2..dot]}").OfType<INamedTypeSymbol>()
                    .SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                    .SelectMany(owner => owner.GetMembers(id[(dot + 1)..].Replace('#', '.'))).OfType<IMethodSymbol>(),
            ]
            : Visible(id);
    }

    private ImmutableArray<ISymbol> Visible(string id) {
        ImmutableArray<ISymbol> found = DocumentationCommentId.GetSymbolsForDeclarationId(id, Compilation);
        ImmutableArray<ISymbol> visible = found.RemoveAll(symbol => (symbol as INamedTypeSymbol ?? symbol.ContainingType) is { } owner
            && !Compilation.IsSymbolAccessibleWithin(owner, Compilation.Assembly));
        return visible.IsEmpty ? found : visible;
    }

    // --- [REPORTS]

    internal bool Reports(DiagnosticDescriptor rule) {
        SyntaxTreeOptionsProvider? trees = Compilation.Options.SyntaxTreeOptionsProvider;
        bool Shown(ReportDiagnostic stated) => stated is ReportDiagnostic.Default ? rule.IsEnabledByDefault : stated is not ReportDiagnostic.Suppress;
        bool Stated(SyntaxTree tree) => trees is not null && trees.TryGetDiagnosticValue(tree, rule.Id, CancellationToken.None, out ReportDiagnostic held) && Shown(held);
        return Compilation.Options.SpecificDiagnosticOptions.TryGetValue(rule.Id, out ReportDiagnostic named) && named is not ReportDiagnostic.Default
            ? Shown(named)
            : Shown(trees is not null && trees.TryGetGlobalDiagnosticValue(rule.Id, CancellationToken.None, out ReportDiagnostic shared) ? shared : ReportDiagnostic.Default)
                || Compilation.SyntaxTrees.Any(Stated);
    }

    // --- [FLOW]

    internal Flow Flow(IOperation within, ControlFlowGraph root) => _flows.GetValue(root, static graph => new(graph)).Holding(within);

    // --- [TABLES]

    private sealed record DefinedOutputs(Host Host) {
        internal ImmutableHashSet<ISymbol> Methods { get; } = Host.Members([
            .. from file in Host.Options.AdditionalFiles
               let name = Path.GetFileName(file.Path)
               where name.StartsWith("DefinedOutputs", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
               from line in file.GetText(CancellationToken.None)?.Lines ?? Enumerable.Empty<TextLine>()
               let id = line.ToString().Split(';')[0].Trim()
               where id.Length > 0 && !id.StartsWith("//", StringComparison.Ordinal)
               select id,
        ]).Select(static member => Declaration(member)).ToImmutableHashSet(SymbolEqualityComparer.Default);
    }
}
