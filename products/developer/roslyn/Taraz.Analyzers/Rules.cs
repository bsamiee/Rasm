using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class RuleSuppressor(params SuppressionDescriptor[] suppressions) : DiagnosticSuppressor {
    public sealed override ImmutableArray<SuppressionDescriptor> SupportedSuppressions { get; } = [.. suppressions];

    public sealed override void ReportSuppressions(SuppressionAnalysisContext context) {
        Host host = new(context.Compilation, context.Options, []);
        foreach (Diagnostic diagnostic in context.ReportedDiagnostics)
            foreach (SuppressionDescriptor rule in SupportedSuppressions)
                if (string.Equals(rule.SuppressedDiagnosticId, diagnostic.Id, StringComparison.Ordinal) && Suppresses(rule, diagnostic, host, context))
                    context.ReportSuppression(Suppression.Create(rule, diagnostic));
    }

    private protected abstract bool Suppresses(SuppressionDescriptor rule, Diagnostic diagnostic, Host host, SuppressionAnalysisContext context);

    private protected static SyntaxNode? Site(Diagnostic diagnostic, CancellationToken token)
        => diagnostic.Location.SourceTree?.GetRoot(token).FindNode(diagnostic.Location.SourceSpan, getInnermostNodeForTie: true);
}
