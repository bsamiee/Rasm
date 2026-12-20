using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record AnalyzerAction {
    internal sealed record MemberReference(ImmutableArray<ISymbol> Members, Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>> Find) : AnalyzerAction;

    internal sealed record Operation(ImmutableArray<OperationKind> Kinds, Func<IOperation, OperationAnalysisContext, IEnumerable<Diagnostic>> Find) : AnalyzerAction;

    internal sealed record Syntax(ImmutableArray<SyntaxKind> Kinds, Func<SyntaxNode, SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find) : AnalyzerAction;

    internal sealed record Symbol(ImmutableArray<SymbolKind> Kinds, Func<ISymbol, SymbolAnalysisContext, IEnumerable<Diagnostic>> Find) : AnalyzerAction;

    internal sealed record OperationBlock(Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>> Find) : AnalyzerAction;

    internal sealed record NamedType(Func<INamedTypeSymbol, ScopeAnalyzer<SymbolAnalysisContext>?> Open) : AnalyzerAction;

    internal sealed record CompilationEnd(Func<ScopeAnalyzer<CompilationAnalysisContext>> Open) : AnalyzerAction;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class ScopeAnalyzer<TEnd> {
    internal virtual ImmutableArray<OperationKind> Kinds => [];

    internal virtual ImmutableArray<SymbolKind> SymbolKinds => [];

    internal virtual bool ReadsBlocks => false;

    internal abstract void Collect(OperationAnalysisContext analysis);

    internal abstract void Collect(SymbolAnalysisContext analysis);

    internal abstract void Collect(OperationBlockAnalysisContext block);

    internal abstract IEnumerable<Diagnostic> Find(TEnd end);
}

internal abstract class ScopeAnalyzer<TFact, TEnd> : ScopeAnalyzer<TEnd> {
    private readonly ConcurrentQueue<TFact> _facts = new();

    internal sealed override void Collect(OperationAnalysisContext analysis) => Collect(Facts(analysis.Operation, analysis));

    internal sealed override void Collect(SymbolAnalysisContext analysis) => Collect(Facts(analysis.Symbol, analysis));

    internal sealed override void Collect(OperationBlockAnalysisContext block) => Collect(Facts(block));

    private void Collect(IEnumerable<TFact> facts) {
        foreach (TFact fact in facts) _facts.Enqueue(fact);
    }

    internal sealed override IEnumerable<Diagnostic> Find(TEnd end) => Find([.. _facts], end);

    protected virtual IEnumerable<TFact> Facts(IOperation operation, OperationAnalysisContext analysis) => [];

    protected virtual IEnumerable<TFact> Facts(ISymbol symbol, SymbolAnalysisContext analysis) => [];

    protected virtual IEnumerable<TFact> Facts(OperationBlockAnalysisContext block) => [];

    protected abstract IEnumerable<Diagnostic> Find(ImmutableArray<TFact> facts, TEnd end);
}
