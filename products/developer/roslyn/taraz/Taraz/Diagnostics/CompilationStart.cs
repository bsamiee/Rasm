using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Reflection;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum RhinoPlugInRole {
    Entry,
    Body,
    Grasshopper,
}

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
    Precondition,
    ImageEncoder,
    ImageDecoder,
    PngFormat,
}

internal sealed class CompilationStart(Compilation compilation, AnalyzerOptions options, ImmutableArray<DiagnosticDescriptor> descriptors) {
    private sealed class CompilationFacts(Compilation compilation, AnalyzerOptions options) {
        internal Lazy<CompilationStart> Host { get; } = new(() => new(compilation, options, []));
        internal ConcurrentDictionary<Type, Lazy<object>> Tables { get; } = new();
        internal ConcurrentDictionary<string, ImmutableArray<ISymbol>> Symbols { get; } = new(StringComparer.Ordinal);
        internal ConditionalWeakTable<ControlFlowGraph, ControlFlow> Graphs { get; } = new();
        internal ConcurrentDictionary<SyntaxTree, SemanticModel> Models { get; } = new();
        internal ConcurrentDictionary<string, ImmutableArray<ImmutableArray<string>>> Rows { get; } = new(StringComparer.OrdinalIgnoreCase);

        internal Lazy<Compilation> Metadata { get; } = new(() =>
            compilation.Options.MetadataImportOptions is MetadataImportOptions.All
                ? compilation
                : compilation.RemoveAllSyntaxTrees().WithOptions(compilation.Options.WithMetadataImportOptions(MetadataImportOptions.All)));
    }

    private static readonly ConditionalWeakTable<Compilation, ConcurrentDictionary<AnalyzerOptions, CompilationFacts>> s_facts = new();

    private readonly CompilationFacts _facts = FactsOf(compilation, options);
    private ImmutableHashSet<string> _unknownRules = ImmutableHashSet.Create<string>(StringComparer.Ordinal);

    internal Compilation Compilation { get; } = compilation;
    internal AnalyzerOptions Options { get; } = options;
    internal RhinoPlugInRole? PlugInRole { get; } = options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue($"build_property.{nameof(RhinoPlugInRole)}", out string? role)
        && Enum.TryParse(role, ignoreCase: true, out RhinoPlugInRole parsed)
        && string.Equals(role, Enum.GetName(typeof(RhinoPlugInRole), parsed), StringComparison.OrdinalIgnoreCase) ? parsed : null;
    internal Guid? PlugInId { get; } = options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("build_property.PlugInId", out string? declared)
        ? Guid.TryParse(declared, out Guid id) ? id : Guid.Empty : null;

    internal static CompilationStart For(Compilation compilation, AnalyzerOptions options) => FactsOf(compilation, options).Host.Value;

    private static CompilationFacts FactsOf(Compilation compilation, AnalyzerOptions options)
        => s_facts.GetValue(compilation, static _ => new()).GetOrAdd(options, settings => new(compilation, settings));

    internal Compilation AllMetadata => _facts.Metadata.Value;

    private ImmutableDictionary<string, DiagnosticDescriptor> Rules
        => field ??= descriptors.ToImmutableDictionary(static rule => rule.Id, StringComparer.Ordinal);

    // --- [SYMBOLS]

    internal ImmutableArray<string> Unresolved
        => [
            .. _facts.Symbols.Where(static row => row.Value.IsEmpty).Select(static row => row.Key)
                .Concat(_unknownRules).OrderBy(static id => id, StringComparer.Ordinal),
        ];

    internal DiagnosticDescriptor? Descriptor(string id) {
        DiagnosticDescriptor? rule = Rules.GetValueOrDefault(id);
        if (rule is null) ImmutableInterlocked.Update(ref _unknownRules, static (missing, key) => missing.Add(key), id);
        return rule;
    }

