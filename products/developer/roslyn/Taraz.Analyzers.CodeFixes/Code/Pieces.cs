using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Simplification;

namespace Taraz.Analyzers.CodeFixes.Code;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Pieces {
    internal static SyntaxTriviaList Relocated(IEnumerable<SyntaxTrivia> triviaList)
        => SyntaxFactory.TriviaList(triviaList.SkipWhile(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia) || trivia.IsKind(SyntaxKind.EndOfLineTrivia)));

    internal static ParenthesizedExpressionSyntax Parenthesized(ExpressionSyntax expression)
        => SyntaxFactory.ParenthesizedExpression(Punctuation(SyntaxKind.OpenParenToken), expression.WithoutTrivia(), Punctuation(SyntaxKind.CloseParenToken))
            .WithTriviaFrom(expression).WithAdditionalAnnotations(Simplifier.Annotation);

    internal static SyntaxToken Punctuation(SyntaxKind kind) => SyntaxFactory.Token(default, kind, default);

    internal static SeparatedSyntaxList<T> Separated<T>(IEnumerable<T> nodes) where T : SyntaxNode
        => SyntaxFactory.SeparatedList<T>(nodes.SelectMany(static IEnumerable<SyntaxNodeOrToken> (node, index) => index is 0 ? [node] : [Punctuation(SyntaxKind.CommaToken), node]));

    internal static TypeSyntax TypeExpression(SyntaxGenerator generator, ITypeSymbol type) => ((TypeSyntax)generator.TypeExpression(type)).NormalizeWhitespace().WithoutLeadingTrivia();
}
