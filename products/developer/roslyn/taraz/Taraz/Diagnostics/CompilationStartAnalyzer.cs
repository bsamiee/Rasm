using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz;

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class CompilationStartAnalyzer(params DiagnosticDescriptor[] rules) : DiagnosticAnalyzer {
    public sealed override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics { get; } = [.. rules];

    internal virtual GeneratedCodeAnalysisFlags GeneratedCodeAnalysis => GeneratedCodeAnalysisFlags.None;

    public sealed override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysis);
        context.RegisterCompilationStartAction(start => {
            CompilationStart host = new(start.Compilation, start.Options, SupportedDiagnostics);
            Register(start, host, [.. Actions(host, start.CancellationToken)]);
        });
    }

    internal abstract IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token);

    private static void Register(CompilationStartAnalysisContext start, CompilationStart host, ImmutableArray<AnalyzerAction> actions) {
        ImmutableArray<AnalyzerAction.MemberReference> references = [.. actions.OfType<AnalyzerAction.MemberReference>()];
        IEnumerable<AnalyzerAction.Operation> operations = actions.OfType<AnalyzerAction.Operation>();
        foreach (AnalyzerAction.Operation operation in (references.IsEmpty ? operations
            : operations.Append(host.Table(static context => new MemberDispatch(context.Compilation)).Bind(references))).Where(static action => !action.Kinds.IsEmpty))
            start.RegisterOperationAction(analysis => {
                foreach (Diagnostic diagnostic in operation.Find(analysis.Operation, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, [.. operation.Kinds.Distinct()]);
        foreach (AnalyzerAction.Syntax syntax in actions.OfType<AnalyzerAction.Syntax>().Where(static action => !action.Kinds.IsEmpty))
            start.RegisterSyntaxNodeAction(analysis => {
                foreach (Diagnostic diagnostic in syntax.Find(analysis.Node, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, [.. syntax.Kinds.Distinct()]);
        foreach (AnalyzerAction.Symbol symbol in actions.OfType<AnalyzerAction.Symbol>().Where(static action => !action.Kinds.IsEmpty))
            start.RegisterSymbolAction(analysis => {
                foreach (Diagnostic diagnostic in symbol.Find(analysis.Symbol, analysis)) analysis.ReportDiagnostic(diagnostic);
            }, [.. symbol.Kinds.Distinct()]);
        foreach (AnalyzerAction.OperationBlock block in actions.OfType<AnalyzerAction.OperationBlock>())
            start.RegisterOperationBlockAction(analysis => {
                foreach (Diagnostic diagnostic in block.Find(analysis)) analysis.ReportDiagnostic(diagnostic);
            });
        foreach (AnalyzerAction.NamedType type in actions.OfType<AnalyzerAction.NamedType>()) Register(start, type);
        foreach (AnalyzerAction.CompilationEnd end in actions.OfType<AnalyzerAction.CompilationEnd>()) Register(start, end.Open());
    }

    private static void Register(CompilationStartAnalysisContext start, AnalyzerAction.NamedType action) {
        ConcurrentDictionary<ISymbol, ImmutableArray<ScopeAnalyzer<SymbolAnalysisContext>>> scopes = new(SymbolEqualityComparer.Default);
        start.RegisterSymbolStartAction(type => Register(type, action, scopes), SymbolKind.NamedType);
    }

    private static void Register(CompilationStartAnalysisContext start, ScopeAnalyzer<CompilationAnalysisContext> scope) {
        if (!scope.Kinds.IsEmpty) start.RegisterOperationAction(scope.Collect, scope.Kinds);
        if (!scope.SymbolKinds.IsEmpty) start.RegisterSymbolAction(scope.Collect, scope.SymbolKinds);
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
}
