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

internal sealed class Host(Compilation compilation, AnalyzerOptions options, ImmutableArray<DiagnosticDescriptor> described) {
    private readonly ConcurrentDictionary<string, ImmutableArray<ISymbol>> _resolved = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<string, DiagnosticDescriptor?> _described = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private readonly ConditionalWeakTable<ControlFlowGraph, Flow.Graph> _flows = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation Whole
        => Table(static host => CSharpCompilation.Create(
            host.Compilation.AssemblyName, references: host.Compilation.References,
            options: new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All)));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Missing
        => [
            .. _resolved.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_described.Where(static row => row.Value is null).Select(static row => row.Key))
                .OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id)
        => _described.GetOrAdd(id, held => described.FirstOrDefault(rule => string.Equals(rule.Id, held, StringComparison.Ordinal)));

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

    internal IEnumerable<ImmutableArray<string>> Listed(string prefix, CancellationToken token)
        => from file in Options.AdditionalFiles
           let name = Path.GetFileName(file.Path)
           where name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
           from line in file.GetText(token)?.Lines ?? Enumerable.Empty<TextLine>()
           let row = line.ToString().Trim()
           where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
           select row.Split(';').Select(static field => field.Trim()).ToImmutableArray();

    internal bool Defined(IMethodSymbol method, CancellationToken token)
        => Table(host => new DefinedOutputs(host, token)).Methods is { IsEmpty: false } methods && Fulfilled(method).Any(member => methods.Contains(Declaration(member)));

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

    internal bool Reports(DiagnosticDescriptor rule, CancellationToken token) {
        SyntaxTreeOptionsProvider? trees = Compilation.Options.SyntaxTreeOptionsProvider;
        bool Shown(ReportDiagnostic stated) => stated is ReportDiagnostic.Default ? rule.IsEnabledByDefault : stated is not ReportDiagnostic.Suppress;
        bool Stated(SyntaxTree tree) => trees is not null && trees.TryGetDiagnosticValue(tree, rule.Id, token, out ReportDiagnostic held) && Shown(held);
        return Compilation.Options.SpecificDiagnosticOptions.TryGetValue(rule.Id, out ReportDiagnostic named) && named is not ReportDiagnostic.Default
            ? Shown(named)
            : Shown(trees is not null && trees.TryGetGlobalDiagnosticValue(rule.Id, token, out ReportDiagnostic shared) ? shared : ReportDiagnostic.Default)
                || Compilation.SyntaxTrees.Any(Stated);
    }

    // --- [FLOW]

    internal Flow Flow(IOperation within, ControlFlowGraph root, CancellationToken token) => new Flow(_flows.GetValue(root, static graph => new(graph)), token).Holding(within);

    // --- [TABLES]

    private sealed class DefinedOutputs(Host host, CancellationToken token) {
        internal ImmutableHashSet<ISymbol> Methods { get; } = host.Members([.. host.Listed("DefinedOutputs", token).Select(static row => row[0])])
            .Select(static member => Declaration(member)).ToImmutableHashSet(SymbolEqualityComparer.Default);
    }
}