    internal INamedTypeSymbol? Type(string id) => Members(id).OfType<INamedTypeSymbol>().FirstOrDefault();
    internal ISymbol? Member(string id) => Members(id) is [var member] ? member : null;
    internal ImmutableArray<ISymbol> Members(string id) => _facts.Symbols.GetOrAdd(id, Resolve);
    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Members(id))];
    internal ImmutableArray<ISymbol> Members(MemberRole role) => Table(static host => host.RoleMembers).TryGetValue(role, out Lazy<ImmutableArray<ISymbol>>? members) ? members.Value : [];

    private ImmutableArray<ISymbol> Resolve(string id)
        => id.StartsWith("O:", StringComparison.Ordinal) && id.LastIndexOf('.') is > 2 and var dot && id[(dot + 1)..].Replace('#', '.') is var name
            ? [
                .. Members($"T:{id[2..dot]}").OfType<INamedTypeSymbol>()
                    .SelectMany(static owner => owner.GetTypeMembers().Where(static nested => nested.IsExtension).Prepend(owner))
                    .SelectMany(owner => owner.GetMembers(name)).Where(static member => member is IMethodSymbol or IPropertySymbol),
            ]
            : PreferAccessible(DocumentationCommentId.GetSymbolsForDeclarationId(id, Compilation));

    private ImmutableArray<ISymbol> PreferAccessible(ImmutableArray<ISymbol> symbols)
        => symbols.RemoveAll(symbol => (symbol as INamedTypeSymbol ?? symbol.ContainingType) is { } owner && !Compilation.IsSymbolAccessibleWithin(owner, Compilation.Assembly))
            is { IsEmpty: false } accessible ? accessible : symbols;

    // --- [TABLES]

    internal T Table<T>(Func<CompilationStart, T> build) where T : class
        => (T)_facts.Tables.GetOrAdd(typeof(T), _ => new(() => build(_facts.Host.Value))).Value;

    internal ImmutableArray<ImmutableArray<string>> Rows(string table)
        => _facts.Rows.GetOrAdd(table, name => [
            .. from resource in typeof(CompilationStart).Assembly.GetManifestResourceNames()
               where resource.StartsWith("Tables/", StringComparison.Ordinal) && Includes(resource["Tables/".Length..], name)
               from row in ParseRows(ReadResource(resource))
               select row,
            .. string.Equals(name, "MemberRoles", StringComparison.OrdinalIgnoreCase) ? MetadataRoleRows() : [],
            .. from file in Options.AdditionalFiles
               where MatchesTable(Path.GetFileName(file.Path), name)
               from row in ParseRows(file.GetText(CancellationToken.None))
               select row,
        ]);

    private ImmutableDictionary<MemberRole, Lazy<ImmutableArray<ISymbol>>> RoleMembers
        => Enum.GetValues(typeof(MemberRole)).Cast<MemberRole>().GroupJoin(
            Rows("MemberRoles").Where(static row => row.Length is 2), static role => role.ToString(), static row => row[1],
            (role, entries) => (Role: role, Symbols: new Lazy<ImmutableArray<ISymbol>>(() => Members([.. entries.Select(static row => row[0])]))),
            StringComparer.Ordinal).ToImmutableDictionary(static item => item.Role, static item => item.Symbols);

    private bool Includes(string file, string table)
        => MatchesTable(file, table)
        && (!file.EndsWith(".Rhino.txt", StringComparison.OrdinalIgnoreCase) || Compilation.ReferencedAssemblyNames.Any(static reference => reference.Name is "RhinoCommon" or "Grasshopper2" or "Eto"))
        && (!string.Equals(file, "BannedSymbols.Library.txt", StringComparison.OrdinalIgnoreCase)
            || (Compilation.Options.OutputKind is OutputKind.DynamicallyLinkedLibrary && PlugInRole is null));

    private IEnumerable<ImmutableArray<string>> MetadataRoleRows()
        => from assembly in Compilation.SourceModule.ReferencedAssemblySymbols.Prepend(Compilation.Assembly)
           from entry in Metadata(assembly, typeof(MemberRole).FullName).OfType<string>()
           where !string.IsNullOrWhiteSpace(entry)
           select ParseRow(entry);

    private static IEnumerable<string?> Metadata(IAssemblySymbol assembly, string key)
        => from attribute in assembly.GetAttributes()
           where attribute.AttributeClass is {
               Name: nameof(AssemblyMetadataAttribute),
               ContainingNamespace: { Name: "Reflection", ContainingNamespace: { Name: "System", ContainingNamespace.IsGlobalNamespace: true } },
           } && attribute.ConstructorArguments is [{ Value: string name }, _] && string.Equals(name, key, StringComparison.Ordinal)
           select attribute.ConstructorArguments[1].Value as string;

    private static bool MatchesTable(string fileName, string table)
        => fileName.EndsWith(".txt", StringComparison.OrdinalIgnoreCase) && fileName.StartsWith($"{table}.", StringComparison.OrdinalIgnoreCase);

    internal static SourceText? ReadResource(string resource) {
        using Stream? stream = typeof(CompilationStart).Assembly.GetManifestResourceStream(resource);
        return stream is null ? null : SourceText.From(stream);
    }

    private static IEnumerable<ImmutableArray<string>> ParseRows(SourceText? text)
        => text is null ? [] : from line in text.Lines
                               let row = line.ToString().Trim()
                               where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
                               select ParseRow(row);

    private static ImmutableArray<string> ParseRow(string row) => [.. row.Split(';').Select(static field => field.Trim())];

    // --- [FLOW]

    internal DataFlow Flow(OperationAnalysisContext analysis, IOperation? site = null)
        => Flow(site ?? analysis.Operation, analysis.GetControlFlowGraph(), analysis.CancellationToken);

    internal DataFlow Flow(IOperation operation, ControlFlowGraph root, CancellationToken token)
        => new(_facts.Graphs.GetValue(root, static graph => new(graph)).Containing(operation, token), token);

    internal SemanticModel Model(SyntaxTree tree)
        => _facts.Models.GetOrAdd(tree, source => Compilation.GetSemanticModel(source));

    internal IOperation? Operation(SyntaxNode node, CancellationToken token)
        => Compilation.ContainsSyntaxTree(node.SyntaxTree) ? Model(node.SyntaxTree).GetOperation(node, token) : null;
}
