using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record SyntaxRule(ImmutableArray<SyntaxKind> Kinds, Func<SyntaxNode, SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
    private protected override IEnumerable<(SyntaxKind Kind, Func<SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find)> Parsed
        => Kinds.Select(kind => (kind, (Func<SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>>)(analysis => Find(analysis.Node, analysis))));
}

internal sealed record SymbolRule(ImmutableArray<SymbolKind> Kinds, Func<ISymbol, SymbolAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
    private protected override IEnumerable<(SymbolKind Kind, Func<SymbolAnalysisContext, IEnumerable<Diagnostic>> Find)> Declared
        => Kinds.Select(kind => (kind, (Func<SymbolAnalysisContext, IEnumerable<Diagnostic>>)(analysis => Find(analysis.Symbol, analysis))));
}

internal sealed record TreeRule(Func<SyntaxTree, SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
    private protected override IEnumerable<Func<SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>>> Written => [analysis => Find(analysis.Tree, analysis)];
}

internal sealed record BlockRule(Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
    private protected override IEnumerable<Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>>> Enclosed => [Find];
}

internal sealed record ScopeRule(SymbolKind Kind, Action<SymbolStartAnalysisContext> Open) : Rule {
    private protected override IEnumerable<(SymbolKind Kind, Action<SymbolStartAnalysisContext> Open)> Opened => [(Kind, Open)];
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleSuppressor(params SuppressionDescriptor[] suppressions) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [.. suppressions];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics)
            foreach (SuppressionDescriptor rule in SupportedSuppressions)
                if (string.Equals(rule.SuppressedDiagnosticId, diagnostic.Id, StringComparison.Ordinal) && Suppresses(rule, diagnostic, context))
                    context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);
}
