using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Text;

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
    private static readonly ConditionalWeakTable<SourceText, ImmutableArray<string>[]> s_rows = new();

    private readonly ConcurrentDictionary<string, ImmutableArray<ISymbol>> _symbols = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<MemberRole, ImmutableArray<ISymbol>> _roleMembers = new();

    private readonly ConcurrentDictionary<string, DiagnosticDescriptor?> _descriptors = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private readonly ConditionalWeakTable<ControlFlowGraph, DataFlow.Graph> _graphs = new();

    private readonly ConcurrentDictionary<SyntaxTree, SemanticModel> _models = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation AllMetadata
        => field ??= CSharpCompilation.Create(
            Compilation.AssemblyName, references: Compilation.References,
            options: Compilation.Options is CSharpCompilationOptions existing
                ? existing.WithMetadataImportOptions(MetadataImportOptions.All)
                : new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [
            .. _symbols.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_descriptors.Where(static row => row.Value is null).Select(static row => row.Key)).OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id)
        => _descriptors.TryGetValue(id, out DiagnosticDescriptor? descriptor)
            ? descriptor
            : _descriptors.GetOrAdd(id, key => descriptors.FirstOrDefault(item => string.Equals(item.Id, key, StringComparison.Ordinal)));

    internal INamedTypeSymbol? Type(string id) => Symbols(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Symbols(id))];

    internal ImmutableArray<ISymbol> Members(MemberRole role)
        => _roleMembers.TryGetValue(role, out ImmutableArray<ISymbol> cached)
            ? cached
            : _roleMembers.GetOrAdd(role, key => Members([.. RoleIds[key]]));

    internal T Table<T>(Func<CompilationStart, T> build) where T : class
        => (T)(_tables.TryGetValue(typeof(T), out object? existing) ? existing : _tables.GetOrAdd(typeof(T), _ => build(this)));

    private ImmutableArray<ISymbol> Symbols(string id)
        => _symbols.TryGetValue(id, out ImmutableArray<ISymbol> symbols) ? symbols : _symbols.GetOrAdd(id, Resolve);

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

    private ILookup<MemberRole, string> RoleIds
        => field ??= (
            from row in Rows("MemberRoles")
            let parsed = row is [var id, var name] && Enum.IsDefined(typeof(MemberRole), name) && Enum.TryParse(name, out MemberRole role)
                ? ((MemberRole Role, string Id)?)(role, id)
                : null
            where parsed is not null
            select parsed.Value).ToLookup(static row => row.Role, static row => row.Id);

    internal IEnumerable<ImmutableArray<string>> Rows(string table)
        => from file in Options.AdditionalFiles
           let name = Path.GetFileName(file.Path)
           where name.StartsWith($"{table}.", StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
           let text = file.GetText(CancellationToken.None)
           where text is not null
           from row in s_rows.GetValue(text, static source => [
               .. from line in source.Lines
                  let row = line.ToString().Trim()
                  where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
                  select row.Split(';').Select(static field => field.Trim()).ToImmutableArray(),
           ])
           select row;

    // --- [FLOW]

    internal DataFlow Flow(IOperation operation, ControlFlowGraph root, CancellationToken token) => new DataFlow(_graphs.GetValue(root, static graph => new(graph)), token).Containing(operation);

    internal SemanticModel Model(SyntaxTree tree)
        => _models.TryGetValue(tree, out SemanticModel? model) ? model : _models.GetOrAdd(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token) => Model(node.SyntaxTree).GetOperation(node, token);
}
