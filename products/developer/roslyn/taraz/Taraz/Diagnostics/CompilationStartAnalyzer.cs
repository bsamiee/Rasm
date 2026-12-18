using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MemberReferences(ImmutableArray<AnalyzerAction.MemberReference> actions) {
    private readonly ILookup<ISymbol, Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> _findsByMember = actions
        .SelectMany(static action => action.Members.Select(member => (Member: OriginalDeclaration(member), action.Find)))
        .ToLookup(static row => row.Member, static row => row.Find, SymbolEqualityComparer.Default);

    private readonly bool _hasInterfaceMember = actions.Any(static action => action.Members.Any(static member => member.ContainingType?.TypeKind is TypeKind.Interface));

    private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>>> _findsByTarget
        = new(SymbolEqualityComparer.Default);

    internal ImmutableArray<OperationKind> Kinds { get; } = [.. actions.SelectMany(static action => action.Members).SelectMany(ReferenceKinds).Distinct()];

    internal IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
        => TargetSymbol(operation) is { } target && _findsByTarget.GetOrAdd(OriginalDeclaration(target), FindsOf) is { IsEmpty: false } finds && !IsInside<INameOfOperation>(operation)
            ? finds.SelectMany(find => find(operation, analysis))
            : [];

    private ImmutableArray<Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> FindsOf(ISymbol target)
        => [
            .. (_hasInterfaceMember ? OverriddenOrImplementedMembers(target) : OverriddenMembersAndSelf(target))
                .SelectMany(member => _findsByMember[OriginalDeclaration(member)]).Distinct(),
        ];

    private static IEnumerable<OperationKind> ReferenceKinds(ISymbol member)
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
        MemberReferences references = new([.. actions.OfType<AnalyzerAction.MemberReference>()]);

        RegisterByKind(actions.OfType<AnalyzerAction.Operation>().Append(new(references.Kinds, references.Find)).Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterOperationAction(analysis => Report(finds.SelectMany(find => find(analysis.Operation, analysis)), analysis.ReportDiagnostic), kind));
        RegisterByKind(actions.OfType<AnalyzerAction.Syntax>().Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterSyntaxNodeAction(analysis => Report(finds.SelectMany(find => find(analysis.Node, analysis)), analysis.ReportDiagnostic), kind));
        RegisterByKind(actions.OfType<AnalyzerAction.Symbol>().Select(static action => (action.Kinds, action.Find)), (kind, finds)
            => start.RegisterSymbolAction(analysis => Report(finds.SelectMany(find => find(analysis.Symbol, analysis)), analysis.ReportDiagnostic), kind));

        foreach (AnalyzerAction.OperationBlock action in actions.OfType<AnalyzerAction.OperationBlock>())
            start.RegisterOperationBlockAction(block => Report(action.Find(block), block.ReportDiagnostic));
        foreach (AnalyzerAction.SyntaxTree action in actions.OfType<AnalyzerAction.SyntaxTree>())
            start.RegisterSyntaxTreeAction(tree => Report(action.Find(tree), tree.ReportDiagnostic));
        foreach (AnalyzerAction.NamedType action in actions.OfType<AnalyzerAction.NamedType>()) Register(start, action);

        foreach (AnalyzerAction.CompilationEnd action in actions.OfType<AnalyzerAction.CompilationEnd>()) Register(start, action.Open());
    }

    private static void Register(CompilationStartAnalysisContext start, AnalyzerAction.NamedType action) {
        ConcurrentDictionary<ISymbol, ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>>> scopes = new(SymbolEqualityComparer.Default);
        start.RegisterSymbolStartAction(type => Register(type, action, scopes), SymbolKind.NamedType);
    }

    private static void Register(CompilationStartAnalysisContext start, ScopeAnalyzer<CompilationAnalysisContext> scope) {
        if (!scope.Kinds.IsEmpty) start.RegisterOperationAction(scope.Collect, scope.Kinds);
        if (scope.ReadsBlocks) start.RegisterOperationBlockAction(scope.Collect);
        start.RegisterCompilationEndAction(end => Report(scope.Find(end), end.ReportDiagnostic));
    }

    private static void Register(
        SymbolStartAnalysisContext start, AnalyzerAction.NamedType action, ConcurrentDictionary<ISymbol, ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>>> scopes) {
        ScopeAnalyzer<SymbolAnalysisContext>? own = action.Open((INamedTypeSymbol)start.Symbol);
        ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>> open = [
            .. own is null ? [] : new[] { own },
            .. start.Symbol.ContainingType is { } container && scopes.TryGetValue(container, out ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>> containing) ? containing : [],
        ];
        if (open.IsEmpty) return;

        scopes.TryAdd(start.Symbol, open);
        foreach (ScopeAnalyzer<SymbolAnalysisContext> scope in open.Where(static scope => !scope.Kinds.IsEmpty)) start.RegisterOperationAction(scope.Collect, scope.Kinds);
        foreach (ScopeAnalyzer<SymbolAnalysisContext> scope in open.Where(static scope => scope.ReadsBlocks)) start.RegisterOperationBlockAction(scope.Collect);

        start.RegisterSymbolEndAction(end => {
            scopes.TryRemove(end.Symbol, out _);
            Report(own?.Find(end) ?? [], end.ReportDiagnostic);
        });
    }

    private static void RegisterByKind<TKind, TFind>(IEnumerable<(ImmutableArray<TKind> Kinds, TFind Find)> actions, Action<TKind, ImmutableArray<TFind>> register) {
        foreach (IGrouping<TKind, TFind> finds in
            from action in actions from kind in action.Kinds.Distinct() group action.Find by kind)
            register(finds.Key, [.. finds]);
    }

    private static void Report(IEnumerable<Diagnostic> diagnostics, Action<Diagnostic> report) {
        foreach (Diagnostic diagnostic in diagnostics) report(diagnostic);
    }
}
