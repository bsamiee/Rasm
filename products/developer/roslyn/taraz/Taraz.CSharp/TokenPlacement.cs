using System.Collections.Immutable;
using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.CSharp;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArrowPlacementRule() : CompilationStartAnalyzer(Descriptors.ArrowPlacement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.SyntaxNode([SyntaxKind.ArrowExpressionClause], (node, analysis) => {
                if (node is ArrowExpressionClauseSyntax { ContainsDiagnostics: false, Parent: { } declaration } clause)
                    Placed(clause, declaration, host.Options.AnalyzerConfigOptionsProvider.GetOptions(node.SyntaxTree), analysis);
            }),
        ];

    private static void Placed(ArrowExpressionClauseSyntax clause, SyntaxNode declaration, AnalyzerConfigOptions options, SyntaxNodeAnalysisContext analysis) {
        SourceText text = clause.SyntaxTree.GetText(analysis.CancellationToken);
        (SyntaxToken arrow, SyntaxToken first, SyntaxToken end) = (clause.ArrowToken, clause.Expression.GetFirstToken(), clause.GetLastToken().GetNextToken());
        (TextLine head, TextLine held) = (text.Lines.GetLineFromPosition(arrow.GetPreviousToken().Span.End), text.Lines.GetLineFromPosition(arrow.SpanStart));
        int body = text.Lines.IndexOf(first.SpanStart);
        string indent = string.Concat(text.Lines.GetLineFromPosition(declaration.SpanStart).ToString().TakeWhile(char.IsWhiteSpace));
        string lead = text.ToString(TextSpan.FromBounds(held.Start, arrow.SpanStart));
        TextLine line = head.EndIncludingLineBreak > head.End || head.LineNumber is 0 ? head : text.Lines[head.LineNumber - 1];
        string breaking = text.ToString(TextSpan.FromBounds(line.End, line.EndIncludingLineBreak));
        string? unit = options.TryGetValue("indent_style", out string? style) && string.Equals(style, "tab", StringComparison.OrdinalIgnoreCase) ? "\t"
            : (Stated(options, "indent_size") ?? (options.TryGetValue("indent_size", out string? size) && string.Equals(size, "tab", StringComparison.OrdinalIgnoreCase)
                ? Stated(options, "tab_width") : null)) is { } spaces && spaces <= text.Length ? new string(' ', spaces) : null;
        int? width = Stated(options, "max_line_length");
        bool? joined = body != text.Lines.IndexOf(end.Span.End) ? false
            : width is { } limit ? arrow.GetPreviousToken().Span.End - head.Start + " => ".Length + (end.Span.End - first.SpanStart) <= limit
            : null;
        bool placed = joined switch {
            true => held.LineNumber == head.LineNumber && body == head.LineNumber,
            false => held.LineNumber == head.LineNumber + 1 && body == held.LineNumber
                && (unit is null ? lead.Length > indent.Length && string.IsNullOrWhiteSpace(lead) : string.Equals(lead, indent + unit, StringComparison.Ordinal)),
            null => true,
        };
        ImmutableArray<(SyntaxToken Token, string Whitespace)> gaps = (joined, unit, breaking) switch {
            (true, _, _) => [(arrow, " "), (first, " ")],
            (false, { } step, { Length: > 0 }) => [(arrow, breaking + indent + step), (first, " ")],
            _ => [],
        };
        IEnumerable<(SyntaxToken Token, string Whitespace)> Continuations(string step)
            => from token in clause.Expression.DescendantTokens().Skip(1)
               let start = token.GetPreviousToken().Span.End
               let previous = text.Lines.GetLineFromPosition(start)
               let current = text.Lines.GetLineFromPosition(token.SpanStart)
               where current.LineNumber > previous.LineNumber
               let whitespace = text.ToString(TextSpan.FromBounds(start, token.SpanStart))
               where string.IsNullOrWhiteSpace(whitespace)
               select (token, whitespace.Insert(current.Start - start, step));
        if (!placed && end.IsKind(SyntaxKind.SemicolonToken) && analysis.SemanticModel.GetDeclaredSymbol(declaration, analysis.CancellationToken) is { } declared)
            analysis.ReportDiagnostic(Descriptors.ArrowPlacement.With(
                arrow.GetLocation(), analysis.SemanticModel,
                [
                    .. gaps.Concat(!gaps.IsEmpty && joined is false && body == head.LineNumber && unit is not null ? Continuations(unit) : [])
                        .Where(gap => !string.Equals(
                            text.ToString(TextSpan.FromBounds(gap.Token.GetPreviousToken().Span.End, gap.Token.SpanStart)), gap.Whitespace, StringComparison.Ordinal))
                        .Select(static gap => Edits.Space(gap.Token, gap.Whitespace)),
                ],
                analysis.CancellationToken, DisplayName(AssociatedMember(declared)), (joined, width) switch {
                    (true, var columns) => string.Format(CultureInfo.InvariantCulture, "joins its signature line, as both fit in {0} columns", columns),
                    (_, { } columns) when body == text.Lines.IndexOf(end.Span.End)
                        => string.Format(CultureInfo.InvariantCulture, "opens the line after its signature one indent deeper, as the joined line passes {0} columns", columns),
                    _ => "opens the line after its signature one indent deeper, as its body spans lines",
                }));
    }

    private static int? Stated(AnalyzerConfigOptions options, string key)
        => options.TryGetValue(key, out string? value) && int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int stated) && stated > 0 ? stated : null;

}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaRule() : CompilationStartAnalyzer(Descriptors.TrailingComma) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.SyntaxNode(
                [
                    SyntaxKind.ObjectInitializerExpression, SyntaxKind.CollectionInitializerExpression, SyntaxKind.ArrayInitializerExpression, SyntaxKind.WithInitializerExpression,
                    SyntaxKind.CollectionExpression, SyntaxKind.AnonymousObjectCreationExpression, SyntaxKind.SwitchExpression,
                    SyntaxKind.PropertyPatternClause, SyntaxKind.EnumDeclaration,
                ],
                Listed),
        ];

    private static void Listed(SyntaxNode node, SyntaxNodeAnalysisContext analysis) {
        (SyntaxToken opening, SyntaxToken closing) = node switch {
            InitializerExpressionSyntax list => (list.OpenBraceToken, list.CloseBraceToken),
            CollectionExpressionSyntax list => (list.OpenBracketToken, list.CloseBracketToken),
            AnonymousObjectCreationExpressionSyntax list => (list.OpenBraceToken, list.CloseBraceToken),
            SwitchExpressionSyntax list => (list.OpenBraceToken, list.CloseBraceToken),
            PropertyPatternClauseSyntax list => (list.OpenBraceToken, list.CloseBraceToken),
            EnumDeclarationSyntax list => (list.OpenBraceToken, list.CloseBraceToken),
            _ => default,
        };
        SyntaxToken tail = closing.GetPreviousToken();
        bool present = tail.IsKind(SyntaxKind.CommaToken) && tail.Parent == node;
        SyntaxToken last = present ? tail.GetPreviousToken() : tail;
        TextLineCollection lines = node.SyntaxTree.GetText(analysis.CancellationToken).Lines;
        if (!node.ContainsDiagnostics && last != opening
            && (present
                ? lines.IndexOf(opening.SpanStart) == lines.IndexOf(closing.SpanStart)
                : lines.IndexOf(last.Span.End) < lines.IndexOf(closing.SpanStart) && !closing.LeadingTrivia.Any(static trivia =>
                    trivia.Kind() is SyntaxKind.IfDirectiveTrivia or SyntaxKind.ElifDirectiveTrivia or SyntaxKind.ElseDirectiveTrivia or SyntaxKind.EndIfDirectiveTrivia))
            && Edits.Comma(tail) is var edit)
            analysis.ReportDiagnostic(Descriptors.TrailingComma.With(
                edit.Target, analysis.SemanticModel, [edit], analysis.CancellationToken, closing, present ? "single-line" : "multi-line", present ? "drop" : "add"));
    }
}
