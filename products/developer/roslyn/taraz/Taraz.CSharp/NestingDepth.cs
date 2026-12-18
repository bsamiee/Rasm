using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class NestingDepthRule() : CompilationStartAnalyzer(Descriptors.NestingDepth) {
    private static readonly ImmutableArray<SyntaxKind> s_members = [
        SyntaxKind.MethodDeclaration, SyntaxKind.ConstructorDeclaration, SyntaxKind.DestructorDeclaration, SyntaxKind.OperatorDeclaration,
        SyntaxKind.ConversionOperatorDeclaration, SyntaxKind.PropertyDeclaration, SyntaxKind.IndexerDeclaration, SyntaxKind.EventDeclaration,
        SyntaxKind.FieldDeclaration, SyntaxKind.EventFieldDeclaration, SyntaxKind.GlobalStatement,
    ];

    // --- [MATCHING]

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.SyntaxNode(s_members, (member, analysis) => {
                int limit = Limit(host.Options.AnalyzerConfigOptionsProvider.GetOptions(member.SyntaxTree));
                SourceText source = member.SyntaxTree.GetText(analysis.CancellationToken);
                foreach (SyntaxNode scope in Depth.Past(member, limit)) {
                    int start = scope.SpanStart;
                    int end = Math.Min(scope.Span.End, source.Lines.GetLineFromPosition(start).End);
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.NestingDepth, scope.GetFirstToken().GetLocation(),
                        source.ToString(TextSpan.FromBounds(start, end)).TrimEnd(' ', '\t', '{'), limit + 1));
                }
            }),
        ];

    private static int Limit(AnalyzerConfigOptions options)
        => options.TryGetValue("taraz_nesting_depth", out string? value) && int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int stated) && stated > 0
            ? stated
            : Depth.Limit;
}
