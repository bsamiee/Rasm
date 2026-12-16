using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract record Rule {
    internal sealed record Call(ImmutableArray<ISymbol> Members, Action<IOperation, OperationAnalysisContext> Find) : Rule;

    internal sealed record Operation(ImmutableArray<OperationKind> Kinds, Action<IOperation, OperationAnalysisContext> Find) : Rule;

    internal sealed record Syntax(ImmutableArray<SyntaxKind> Kinds, Action<SyntaxNode, SyntaxNodeAnalysisContext> Find) : Rule;

    internal sealed record Symbol(ImmutableArray<SymbolKind> Kinds, Action<ISymbol, SymbolAnalysisContext> Find) : Rule;

    internal sealed record Body(Action<OperationBlockAnalysisContext> Find) : Rule;

    internal sealed record Member(Action<SyntaxNode, CodeBlockAnalysisContext> Find) : Rule;

    internal sealed record Type(Action<SymbolStartAnalysisContext> Open) : Rule;

    internal sealed record Tree(Action<SyntaxTreeAnalysisContext> Find) : Rule;

    internal sealed record Assembly(Func<Ledger> Open) : Rule;
}

internal abstract record Ledger {
    internal abstract ImmutableArray<OperationKind> Kinds { get; }

    internal abstract void See(IOperation found, OperationAnalysisContext analysis);

    internal abstract void Close(CompilationAnalysisContext end);
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Calls(ImmutableArray<Rule.Call> rules) {
    private readonly ILookup<string, (ISymbol Member, Action<IOperation, OperationAnalysisContext> Find)> _rows = rules
        .SelectMany(static rule => rule.Members.Select(member => (Member: Declaration(member), rule.Find)))
        .ToLookup(static row => row.Member.Name, StringComparer.Ordinal);

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Action<IOperation, OperationAnalysisContext>>> _finds = new(SymbolEqualityComparer.Default);

    internal ImmutableArray<OperationKind> Kinds { get; } = [.. rules.SelectMany(static rule => rule.Members).SelectMany(Appearing).Distinct()];

    internal void Find(IOperation operation, OperationAnalysisContext analysis) {
        if (Target(operation) is { } target && _rows.Contains(target.Name)
            && _finds.GetOrAdd(Declaration(target), Answering) is { IsEmpty: false } finds && !Inside<INameOfOperation>(operation))
            foreach (Action<IOperation, OperationAnalysisContext> find in finds) find(operation, analysis);
    }

    private ImmutableArray<Action<IOperation, OperationAnalysisContext>> Answering(ISymbol target)
        => [.. Fulfilled(target).SelectMany(member => _rows[member.Name].Where(row => Same(row.Member, member))).Select(static row => row.Find).Distinct()];

    private static IEnumerable<OperationKind> Appearing(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.Constructor } => [OperationKind.ObjectCreation, OperationKind.Invocation],
            IMethodSymbol { MethodKind: MethodKind.Conversion } => [OperationKind.Conversion],
            IMethodSymbol { MethodKind: MethodKind.UserDefinedOperator }
                => [OperationKind.Binary, OperationKind.Unary, OperationKind.CompoundAssignment, OperationKind.Increment, OperationKind.Decrement],
            IMethodSymbol => [OperationKind.Invocation, OperationKind.MethodReference],
            IPropertySymbol => [OperationKind.PropertyReference],
            IFieldSymbol => [OperationKind.FieldReference],
            IEventSymbol => [OperationKind.EventReference],
            _ => [],
        };
}

public abstract class RuleSource(params DiagnosticDescriptor[] rules) : AnalyzerReference {
    public sealed override string? FullPath => null;

    public sealed override object Id => GetType();

    internal ImmutableArray<DiagnosticDescriptor> Described { get; } = [.. rules];

    internal virtual bool ReadsGeneratedCode => false;

    internal virtual bool Reported(Host host, CancellationToken token) => Described.Any(rule => host.Reports(rule, token));

    public sealed override ImmutableArray<DiagnosticAnalyzer> GetAnalyzers(string language) => [new RuleHost(this)];

    public sealed override ImmutableArray<DiagnosticAnalyzer> GetAnalyzersForAllLanguages() => [new RuleHost(this)];

