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

    private readonly ImmutableDictionary<string, DiagnosticDescriptor> _rules = described.ToImmutableDictionary(static rule => rule.Id, StringComparer.Ordinal);

    private readonly ConcurrentDictionary<string, bool> _reports = new(StringComparer.Ordinal);

    private readonly ConcurrentDictionary<Type, object> _tables = new();

    private ImmutableHashSet<string> _unknown = ImmutableHashSet.Create<string>(StringComparer.Ordinal);
    private ImmutableHashSet<ISymbol>? _defined;

    private readonly ConditionalWeakTable<ControlFlowGraph, Flow.Graph> _flows = new();

    internal Compilation Compilation { get; } = compilation;

    internal AnalyzerOptions Options { get; } = options;

    internal Compilation Whole
        => Table(static host => CSharpCompilation.Create(
            host.Compilation.AssemblyName, references: host.Compilation.References,
            options: new(OutputKind.DynamicallyLinkedLibrary, metadataImportOptions: MetadataImportOptions.All)));

    // --- [SYMBOLS]

    internal ImmutableArray<string> Missing
        => [.. _resolved.Where(static row => row.Value.IsEmpty).Select(static row => row.Key).Concat(_unknown).OrderBy(static id => id, StringComparer.Ordinal)];

    internal DiagnosticDescriptor? Descriptor(string id) {
        if (_rules.TryGetValue(id, out DiagnosticDescriptor? rule)) return rule;
        ImmutableInterlocked.Update(ref _unknown, static (held, key) => held.Add(key), id);
        return null;
    }

    internal INamedTypeSymbol? Type(string id) => Resolved(id).OfType<INamedTypeSymbol>().FirstOrDefault();

    internal INamedTypeSymbol? Type(Type type) => Type($"T:{type.FullName.Replace('+', '.')}");

    internal ImmutableArray<ISymbol> Members(params ImmutableArray<string> ids) => [.. ids.SelectMany(id => Resolved(id))];

    internal T Table<T>(Func<Host, T> build) where T : class {
        if (_tables.TryGetValue(typeof(T), out object? cached)) return (T)cached;
        lock (_tables) return (T)_tables.GetOrAdd(typeof(T), _ => build(this));
    }

    internal ImmutableArray<ISymbol> Configured(string key)
        => Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue(key, out string? stated)
            ? Members([.. stated.Split(['|'], StringSplitOptions.RemoveEmptyEntries).Select(static id => id.Trim())])
            : [];

    internal ImmutableArray<ISymbol> Releases {
        get {
            if (field.IsDefault)
                ImmutableInterlocked.InterlockedInitialize(ref field, Configured("taraz.release_members"));
            return field;
        }
    }

    internal IEnumerable<ImmutableArray<string>> Listed(string prefix, CancellationToken token)
        => from file in Options.AdditionalFiles
           let name = Path.GetFileName(file.Path)
           where name.StartsWith(prefix, StringComparison.OrdinalIgnoreCase) && name.EndsWith(".txt", StringComparison.OrdinalIgnoreCase)
           from line in file.GetText(token)?.Lines ?? Enumerable.Empty<TextLine>()
           let row = line.ToString().Trim()
           where row.Length > 0 && !row.StartsWith("//", StringComparison.Ordinal)
           select row.Split(';').Select(static field => field.Trim()).ToImmutableArray();

    internal bool Defined(IMethodSymbol method, CancellationToken token)
        => LazyInitializer.EnsureInitialized(ref _defined, () => Members([.. Listed("DefinedOutputs", token).Select(static row => row[0])])
            .ToImmutableHashSet(DeclarationComparer.s_shared)) is { IsEmpty: false } methods && Fulfilled(method).Any(methods.Contains);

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

    // --- [REPORTS]

    internal bool Reports(DiagnosticDescriptor rule, CancellationToken token) {
        SyntaxTreeOptionsProvider? trees = Compilation.Options.SyntaxTreeOptionsProvider;
        bool Shown(ReportDiagnostic value) => value is ReportDiagnostic.Default ? rule.IsEnabledByDefault : value is not ReportDiagnostic.Suppress;
        return _reports.GetOrAdd(rule.Id, id => Shown(
                Compilation.Options.SpecificDiagnosticOptions.TryGetValue(id, out ReportDiagnostic named) && named is not ReportDiagnostic.Default
                ? named
                : trees is not null && trees.TryGetGlobalDiagnosticValue(id, token, out ReportDiagnostic shared) ? shared : ReportDiagnostic.Default)
            || (trees is not null && Compilation.SyntaxTrees.Any(tree => trees.TryGetDiagnosticValue(tree, id, token, out ReportDiagnostic local) && Shown(local))));
    }

    // --- [FLOW]

    internal Flow Flow(IOperation within, ControlFlowGraph root, CancellationToken token) => new Flow(_flows.GetValue(root, static graph => new(graph)), token).Holding(within);
}
