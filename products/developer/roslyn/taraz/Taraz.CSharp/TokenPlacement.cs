using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.CSharp;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EditorConfigOptions {
    extension(AnalyzerConfigOptions options) {
        internal int? PositiveInteger(string key)
            => options.TryGetValue(key, out string? value) && int.TryParse(value, NumberStyles.None, CultureInfo.InvariantCulture, out int number) && number > 0 ? number : null;

        internal bool IsTab(string key) => options.TryGetValue(key, out string? value) && string.Equals(value, "tab", StringComparison.OrdinalIgnoreCase);
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ArrowPlacementRule() : CompilationStartAnalyzer(Descriptors.ArrowPlacement) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Syntax([SyntaxKind.ArrowExpressionClause], (node, analysis)
                => node is ArrowExpressionClauseSyntax { ContainsDiagnostics: false, Parent: { } declaration } clause
                    && clause.GetLastToken().GetNextToken().IsKind(SyntaxKind.SemicolonToken)
                    && analysis.SemanticModel.GetDeclaredSymbol(declaration, analysis.CancellationToken) is { } member
                        ? Find(clause, declaration, AssociatedMember(member), host.Options.AnalyzerConfigOptionsProvider.GetOptions(node.SyntaxTree), analysis)
                        : []),
        ];

    private static IEnumerable<Diagnostic> Find(
        ArrowExpressionClauseSyntax clause, SyntaxNode declaration, ISymbol member, AnalyzerConfigOptions options, SyntaxNodeAnalysisContext analysis) {
        SourceText text = clause.SyntaxTree.GetText(analysis.CancellationToken);
        TextLineCollection lines = text.Lines;
        (SyntaxToken arrow, SyntaxToken body) = (clause.ArrowToken, clause.Expression.GetFirstToken());
        (int signatureEnd, int bodyEnd) = (arrow.GetPreviousToken().Span.End, clause.GetLastToken().GetNextToken().Span.End);
        (int signatureLine, int arrowLine, int bodyLine) = (lines.IndexOf(signatureEnd), lines.IndexOf(arrow.SpanStart), lines.IndexOf(body.SpanStart));
        string indent = string.Concat(lines.GetLineFromPosition(declaration.SpanStart).ToString().TakeWhile(char.IsWhiteSpace));
        string arrowIndent = text.ToString(TextSpan.FromBounds(lines[arrowLine].Start, arrow.SpanStart));
        TextLine brokenLine = lines[Math.Min(signatureLine, Math.Max(lines.Count - 2, 0))];
        string lineBreak = text.ToString(TextSpan.FromBounds(brokenLine.End, brokenLine.EndIncludingLineBreak));
        string? indentUnit = options.IsTab("indent_style") ? "\t"
            : (options.IsTab("indent_size") ? options.PositiveInteger("tab_width") : options.PositiveInteger("indent_size")) is { } spaces && spaces <= text.Length ? new string(' ', spaces)
            : null;
        int? width = options.PositiveInteger("max_line_length");
        bool isSingleLine = bodyLine == lines.IndexOf(bodyEnd);
        bool? joins = !isSingleLine ? false
            : width is { } limit ? signatureEnd - lines[signatureLine].Start + " => ".Length + (bodyEnd - body.SpanStart) <= limit
            : null;
        bool isPlaced = joins switch {
            true => arrowLine == signatureLine && bodyLine == signatureLine,
            false => arrowLine == signatureLine + 1 && bodyLine == arrowLine
                && (indentUnit is null
                    ? arrowIndent.Length > indent.Length && string.IsNullOrWhiteSpace(arrowIndent)
                    : string.Equals(arrowIndent, indent + indentUnit, StringComparison.Ordinal)),
            null => true,
        };
        IEnumerable<(SyntaxToken Token, string Whitespace)> placements = (joins, indentUnit, lineBreak) switch {
            (true, _, _) => [(arrow, " "), (body, " ")],
            (false, { } step, { Length: > 0 }) => [
                (arrow, lineBreak + indent + step), (body, " "),
                .. from token in clause.Expression.DescendantTokens().Skip(1)
                   where bodyLine == signatureLine
                   let previous = token.GetPreviousToken().Span.End
                   let line = lines.GetLineFromPosition(token.SpanStart)
                   where line.LineNumber > lines.IndexOf(previous)
                   let whitespace = text.ToString(TextSpan.FromBounds(previous, token.SpanStart))
                   where string.IsNullOrWhiteSpace(whitespace)
                   select (token, whitespace.Insert(line.Start - previous, step)),
            ],
            _ => [],
        };
        return isPlaced ? [] : [
            Descriptors.ArrowPlacement.With(
                arrow.GetLocation(), analysis.SemanticModel,
                [
                    .. placements.Where(placement => !string.Equals(
                            text.ToString(TextSpan.FromBounds(placement.Token.GetPreviousToken().Span.End, placement.Token.SpanStart)), placement.Whitespace, StringComparison.Ordinal))
                        .Select(static placement => Edits.Space(placement.Token, placement.Whitespace)),
                ],
                analysis.CancellationToken, DisplayName(member), (joins, width) switch {
                    (true, var columns) => string.Format(CultureInfo.InvariantCulture, "joins its signature line, as both fit in {0} columns", columns),
                    (_, { } columns) when isSingleLine
                        => string.Format(CultureInfo.InvariantCulture, "opens the line after its signature one indent deeper, as the joined line passes {0} columns", columns),
                    _ => "opens the line after its signature one indent deeper, as its body spans lines",
                }),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TrailingCommaRule() : CompilationStartAnalyzer(Descriptors.TrailingComma) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Syntax(
                [
                    SyntaxKind.ObjectInitializerExpression, SyntaxKind.CollectionInitializerExpression, SyntaxKind.ArrayInitializerExpression, SyntaxKind.WithInitializerExpression,
                    SyntaxKind.CollectionExpression, SyntaxKind.AnonymousObjectCreationExpression, SyntaxKind.SwitchExpression,
                    SyntaxKind.PropertyPatternClause, SyntaxKind.EnumDeclaration,
                ],
                static (list, analysis) => {
                    SyntaxToken opening = list.ChildTokens().FirstOrDefault(static child => child.Kind() is SyntaxKind.OpenBraceToken or SyntaxKind.OpenBracketToken);
                    SyntaxToken closing = list.ChildTokens().LastOrDefault(static child => child.Kind() is SyntaxKind.CloseBraceToken or SyntaxKind.CloseBracketToken);
                    SyntaxToken tail = closing.GetPreviousToken();
                    bool hasComma = tail.IsKind(SyntaxKind.CommaToken) && tail.Parent == list;
                    SyntaxToken last = hasComma ? tail.GetPreviousToken() : tail;
                    TextLineCollection lines = list.SyntaxTree.GetText(analysis.CancellationToken).Lines;
                    return !list.ContainsDiagnostics && last != opening
                        && (hasComma
                            ? lines.IndexOf(opening.SpanStart) == lines.IndexOf(closing.SpanStart)
                            : lines.IndexOf(last.Span.End) < lines.IndexOf(closing.SpanStart) && !closing.LeadingTrivia.Any(static trivia => trivia.Kind()
                                is SyntaxKind.IfDirectiveTrivia or SyntaxKind.ElifDirectiveTrivia or SyntaxKind.ElseDirectiveTrivia or SyntaxKind.EndIfDirectiveTrivia))
                        && Edits.Comma(tail) is var edit
                            ? [
                                Descriptors.TrailingComma.With(
                                    edit.Target, analysis.SemanticModel, [edit], analysis.CancellationToken, closing, hasComma ? "single-line" : "multi-line", hasComma ? "drop" : "add"),
                            ]
                            : [];
                }),
        ];
}
