using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record AnalyzerAction {
    internal sealed record MemberReference(ImmutableArray<ISymbol> Members, Action<IOperation, OperationAnalysisContext> Find) : AnalyzerAction;

    internal sealed record Operation(ImmutableArray<OperationKind> Kinds, Action<IOperation, OperationAnalysisContext> Find) : AnalyzerAction;

    internal sealed record SyntaxNode(ImmutableArray<SyntaxKind> Kinds, Action<Microsoft.CodeAnalysis.SyntaxNode, SyntaxNodeAnalysisContext> Find) : AnalyzerAction;

    internal sealed record Symbol(ImmutableArray<SymbolKind> Kinds, Action<ISymbol, SymbolAnalysisContext> Find) : AnalyzerAction;

    internal sealed record OperationBlock(Action<OperationBlockAnalysisContext> Find) : AnalyzerAction;

    internal sealed record CodeBlock(Action<Microsoft.CodeAnalysis.SyntaxNode, CodeBlockAnalysisContext> Find) : AnalyzerAction;

    internal sealed record SymbolStart(Action<SymbolStartAnalysisContext> Open) : AnalyzerAction;

    internal sealed record SyntaxTree(Action<SyntaxTreeAnalysisContext> Find) : AnalyzerAction;

    internal sealed record CompilationEnd(Func<CompilationAnalyzer> Open) : AnalyzerAction;
}

internal abstract class CompilationAnalyzer {
    internal abstract ImmutableArray<OperationKind> Kinds { get; }

    internal abstract void Analyze(IOperation found, OperationAnalysisContext analysis);

    internal abstract void End(CompilationAnalysisContext end);
}
