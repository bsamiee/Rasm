using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract record Rule {
    private protected virtual IEnumerable<(OperationKind Kind, Func<OperationAnalysisContext, IEnumerable<Diagnostic>> Find)> Operated => [];

    private protected virtual IEnumerable<(ISymbol Member, Func<OperationAnalysisContext, IEnumerable<Diagnostic>> Find)> Looked => [];

    private protected virtual IEnumerable<(SyntaxKind Kind, Func<SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find)> Parsed => [];

    private protected virtual IEnumerable<(SymbolKind Kind, Func<SymbolAnalysisContext, IEnumerable<Diagnostic>> Find)> Declared => [];

    private protected virtual IEnumerable<Func<SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>>> Written => [];

    private protected virtual IEnumerable<Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>>> Enclosed => [];

    private protected virtual IEnumerable<(SymbolKind Kind, Action<SymbolStartAnalysisContext> Open)> Opened => [];

    private protected virtual IEnumerable<Func<Func<ISymbol, ImmutableArray<IOperation>>, CompilationAnalysisContext, IEnumerable<Diagnostic>>> Reduced => [];

    internal static void Register(CompilationStartAnalysisContext start, bool generated, ImmutableArray<Rule> rules) {
        ImmutableDictionary<ISymbol, ImmutableArray<Func<OperationAnalysisContext, IEnumerable<Diagnostic>>>> members = rules.SelectMany(static rule => rule.Looked)
            .GroupBy(static row => Declaration(row.Member), static row => row.Find, SymbolEqualityComparer.Default)
            .ToImmutableDictionary(static row => row.Key, static row => row.ToImmutableArray(), SymbolEqualityComparer.Default);
        IEnumerable<Diagnostic> Dispatched(OperationAnalysisContext analysis)
            => Overridden(Target(analysis.Operation)).SelectMany(member => members.TryGetValue(Declaration(member), out ImmutableArray<Func<OperationAnalysisContext, IEnumerable<Diagnostic>>> finds) ? finds : [])
                .SelectMany(find => find(analysis));
        Tabled(
            rules.SelectMany(static rule => rule.Operated).Concat(members.IsEmpty ? [] : s_named.Select(kind => (kind, (Func<OperationAnalysisContext, IEnumerable<Diagnostic>>)Dispatched))), static kind => (int)kind,
            (table, kinds) => start.RegisterOperationAction(analysis => Emit(analysis, generated || !analysis.IsGeneratedCode ? table[(int)analysis.Operation.Kind] : [], static (held, found) => held.ReportDiagnostic(found)), kinds));
        Tabled(rules.SelectMany(static rule => rule.Parsed), static kind => (int)kind,
            (table, kinds) => start.RegisterSyntaxNodeAction(analysis => Emit(analysis, generated || !analysis.IsGeneratedCode ? table[analysis.Node.RawKind] : [], static (held, found) => held.ReportDiagnostic(found)), kinds));
        Tabled(rules.SelectMany(static rule => rule.Declared), static kind => (int)kind,
            (table, kinds) => start.RegisterSymbolAction(analysis => Emit(analysis, generated || !analysis.IsGeneratedCode ? table[(int)analysis.Symbol.Kind] : [], static (held, found) => held.ReportDiagnostic(found)), kinds));
        ImmutableArray<Func<SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>>> trees = [.. rules.SelectMany(static rule => rule.Written)];
        ConcurrentDictionary<ISymbol, ImmutableArray<IOperation>> bodies = new(SymbolEqualityComparer.Default);
        ImmutableArray<Func<CompilationAnalysisContext, IEnumerable<Diagnostic>>> ends = [.. rules.SelectMany(static rule => rule.Reduced)
            .Select(reduce => (Func<CompilationAnalysisContext, IEnumerable<Diagnostic>>)(end => reduce(symbol => bodies.TryGetValue(symbol.OriginalDefinition, out ImmutableArray<IOperation> held) ? held : [], end)))];
        ImmutableArray<Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>>> blocks = [
            .. rules.SelectMany(static rule => rule.Enclosed), .. ends.IsEmpty ? (ImmutableArray<Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>>>)[] : [block => Recorded(block, bodies)],
        ];
        foreach ((SymbolKind kind, Action<SymbolStartAnalysisContext> open) in rules.SelectMany(static rule => rule.Opened))
            start.RegisterSymbolStartAction(scope => { if (generated || !scope.IsGeneratedCode) open(scope); }, kind);
        if (!trees.IsEmpty) start.RegisterSyntaxTreeAction(analysis => Emit(analysis, generated || !analysis.IsGeneratedCode ? trees : [], static (held, found) => held.ReportDiagnostic(found)));
        if (!blocks.IsEmpty) start.RegisterOperationBlockAction(analysis => Emit(analysis, generated || !analysis.IsGeneratedCode ? blocks : [], static (held, found) => held.ReportDiagnostic(found)));
        if (!ends.IsEmpty) start.RegisterCompilationEndAction(analysis => Emit(analysis, ends, static (held, found) => held.ReportDiagnostic(found)));
    }

    private static ImmutableArray<Diagnostic> Recorded(OperationBlockAnalysisContext block, ConcurrentDictionary<ISymbol, ImmutableArray<IOperation>> bodies) {
        ImmutableArray<IOperation> added = [
            .. block.OperationBlocks.Where(static held => held is not (IAttributeOperation or IParameterInitializerOperation)).Select(static held => held switch {
                ISymbolInitializerOperation initializer => initializer.Value,
                IMethodBodyBaseOperation { BlockBody: { } body } => body,
                IMethodBodyBaseOperation { ExpressionBody: { } body } => Sole(body) ?? body,
                IBlockOperation { Syntax: ArrowExpressionClauseSyntax } body => Sole(body) ?? body,
                _ => held,
            }),
        ];
        foreach (ISymbol owner in new[] { Member(block.OwningSymbol).OriginalDefinition, block.OwningSymbol.OriginalDefinition }.Distinct(SymbolEqualityComparer.Default).OfType<ISymbol>())
            bodies.AddOrUpdate(owner, added, (_, held) => held.AddRange(added));
        return [];
    }

    private static readonly ImmutableArray<OperationKind> s_named = [
        OperationKind.Invocation, OperationKind.ObjectCreation, OperationKind.MethodReference, OperationKind.PropertyReference, OperationKind.FieldReference, OperationKind.EventReference,
    ];

    private static void Tabled<TKind, TContext>(
        IEnumerable<(TKind Kind, Func<TContext, IEnumerable<Diagnostic>> Find)> rows, Func<TKind, int> index,
        Action<ImmutableArray<ImmutableArray<Func<TContext, IEnumerable<Diagnostic>>>>, ImmutableArray<TKind>> register) {
        ILookup<TKind, Func<TContext, IEnumerable<Diagnostic>>> held = rows.ToLookup(static row => row.Kind, static row => row.Find);
        ImmutableArray<TKind> kinds = [.. held.Select(static group => group.Key)];
        ILookup<int, TKind> indexed = kinds.ToLookup(index);
        if (!kinds.IsEmpty) register([.. Enumerable.Range(0, kinds.Max(index) + 1).Select(at => indexed[at].SelectMany(kind => held[kind]).ToImmutableArray())], kinds);
    }

    private static void Emit<TContext>(TContext analysis, ImmutableArray<Func<TContext, IEnumerable<Diagnostic>>> finds, Action<TContext, Diagnostic> report) {
        foreach (Func<TContext, IEnumerable<Diagnostic>> find in finds)
            foreach (Diagnostic found in find(analysis))
                report(analysis, found);
    }

    internal sealed record Operations<T>(ImmutableArray<OperationKind> Kinds, Func<T, OperationAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule where T : IOperation {
        private protected override IEnumerable<(OperationKind Kind, Func<OperationAnalysisContext, IEnumerable<Diagnostic>> Find)> Operated
            => Kinds.Select(kind => (kind, (Func<OperationAnalysisContext, IEnumerable<Diagnostic>>)(analysis => Find((T)analysis.Operation, analysis))));
    }

    internal sealed record Members<T>(ImmutableArray<ISymbol> Targets, Func<T, OperationAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule where T : class, IOperation {
        private protected override IEnumerable<(ISymbol Member, Func<OperationAnalysisContext, IEnumerable<Diagnostic>> Find)> Looked
            => Targets.Select(Declaration).Distinct(SymbolEqualityComparer.Default)
                .Select(member => (member, (Func<OperationAnalysisContext, IEnumerable<Diagnostic>>)(analysis => analysis.Operation is T operation ? Find(operation, analysis) : [])));
    }

    internal sealed record Census<T>(
        ImmutableArray<OperationKind> Kinds,
        Func<IOperation, OperationAnalysisContext, IEnumerable<(ISymbol Key, T Seen)>> Sight,
        Func<OperationBlockAnalysisContext, IEnumerable<(ISymbol Key, T Seen)>> Survey,
        Func<Ledger<T>, CompilationAnalysisContext, IEnumerable<Diagnostic>> Reduce) : Rule {
        private readonly ConcurrentDictionary<ISymbol, ConcurrentQueue<T>> _seen = new(SymbolEqualityComparer.Default);

        private protected override IEnumerable<(OperationKind Kind, Func<OperationAnalysisContext, IEnumerable<Diagnostic>> Find)> Operated
            => Kinds.Select(kind => (kind, (Func<OperationAnalysisContext, IEnumerable<Diagnostic>>)(analysis => Record(Sight(analysis.Operation, analysis)))));

        private protected override IEnumerable<Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>>> Enclosed => [block => Record(Survey(block))];

        private protected override IEnumerable<Func<Func<ISymbol, ImmutableArray<IOperation>>, CompilationAnalysisContext, IEnumerable<Diagnostic>>> Reduced
            => [(bodies, end) => Reduce(new(_seen.ToImmutableDictionary(static row => row.Key, static row => row.Value.ToImmutableArray(), SymbolEqualityComparer.Default), bodies), end)];

        private ImmutableArray<Diagnostic> Record(IEnumerable<(ISymbol Key, T Seen)> sightings) {
            foreach ((ISymbol key, T seen) in sightings) _seen.GetOrAdd(key, static _ => []).Enqueue(seen);
            return [];
        }
    }
}

internal sealed record Ledger<T>(ImmutableDictionary<ISymbol, ImmutableArray<T>> Seen, Func<ISymbol, ImmutableArray<IOperation>> Bodies) {
    internal IEnumerable<TCase> Cases<TCase>(ISymbol key) where TCase : T => Seen.TryGetValue(key, out ImmutableArray<T> held) ? held.OfType<TCase>() : [];
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleSource(params DiagnosticDescriptor[] rules) : AnalyzerReference {
    public sealed override string? FullPath => null;

    public sealed override object Id => GetType();

    internal ImmutableArray<DiagnosticDescriptor> Described { get; } = [.. rules];

    internal virtual bool ReadsGeneratedCode => false;

    public sealed override ImmutableArray<DiagnosticAnalyzer> GetAnalyzers(string language) => [new RuleHost(this)];

    public sealed override ImmutableArray<DiagnosticAnalyzer> GetAnalyzersForAllLanguages() => [new RuleHost(this)];

    internal abstract IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RuleHost : DiagnosticAnalyzer {
    private readonly ImmutableArray<RuleSource> _sources;

    internal RuleHost(params ImmutableArray<RuleSource> sources) => (_sources, SupportedDiagnostics) = (sources, [.. sources.SelectMany(static source => source.Described)]);

    public RuleHost() : this([
        .. typeof(RuleHost).Assembly.GetTypes().Where(static type => !type.IsAbstract && typeof(RuleSource).IsAssignableFrom(type)).Select(static type => (RuleSource)Activator.CreateInstance(type)),
    ]) { }

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; }

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(_sources.Any(static source => source.ReadsGeneratedCode) ? GeneratedCodeAnalysisFlags.Analyze : GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(start => {
            foreach (IGrouping<bool, RuleSource> sources in _sources.GroupBy(static source => source.ReadsGeneratedCode))
                Rule.Register(start, sources.Key, [.. sources.SelectMany(source => source.Rules(start.Compilation, start.Options))]);
        });
    }
}
