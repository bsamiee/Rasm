using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal abstract partial record Rule {
    internal sealed record Nodes(ImmutableArray<SyntaxKind> Kinds, Func<SyntaxNode, SyntaxNodeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSyntaxNodeAction(analysis => Emit(Find(analysis.Node, analysis), analysis.ReportDiagnostic), Kinds);
    }

    internal sealed record Symbols(ImmutableArray<SymbolKind> Kinds, Func<ISymbol, SymbolAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSymbolAction(analysis => Emit(Find(analysis.Symbol, analysis), analysis.ReportDiagnostic), Kinds);
    }

    internal sealed record Trees(Func<SyntaxTree, SyntaxTreeAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterSyntaxTreeAction(analysis => Emit(Find(analysis.Tree, analysis), analysis.ReportDiagnostic));
    }

    internal sealed record Blocks(Func<OperationBlockAnalysisContext, IEnumerable<Diagnostic>> Find) : Rule {
        internal override void Register(CompilationStartAnalysisContext start)
            => start.RegisterOperationBlockAction(analysis => Emit(Find(analysis), analysis.ReportDiagnostic));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleSuppressor(params SuppressionDescriptor[] suppressions) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [.. suppressions];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context)
        => Emit(
            from diagnostic in context.ReportedDiagnostics
            from rule in SupportedSuppressions
            where string.Equals(rule.SuppressedDiagnosticId, diagnostic.Id, StringComparison.Ordinal) && Suppresses(rule, diagnostic, context)
            select Suppression.Create(rule, diagnostic),
            context.ReportSuppression);

    private protected abstract bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);
}