    internal abstract IEnumerable<Rule> Rules(Host host, CancellationToken token);
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RuleHost : DiagnosticAnalyzer {
    internal RuleHost(params ImmutableArray<RuleSource> sources) => (Sources, SupportedDiagnostics) = (sources, [.. sources.SelectMany(static source => source.Described)]);

    public RuleHost() : this([
        .. typeof(RuleHost).Assembly.GetTypes().Where(static type => !type.IsAbstract && typeof(RuleSource).IsAssignableFrom(type))
            .Select(static type => (RuleSource)Activator.CreateInstance(type)),
    ]) { }

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; }

    internal ImmutableArray<RuleSource> Sources { get; }

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(Sources.Any(static source => source.ReadsGeneratedCode) ? GeneratedCodeAnalysisFlags.Analyze : GeneratedCodeAnalysisFlags.None);
        context.RegisterCompilationStartAction(start => {
            Host host = new(start.Compilation, start.Options, SupportedDiagnostics);
            foreach (IGrouping<bool, RuleSource> sources in Sources.Where(source => source.Reported(host, start.CancellationToken)).GroupBy(static source => source.ReadsGeneratedCode))
                Register(start, sources.Key, [.. sources.SelectMany(source => source.Rules(host, start.CancellationToken))]);
        });
    }

    private static void Register(CompilationStartAnalysisContext start, bool generated, ImmutableArray<Rule> rules) {
        Calls calls = new([.. rules.OfType<Rule.Call>()]);
        ImmutableArray<Ledger> ledgers = [.. rules.OfType<Rule.Assembly>().Select(static rule => rule.Open())];
        ImmutableArray<Rule.Operation> operations = [
            .. rules.OfType<Rule.Operation>(), new(calls.Kinds, calls.Find), .. ledgers.Select(static ledger => new Rule.Operation(ledger.Kinds, ledger.See)),
        ];

        Tabled(operations.Select(static rule => (rule.Kinds, rule.Find)), (kind, finds)
            => start.RegisterOperationAction(analysis => Run(finds, analysis.Operation, analysis, generated || !analysis.IsGeneratedCode), kind));
        Tabled(rules.OfType<Rule.Syntax>().Select(static rule => (rule.Kinds, rule.Find)), (kind, finds)
            => start.RegisterSyntaxNodeAction(analysis => Run(finds, analysis.Node, analysis, generated || !analysis.IsGeneratedCode), kind));
        Tabled(rules.OfType<Rule.Symbol>().Select(static rule => (rule.Kinds, rule.Find)), (kind, finds)
            => start.RegisterSymbolAction(analysis => Run(finds, analysis.Symbol, analysis, generated || !analysis.IsGeneratedCode), kind));
        foreach (Rule.Body rule in rules.OfType<Rule.Body>())
            start.RegisterOperationBlockAction(analysis => { if (generated || !analysis.IsGeneratedCode) rule.Find(analysis); });
        foreach (Rule.Member rule in rules.OfType<Rule.Member>())
            start.RegisterCodeBlockAction(analysis => { if (generated || !analysis.IsGeneratedCode) rule.Find(analysis.CodeBlock, analysis); });
        foreach (Rule.Type rule in rules.OfType<Rule.Type>())
            start.RegisterSymbolStartAction(scope => { if (generated || !scope.IsGeneratedCode) rule.Open(scope); }, SymbolKind.NamedType);
        foreach (Rule.Tree rule in rules.OfType<Rule.Tree>())
            start.RegisterSyntaxTreeAction(analysis => { if (generated || !analysis.IsGeneratedCode) rule.Find(analysis); });
        foreach (Ledger ledger in ledgers) start.RegisterCompilationEndAction(ledger.Close);
    }

    private static void Tabled<TKind, TFind>(IEnumerable<(ImmutableArray<TKind> Kinds, TFind Find)> rules, Action<TKind, ImmutableArray<TFind>> register) {
        foreach (IGrouping<TKind, TFind> row in
            from rule in rules from kind in rule.Kinds.Distinct() group rule.Find by kind)
            register(row.Key, [.. row]);
    }

    private static void Run<TFact, TContext>(ImmutableArray<Action<TFact, TContext>> finds, TFact fact, TContext analysis, bool visible) {
        if (visible) foreach (Action<TFact, TContext> find in finds) find(fact, analysis);
    }
}
