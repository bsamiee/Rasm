using System.Collections.Immutable;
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

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Syntax(s_members, (member, analysis) => {
                int limit = host.Options.AnalyzerConfigOptionsProvider.GetOptions(member.SyntaxTree).PositiveInteger("taraz_nesting_depth") ?? Depth.Limit;
                SourceText text = member.SyntaxTree.GetText(analysis.CancellationToken);
                return from scope in Depth.Past(member, limit)
                       let firstLine = TextSpan.FromBounds(scope.SpanStart, Math.Min(scope.Span.End, text.Lines.GetLineFromPosition(scope.SpanStart).End))
                       select Diagnostic.Create(
                           Descriptors.NestingDepth, scope.GetFirstToken().GetLocation(), text.ToString(firstLine).TrimEnd(' ', '\t', '{'), limit + 1);
            }),
        ];
}
