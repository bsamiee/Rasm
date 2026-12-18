using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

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
        ImmutableArray<AnalyzerAction.MemberReference> memberActions = [.. actions.OfType<AnalyzerAction.MemberReference>().Where(static action => !action.Members.IsEmpty)];
        if (!memberActions.IsEmpty && new MemberReferences(memberActions) is { Kinds.IsEmpty: false } references)
            start.RegisterOperationAction(analysis => {
                foreach (Diagnostic diagnostic in references.Find(analysis.Operation, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, references.Kinds);

        foreach (AnalyzerAction.Operation action in actions.OfType<AnalyzerAction.Operation>().Where(static action => !action.Kinds.IsEmpty))
            start.RegisterOperationAction(analysis => {
                foreach (Diagnostic diagnostic in action.Find(analysis.Operation, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, [.. action.Kinds.Distinct()]);

        foreach (AnalyzerAction.Syntax action in actions.OfType<AnalyzerAction.Syntax>().Where(static action => !action.Kinds.IsEmpty))
            start.RegisterSyntaxNodeAction(analysis => {
                foreach (Diagnostic diagnostic in action.Find(analysis.Node, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, action.Kinds.Distinct().ToImmutableArray());

        foreach (AnalyzerAction.Symbol action in actions.OfType<AnalyzerAction.Symbol>().Where(static action => !action.Kinds.IsEmpty))
            start.RegisterSymbolAction(analysis => {
                foreach (Diagnostic diagnostic in action.Find(analysis.Symbol, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, [.. action.Kinds.Distinct()]);

        foreach (AnalyzerAction.OperationBlock action in actions.OfType<AnalyzerAction.OperationBlock>())
            start.RegisterOperationBlockAction(block => {
                foreach (Diagnostic diagnostic in action.Find(block)) block.ReportDiagnostic(diagnostic);
            });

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
        start.RegisterCompilationEndAction(end => {
            foreach (Diagnostic diagnostic in scope.Find(end)) end.ReportDiagnostic(diagnostic);
        });
    }

    private static void Register(
        SymbolStartAnalysisContext start, AnalyzerAction.NamedType action, ConcurrentDictionary<ISymbol, ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>>> scopes) {
        INamedTypeSymbol symbol = (INamedTypeSymbol)start.Symbol;
        ScopeAnalyzer<SymbolAnalysisContext>? own = action.Open(symbol);
        ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>> open = [
            .. own is null ? [] : new[] { own },
            .. symbol.ContainingType is { } container && scopes.TryGetValue(container, out ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>> containing) ? containing : [],
        ];
        if (open.IsEmpty) return;

        bool hasNestedTypes = !symbol.GetTypeMembers().IsEmpty;
        if (hasNestedTypes) scopes.TryAdd(symbol, open);
        foreach (ScopeAnalyzer<SymbolAnalysisContext> scope in open.Where(static scope => !scope.Kinds.IsEmpty)) start.RegisterOperationAction(scope.Collect, scope.Kinds);
        foreach (ScopeAnalyzer<SymbolAnalysisContext> scope in open.Where(static scope => scope.ReadsBlocks)) start.RegisterOperationBlockAction(scope.Collect);

        if (own is not null || hasNestedTypes)
            start.RegisterSymbolEndAction(end => {
                if (hasNestedTypes) scopes.TryRemove(end.Symbol, out _);
                if (own is null) return;
                foreach (Diagnostic diagnostic in own.Find(end)) end.ReportDiagnostic(diagnostic);
            });
    }

    private sealed class MemberReferences(ImmutableArray<AnalyzerAction.MemberReference> actions) {
        private readonly ILookup<ISymbol, Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> _findsByMember = actions
            .SelectMany(static action => action.Members.Select(member => (Member: OriginalDeclaration(member), action.Find)))
            .ToLookup(static row => row.Member, static row => row.Find, SymbolEqualityComparer.Default);

        private readonly bool _hasInterfaceMember = actions.Any(static action => action.Members.Any(static member => member.ContainingType?.TypeKind is TypeKind.Interface));

        private readonly ConcurrentDictionary<ISymbol, ImmutableArray<Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>>> _findsByTarget
            = new(SymbolEqualityComparer.Default);

        internal ImmutableArray<OperationKind> Kinds { get; } = [.. actions.SelectMany(static action => action.Members).SelectMany(ReferenceKinds).Distinct()];

        internal IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => TargetSymbol(operation) is { } target && OriginalDeclaration(target) is var declaration
                && (_findsByTarget.TryGetValue(declaration, out ImmutableArray<Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>>> finds)
                    ? finds
                    : _findsByTarget.GetOrAdd(declaration, FindsOf)) is { IsEmpty: false } matched
                && !IsInside<INameOfOperation>(operation)
                ? matched is [var single] ? single(operation, analysis) : matched.SelectMany(find => find(operation, analysis))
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
                IMethodSymbol { MethodKind: MethodKind.UserDefinedOperator } operatorMethod => operatorMethod switch {
                    {
                        Name: WellKnownMemberNames.IncrementOperatorName or WellKnownMemberNames.CheckedIncrementOperatorName
                        or WellKnownMemberNames.IncrementAssignmentOperatorName or WellKnownMemberNames.CheckedIncrementAssignmentOperatorName
                    } => [OperationKind.Increment],
                    {
                        Name: WellKnownMemberNames.DecrementOperatorName or WellKnownMemberNames.CheckedDecrementOperatorName
                        or WellKnownMemberNames.DecrementAssignmentOperatorName or WellKnownMemberNames.CheckedDecrementAssignmentOperatorName
                    } => [OperationKind.Decrement],
                    { IsStatic: false, Parameters.Length: 1 } => [OperationKind.CompoundAssignment],
                    {
                        IsStatic: true, Parameters.Length: 2,
                        Name: WellKnownMemberNames.EqualityOperatorName or WellKnownMemberNames.InequalityOperatorName
                            or WellKnownMemberNames.LessThanOperatorName or WellKnownMemberNames.GreaterThanOperatorName
                            or WellKnownMemberNames.LessThanOrEqualOperatorName or WellKnownMemberNames.GreaterThanOrEqualOperatorName,
                    } => [OperationKind.Binary],
                    { IsStatic: true, Parameters.Length: 2 } => [OperationKind.Binary, OperationKind.CompoundAssignment],
                    _ => [OperationKind.Unary],
                },
                IMethodSymbol => [OperationKind.Invocation, OperationKind.MethodReference],
                IPropertySymbol => [OperationKind.PropertyReference],
                IFieldSymbol => [OperationKind.FieldReference],
                IEventSymbol => [OperationKind.EventReference],
                _ => [],
            };
    }
}
