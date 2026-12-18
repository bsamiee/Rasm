using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class Calls(ImmutableArray<AnalyzerAction.MemberReference> rules) {
    private readonly ILookup<ISymbol, Action<IOperation, OperationAnalysisContext>> _rows = rules
        .SelectMany(static rule => rule.Members.Select(member => (Member: OriginalDeclaration(member), rule.Find)))
        .ToLookup(static row => row.Member, static row => row.Find, SymbolEqualityComparer.Default);

    private readonly bool _interfaces = rules.Any(static rule => rule.Members.Any(static member => member.ContainingType?.TypeKind is TypeKind.Interface));

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Action<IOperation, OperationAnalysisContext>>> _finds = new(SymbolEqualityComparer.Default);

    internal ImmutableArray<OperationKind> Kinds { get; } = [.. rules.SelectMany(static rule => rule.Members).SelectMany(Appearing).Distinct()];

    internal void Find(IOperation operation, OperationAnalysisContext analysis) {
        if (TargetSymbol(operation) is not { } target) return;

        ISymbol member = OriginalDeclaration(target);
        if (!_finds.TryGetValue(member, out ImmutableArray<Action<IOperation, OperationAnalysisContext>> finds))
            finds = _finds.GetOrAdd(member, Answering);
        if (!finds.IsEmpty && !IsInside<INameOfOperation>(operation))
            foreach (Action<IOperation, OperationAnalysisContext> find in finds) find(operation, analysis);
    }

    private ImmutableArray<Action<IOperation, OperationAnalysisContext>> Answering(ISymbol target)
        => [.. OverriddenMembersAndSelf(target).SelectMany(held => _rows[OriginalDeclaration(held)].Concat(
            _interfaces && held.ContainingType is { AllInterfaces.IsEmpty: false }
                ? ImplementedInterfaceMembers(held).SelectMany(contract => _rows[OriginalDeclaration(contract)])
                : [])).Distinct()];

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

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class CompilationStartAnalyzer(params DiagnosticDescriptor[] rules) : DiagnosticAnalyzer {
    public sealed override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; } = [.. rules];

    internal virtual GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.None;

    public sealed override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysis);
        context.RegisterCompilationStartAction(start
            => Register(start, [.. Actions(new CompilationStart(start.Compilation, start.Options, SupportedDiagnostics), start.CancellationToken)]));
    }

    internal abstract IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token);

    private static void Register(CompilationStartAnalysisContext start, ImmutableArray<AnalyzerAction> actions) {
        Calls calls = new([.. actions.OfType<AnalyzerAction.MemberReference>()]);
        ImmutableArray<CompilationAnalyzer> analyzers = [.. actions.OfType<AnalyzerAction.CompilationEnd>().Select(static action => action.Open())];
        ImmutableArray<AnalyzerAction.Operation> operations = [
            .. actions.OfType<AnalyzerAction.Operation>(), new(calls.Kinds, calls.Find),
            .. analyzers.Select(static analyzer => new AnalyzerAction.Operation(analyzer.Kinds, analyzer.Analyze)),
        ];

        Tabled(operations.Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterOperationAction(analysis => Run(finds, analysis.Operation, analysis), kind));
        Tabled(actions.OfType<AnalyzerAction.SyntaxNode>().Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterSyntaxNodeAction(analysis => Run(finds, analysis.Node, analysis), kind));
        Tabled(actions.OfType<AnalyzerAction.Symbol>().Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterSymbolAction(analysis => Run(finds, analysis.Symbol, analysis), kind));
        foreach (AnalyzerAction.OperationBlock action in actions.OfType<AnalyzerAction.OperationBlock>()) start.RegisterOperationBlockAction(action.Find);
        foreach (AnalyzerAction.CodeBlock action in actions.OfType<AnalyzerAction.CodeBlock>())
            start.RegisterCodeBlockAction(analysis => action.Find(analysis.CodeBlock, analysis));
        foreach (AnalyzerAction.SymbolStart action in actions.OfType<AnalyzerAction.SymbolStart>()) start.RegisterSymbolStartAction(action.Open, SymbolKind.NamedType);
        foreach (AnalyzerAction.SyntaxTree action in actions.OfType<AnalyzerAction.SyntaxTree>()) start.RegisterSyntaxTreeAction(action.Find);
        foreach (CompilationAnalyzer analyzer in analyzers) start.RegisterCompilationEndAction(analyzer.End);
    }

    private static void Tabled<TKind, TFind>(IEnumerable<(ImmutableArray<TKind> Kinds, TFind Find)> rules, Action<TKind, ImmutableArray<TFind>> register) {
        foreach (IGrouping<TKind, TFind> row in
            from rule in rules from kind in rule.Kinds.Distinct() group rule.Find by kind)
            register(row.Key, [.. row]);
    }

    private static void Run<TFact, TContext>(ImmutableArray<Action<TFact, TContext>> finds, TFact fact, TContext analysis) {
        foreach (Action<TFact, TContext> find in finds) find(fact, analysis);
    }
}
