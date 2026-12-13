using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeActions;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Simplification;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.CodeFixes;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Fix(
    DiagnosticDescriptor Rule,
    Func<SyntaxNode, SyntaxGenerator, string> Title,
    Func<Document, ImmutableArray<Diagnostic>, CancellationToken, Task<Document>> Change);

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class RuleCodeFix : CodeFixProvider {
    private readonly ImmutableDictionary<string, Fix> _fixes;

    private protected RuleCodeFix(params Fix[] fixes) {
        _fixes = fixes.ToImmutableDictionary(static fix => fix.Rule.Id, StringComparer.Ordinal);
        FixableDiagnosticIds = [.. _fixes.Keys];
    }

    // --- [REGISTRATION]

    public sealed override ImmutableArray<string> FixableDiagnosticIds { get; }

    public sealed override FixAllProvider GetFixAllProvider() =>
        FixAllProvider.Create((context, document, diagnostics) =>
            FixedAsync(document, context.CodeActionEquivalenceKey!, [.. diagnostics.Where(diagnostic => string.Equals(diagnostic.Id, context.CodeActionEquivalenceKey, StringComparison.Ordinal))], context.CancellationToken)!,
            [.. WellKnownFixAllProviders.BatchFixer.GetSupportedFixAllScopes()]);

    public sealed override async Task RegisterCodeFixesAsync(CodeFixContext context) {
        SyntaxNode root = (await context.Document.GetSyntaxRootAsync(context.CancellationToken).ConfigureAwait(false))!;
        SyntaxGenerator generator = SyntaxGenerator.GetGenerator(context.Document);
        foreach (Diagnostic diagnostic in context.Diagnostics)
            context.RegisterCodeFix(
                CodeAction.Create(_fixes[diagnostic.Id].Title(Site(root, diagnostic.Location), generator), token => FixedAsync(context.Document, diagnostic.Id, [diagnostic], token), diagnostic.Id), diagnostic);
    }

    // --- [SYNTAX]

    protected static SyntaxNode Site(SyntaxNode root, Location location) => root.FindNode(location.SourceSpan, getInnermostNodeForTie: true);

    private protected static SyntaxTriviaList Relocated(IEnumerable<SyntaxTrivia> triviaList) =>
        SyntaxFactory.TriviaList(triviaList.SkipWhile(static trivia => trivia.IsKind(SyntaxKind.WhitespaceTrivia) || trivia.IsKind(SyntaxKind.EndOfLineTrivia)));

    protected static SyntaxTriviaList Following(IEnumerable<SyntaxTrivia> triviaList) =>
        Relocated(triviaList) switch { { Count: 0 } empty => empty, var trivia => trivia.Insert(0, SyntaxFactory.Space) };

    protected static T Extracted<T>(SyntaxNode owner, T value) where T : SyntaxNode =>
        value.WithLeadingTrivia(owner.GetLeadingTrivia().Concat(Relocated(owner.DescendantTrivia(TextSpan.FromBounds(owner.SpanStart, value.SpanStart)))))
            .WithTrailingTrivia(Following(owner.DescendantTrivia(TextSpan.FromBounds(value.Span.End, owner.Span.End))).Concat(owner.GetTrailingTrivia()));

    private protected static ParenthesizedExpressionSyntax Parenthesized(ExpressionSyntax expression) =>
        SyntaxFactory.ParenthesizedExpression(Punctuation(SyntaxKind.OpenParenToken), expression.WithoutTrivia(), Punctuation(SyntaxKind.CloseParenToken))
            .WithTriviaFrom(expression).WithAdditionalAnnotations(Simplifier.Annotation);

    private protected static SyntaxToken Punctuation(SyntaxKind kind) => SyntaxFactory.Token(default, kind, default);

    private protected static SeparatedSyntaxList<T> Separated<T>(IEnumerable<T> nodes) where T : SyntaxNode =>
        SyntaxFactory.SeparatedList<T>(nodes.SelectMany(static IEnumerable<SyntaxNodeOrToken> (node, index) => index is 0 ? [node] : [Punctuation(SyntaxKind.CommaToken), node]));

    protected static IdentifierNameSyntax Identifier(SyntaxGenerator generator, string name) => ((IdentifierNameSyntax)generator.IdentifierName(name)).WithoutTrivia();

    private protected static TypeSyntax TypeExpression(SyntaxGenerator generator, ITypeSymbol type) => ((TypeSyntax)generator.TypeExpression(type)).NormalizeWhitespace().WithoutLeadingTrivia();

    protected static MemberAccessExpressionSyntax Access(ExpressionSyntax expression, SimpleNameSyntax name) =>
        SyntaxFactory.MemberAccessExpression(SyntaxKind.SimpleMemberAccessExpression, expression, Punctuation(SyntaxKind.DotToken), name)
            .WithAdditionalAnnotations(Simplifier.Annotation);

    protected static InvocationExpressionSyntax Invoked(ExpressionSyntax expression, IEnumerable<ExpressionSyntax> arguments) =>
        SyntaxFactory.InvocationExpression(expression, SyntaxFactory.ArgumentList(Punctuation(SyntaxKind.OpenParenToken),
            Separated(arguments.Select(static argument => SyntaxFactory.Argument(argument))), Punctuation(SyntaxKind.CloseParenToken)));

    // --- [EDITS]

    protected static Func<Document, ImmutableArray<Diagnostic>, CancellationToken, Task<Document>> Edited(Action<DocumentEditor, SyntaxNode, Diagnostic, CancellationToken> edit) =>
        async (document, diagnostics, cancellation) => {
            DocumentEditor editor = await DocumentEditor.CreateAsync(document, cancellation).ConfigureAwait(false);
            foreach (Diagnostic diagnostic in diagnostics.OrderBy(static diagnostic => diagnostic.Location.SourceSpan.End).ThenBy(static diagnostic => diagnostic.Location.SourceSpan.Length))
                edit(editor, Site(editor.OriginalRoot, diagnostic.Location), diagnostic, cancellation);
            return editor.GetChangedDocument();
        };

    protected static void Replaced(DocumentEditor editor, SyntaxNode site, Func<SyntaxNode, SyntaxGenerator, SyntaxNode> replace) {
        editor.TrackNode(site);
        editor.ReplaceNode(
            site.GetFirstToken().GetPreviousToken().Parent is { } parent ? site.Ancestors().First(parent.AncestorsAndSelf().Contains) : site,
            (current, generator) => {
                SyntaxNode at = current.GetCurrentNode(site)!;
                SyntaxToken before = at.GetFirstToken().GetPreviousToken();
                SyntaxNode replacement = replace(at, generator);
                SyntaxTriviaList leading = replacement.GetLeadingTrivia();
                int moved = before.Parent is null || before.TrailingTrivia.Any(SyntaxKind.EndOfLineTrivia) ? 0 : leading.TakeWhile(static trivia => !trivia.IsKind(SyntaxKind.EndOfLineTrivia)).Count() + 1;
                return current.ReplaceSyntax(
                    [at], (_, _) => replacement.WithLeadingTrivia(leading.Skip(moved)),
                    before.Parent is null ? [] : [before], (_, rewritten) => rewritten.WithTrailingTrivia(rewritten.TrailingTrivia.Concat(leading.Take(moved))),
                    trivia: null, computeReplacementTrivia: null);
            });
    }

    private async Task<Document> FixedAsync(Document document, string id, ImmutableArray<Diagnostic> diagnostics, CancellationToken cancellation) {
        Document changed = await _fixes[id].Change(document, diagnostics, cancellation).ConfigureAwait(false);
        Document simplified = await Simplifier.ReduceAsync(changed, Simplifier.Annotation, cancellationToken: cancellation).ConfigureAwait(false);
        return await Formatter.FormatAsync(simplified, Formatter.Annotation, cancellationToken: cancellation).ConfigureAwait(false);
    }
}
