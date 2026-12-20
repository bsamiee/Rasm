using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum MemberRole {
    NewResource,
    OwnedOutput,
    ConditionalOwner,
    OptionalDisposal,
    SharedInstance,
    ContentEquality,
    FilledOutput,
    Cleanup,
    UiDispatch,
    ParallelLoop,
    ReceiverEdit,
    ScopedLifetime,
    ProcessLifetime,
    ImageEncoder,
    ImageDecoder,
    PngFormat,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CompilationStart(Compilation compilation, AnalyzerOptions options, ImmutableArray<DiagnosticDescriptor> descriptors) {
    private static readonly ConditionalWeakTable<Compilation, ConditionalWeakTable<AnalyzerOptions, Catalog>> s_catalogs = new();

    private readonly Catalog _catalog = GetCatalog(compilation, options);

    private readonly ConcurrentDictionary<string, DiagnosticDescriptor?> _descriptors = new(StringComparer.Ordinal);

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation AllMetadata => _catalog.AllMetadata;

    internal static CompilationStart For(Compilation compilation, AnalyzerOptions options) => GetCatalog(compilation, options).Host;

    private static Catalog GetCatalog(Compilation compilation, AnalyzerOptions options)
        => s_catalogs.GetValue(compilation, static _ => new()).GetValue(options, settings => new(compilation, settings));

    private sealed class Catalog(Compilation compilation, AnalyzerOptions options) {
        internal CompilationStart Host => field ??= new(compilation, options, []);

        internal ConcurrentDictionary<Type, Lazy<object>> Tables { get; } = new();

        internal ConcurrentDictionary<string, ImmutableArray<ISymbol>> Symbols { get; } = new(StringComparer.Ordinal);

        internal ConditionalWeakTable<ControlFlowGraph, ControlFlow> Graphs { get; } = new();

        internal ConcurrentDictionary<SyntaxTree, SemanticModel> Models { get; } = new();

        internal ConcurrentDictionary<string, ImmutableArray<ImmutableArray<string>>> Rows { get; } = new(StringComparer.OrdinalIgnoreCase);

        internal Compilation AllMetadata
            => field ??= compilation.RemoveAllSyntaxTrees().WithOptions(compilation.Options.WithMetadataImportOptions(MetadataImportOptions.All));
    }

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [
            .. _catalog.Symbols.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_descriptors.Where(static row => row.Value is null).Select(static row => row.Key)).OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id)
        => _descriptors.TryGetValue(id, out DiagnosticDescriptor? descriptor)
            ? descriptor
            : _descriptors.GetOrAdd(id, key => descriptors.FirstOrDefault(item => string.Equals(item.Id, key, StringComparison.Ordinal)));

    internal INamedTypeSymbol? Type(string id) => Symbols(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Symbols(id))];

    internal ImmutableArray<ISymbol> Members(MemberRole role) => Table(static host => host.RoleMembers).TryGetValue(role, out Lazy<ImmutableArray<ISymbol>>? members) ? members.Value : [];

    internal T Table<T>(Func<CompilationStart, T> build) where T : class
        => (T)(_catalog.Tables.TryGetValue(typeof(T), out Lazy<object>? cached) ? cached : _catalog.Tables.GetOrAdd(typeof(T), _ => new(() => build(_catalog.Host)))).Value;

    private ImmutableArray<ISymbol> Symbols(string id)
        => _catalog.Symbols.TryGetValue(id, out ImmutableArray<ISymbol> symbols) ? symbols : _catalog.Symbols.GetOrAdd(id, Resolve);

    private ImmutableArray<ISymbol> Resolve(string id)
        => id.StartsWith("O:", StringComparison.Ordinal) && id.LastIndexOf('.') is > 2 and var dot && id[(dot + 1)..].Replace('#', '.') is var name
            ? [
                .. Symbols($"T:{id[2..dot]}").OfType<INamedTypeSymbol>()
                    .SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                    .SelectMany(owner => owner.GetMembers(name)).Where(static member => member is IMethodSymbol or IPropertySymbol),
            ]
            : PreferAccessible(DocumentationCommentId.GetSymbolsForDeclarationId(id, Compilation));

    private ImmutableArray<ISymbol> PreferAccessible(ImmutableArray<ISymbol> symbols)
        => symbols.RemoveAll(symbol => (symbol as INamedTypeSymbol ?? symbol.ContainingType) is { } owner && !Compilation.IsSymbolAccessibleWithin(owner, Compilation.Assembly))
            is { IsEmpty: false } accessible ? accessible : symbols;

    // --- [TABLES]

    private ImmutableDictionary<MemberRole, Lazy<ImmutableArray<ISymbol>>> RoleMembers
        => Enum.GetValues(typeof(MemberRole)).Cast<MemberRole>().GroupJoin(
            Rows("MemberRoles").Where(static row => row.Length is 2), static role => role.ToString(), static row => row[1],
            (role, entries) => (Role: role, Symbols: new Lazy<ImmutableArray<ISymbol>>(() => Members([.. entries.Select(static row => row[0])]))),
            StringComparer.Ordinal).ToImmutableDictionary(static item => item.Role, static item => item.Symbols);

    internal IEnumerable<ImmutableArray<string>> Rows(string table)
        => _catalog.Rows.GetOrAdd(table, name => [
            .. from file in Options.AdditionalFiles
               let path = Path.GetFileName(file.Path)
               where path.StartsWith($"{name}.", StringComparison.OrdinalIgnoreCase) && path.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
               let text = file.GetText(CancellationToken.None)
               where text is not null
               from line in text.Lines
               let row = line.ToString().Trim()
               where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
               select row.Split(';').Select(static field => field.Trim()).ToImmutableArray(),
        ]);

    // --- [FLOW]

    internal DataFlow Flow(IOperation operation, ControlFlowGraph root, CancellationToken token)
        => new(_catalog.Graphs.GetValue(root, static graph => new(graph)).Containing(operation, token), token);

    internal SemanticModel Model(SyntaxTree tree)
        => _catalog.Models.TryGetValue(tree, out SemanticModel? model) ? model : _catalog.Models.GetOrAdd(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token) => Model(node.SyntaxTree).GetOperation(node, token);
}
