using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class CompilationStart(Compilation compilation, AnalyzerOptions options, ImmutableArray<DiagnosticDescriptor> described) {
    private readonly ConcurrentDictionary<string, ImmutableArray<ISymbol>> _resolved = new(StringComparer.Ordinal);

    private readonly ImmutableDictionary<string, DiagnosticDescriptor> _rules = described.ToImmutableDictionary(static rule => rule.Id, StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private ImmutableHashSet<string> _unknown = ImmutableHashSet.Create<string>(StringComparer.Ordinal);

    private readonly ConditionalWeakTable<ControlFlowGraph, DataFlow.Graph> _flows = new();

    private readonly ConcurrentDictionary<SyntaxTree, SemanticModel> _models = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation Whole
        => Table(static host => CSharpCompilation.Create(
            host.Compilation.AssemblyName, references: host.Compilation.References,
            options: new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All)));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [.. _resolved.Where(static row => row.Value.IsEmpty).Select(static row => row.Key).Concat(_unknown).OrderBy(static id => id, StringComparer.Ordinal)];

    internal DiagnosticDescriptor? Descriptor(string id) {
        if (_rules.TryGetValue(id, out DiagnosticDescriptor? rule)) return rule;
        ImmutableInterlocked.Update(ref _unknown, static (held, key) => held.Add(key), id);
        return null;
    }

    internal INamedTypeSymbol? Type(string id) => Resolved(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Resolved(id))];

    internal T Table<T>(Func<CompilationStart, T> build) where T : class {
        if (_tables.TryGetValue(typeof(T), out object? cached)) return (T)cached;
        lock (_tables) return (T)_tables.GetOrAdd(typeof(T), _ => build(this));
    }

    private ImmutableArray<ISymbol> Resolved(string id) => _resolved.GetOrAdd(id, Found);

    private ImmutableArray<ISymbol> Found(string id) {
        int dot = id.LastIndexOf('.');
        if (dot <= 2 || !id.StartsWith("O:", StringComparison.Ordinal)) return Visible(id);

        string name = id[(dot + 1)..].Replace('#', '.');
        return [
            .. Resolved($"T:{id[2..dot]}").OfType<INamedTypeSymbol>()
                .SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                .SelectMany(owner => owner.GetMembers(name)).Where(static member => member is IMethodSymbol or IPropertySymbol),
        ];
    }

    private ImmutableArray<ISymbol> Visible(string id) {
        ImmutableArray<ISymbol> found = DocumentationCommentId.GetSymbolsForDeclarationId(id, Compilation);
        ImmutableArray<ISymbol> visible = found.RemoveAll(symbol => (symbol as INamedTypeSymbol ?? symbol.ContainingType) is { } owner
            && !Compilation.IsSymbolAccessibleWithin(owner, Compilation.Assembly));
        return visible.IsEmpty ? found : visible;
    }

    // --- [FLOW]

    internal DataFlow Flow(IOperation within, ControlFlowGraph root, CancellationToken token) => new DataFlow(_flows.GetValue(root, static graph => new(graph)), token).Holding(within);

    internal SemanticModel Model(SyntaxTree tree) => _models.GetOrAdd(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token) => Model(node.SyntaxTree).GetOperation(node, token);
}
