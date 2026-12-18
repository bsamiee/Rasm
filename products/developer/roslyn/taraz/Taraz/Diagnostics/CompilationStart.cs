using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed partial class CompilationStart(Compilation compilation, AnalyzerOptions options, ImmutableArray<DiagnosticDescriptor> descriptors) {
    private readonly ConcurrentDictionary<string, ImmutableArray<ISymbol>> _symbols = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<string, DiagnosticDescriptor?> _descriptors = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private readonly ConditionalWeakTable<ControlFlowGraph, DataFlow.Graph> _graphs = new();

    private readonly ConcurrentDictionary<SyntaxTree, SemanticModel> _models = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation AllMetadata
        => Table(static host => CSharpCompilation.Create(
            host.Compilation.AssemblyName, references: host.Compilation.References,
            options: new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All)));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [
            .. _symbols.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_descriptors.Where(static row => row.Value is null).Select(static row => row.Key)).OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id) => _descriptors.GetOrAdd(id, key => descriptors.FirstOrDefault(descriptor => string.Equals(descriptor.Id, key, StringComparison.Ordinal)));

    internal INamedTypeSymbol? Type(string id) => Symbols(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Symbols(id))];

    internal T Table<T>(Func<CompilationStart, T> build) where T : class => (T)_tables.GetOrAdd(typeof(T), _ => build(this));

    private ImmutableArray<ISymbol> Symbols(string id) => _symbols.GetOrAdd(id, Resolve);

    private ImmutableArray<ISymbol> Resolve(string id)
        => id.StartsWith("O:", StringComparison.Ordinal) && id.LastIndexOf('.') is > 2 and var dot
            ? [
                .. Symbols($"T:{id[2..dot]}").OfType<INamedTypeSymbol>()
                    .SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                    .SelectMany(owner => owner.GetMembers(id[(dot + 1)..].Replace('#', '.'))).Where(static member => member is IMethodSymbol or IPropertySymbol),
            ]
            : PreferAccessible(DocumentationCommentId.GetSymbolsForDeclarationId(id, Compilation));

    private ImmutableArray<ISymbol> PreferAccessible(ImmutableArray<ISymbol> symbols)
        => symbols.RemoveAll(symbol => (symbol as INamedTypeSymbol ?? symbol.ContainingType) is { } owner && !Compilation.IsSymbolAccessibleWithin(owner, Compilation.Assembly))
            is { IsEmpty: false } accessible ? accessible : symbols;

    // --- [FLOW]

    internal DataFlow Flow(IOperation operation, ControlFlowGraph root, CancellationToken token) => new DataFlow(_graphs.GetValue(root, static graph => new(graph)), token).Containing(operation);

    internal SemanticModel Model(SyntaxTree tree) => _models.GetOrAdd(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token) => Model(node.SyntaxTree).GetOperation(node, token);
}
