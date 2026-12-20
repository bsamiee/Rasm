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
    OptionalWhen,
    ConditionalOwner,
    OptionalDisposal,
    SharedInstance,
    ContentEquality,
    FilledOutput,
    Cleanup,
    BlockingRelease,
    SuspendingDisposal,
    PairedCallbacks,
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
    private static readonly ConditionalWeakTable<Compilation, ConditionalWeakTable<AnalyzerOptions, CompilationFacts>> s_facts = new();

    private readonly CompilationFacts _facts = FactsOf(compilation, options);

    private readonly ConcurrentDictionary<string, byte> _unknownRules = new(StringComparer.Ordinal);

    private ImmutableDictionary<string, DiagnosticDescriptor> Rules
        => field ??= descriptors.ToImmutableDictionary(static rule => rule.Id, StringComparer.Ordinal);

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation AllMetadata => _facts.Metadata.Value;

    internal static CompilationStart For(Compilation compilation, AnalyzerOptions options) => FactsOf(compilation, options).Host.Value;

    private static CompilationFacts FactsOf(Compilation compilation, AnalyzerOptions options)
        => s_facts.GetValue(compilation, static _ => new()).GetValue(options, settings => new(compilation, settings));

    private sealed class CompilationFacts(Compilation compilation, AnalyzerOptions options) {
        internal Lazy<CompilationStart> Host { get; } = new(() => new(compilation, options, []));

        internal ConcurrentDictionary<Type, Lazy<object>> Tables { get; } = new();

        internal ConcurrentDictionary<string, ImmutableArray<ISymbol>> Symbols { get; } = new(StringComparer.Ordinal);

        internal ConditionalWeakTable<ControlFlowGraph, ControlFlow> Graphs { get; } = new();

        internal ConditionalWeakTable<SyntaxTree, SemanticModel> Models { get; } = new();

        internal ConcurrentDictionary<string, ImmutableArray<ImmutableArray<string>>> Rows { get; } = new(StringComparer.OrdinalIgnoreCase);

        internal Lazy<Compilation> Metadata { get; } = new(() =>
            compilation.Options.MetadataImportOptions is MetadataImportOptions.All
                ? compilation
                : compilation.RemoveAllSyntaxTrees().WithOptions(compilation.Options.WithMetadataImportOptions(MetadataImportOptions.All)));
    }

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [
            .. _facts.Symbols.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_unknownRules.Keys).OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id) {
        DiagnosticDescriptor? rule = Rules.GetValueOrDefault(id);
        if (rule is null) _unknownRules.TryAdd(id, 0);
        return rule;
    }

    internal INamedTypeSymbol? Type(string id) => Symbols(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Symbols(id))];

    internal ImmutableArray<ISymbol> Members(MemberRole role) => Table(static host => host.RoleMembers).TryGetValue(role, out Lazy<ImmutableArray<ISymbol>>? members) ? members.Value : [];

    internal T Table<T>(Func<CompilationStart, T> build) where T : class
        => (T)_facts.Tables.GetOrAdd(typeof(T), _ => new(() => build(_facts.Host.Value))).Value;

    private ImmutableArray<ISymbol> Symbols(string id)
        => _facts.Symbols.GetOrAdd(id, Resolve);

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
        => _facts.Rows.GetOrAdd(table, name => [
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
        => new(_facts.Graphs.GetValue(root, static graph => new(graph)).Containing(operation, token), token);

    internal SemanticModel Model(SyntaxTree tree)
        => _facts.Models.GetValue(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token) => Model(node.SyntaxTree).GetOperation(node, token);
}
