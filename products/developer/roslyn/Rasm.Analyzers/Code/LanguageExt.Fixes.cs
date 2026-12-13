using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Simplification;
using Microsoft.CodeAnalysis.Text;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp)]
public sealed class LanguageExtCodeFix() : RasmCodeFix(
    ("RASM1001", static (site, _) => FormattableString.Invariant($"Replace `{site}` with `{Unlifted(site)!}`"), Edited(Unlift)),
    ("RASM1004", static (site, _) => FormattableString.Invariant($"Delete `{Called(site)}()` round trip"), Edited(Unwrap)),
    ("RASM1005", static (site, _) => {
        SeparatedSyntaxList<CollectionElementSyntax> elements = ((CollectionExpressionSyntax)site).Elements;
        return FormattableString.Invariant($"Replace `{site}` with `{((SpreadElementSyntax)elements[0]).Expression}.Add({elements[1]})`");
    }, Edited(Append)),
    ("RASM1007", static (site, _) => FormattableString.Invariant($"Replace `{Narrowing(site)}` with `{Narrowed(Narrowing(site))}`"), Edited(Unnarrow)),
    ("RASM1011", static (site, _) => FormattableString.Invariant($"Write `{site.FirstAncestorOrSelf<InvocationExpressionSyntax>()}` without its lift"), Edited(Continue)),
    ("RASM1013", static (_, _) => "Apply failure predicate through @catch", Edited(Recover))) {

    // --- [CALLS]

    private static ExpressionSyntax? Unlifted(SyntaxNode lift) =>
        lift switch {
            InvocationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments } => arguments[0].Expression,
            BaseObjectCreationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments, Initializer: null } => arguments[0].Expression,
            CastExpressionSyntax cast => cast.Expression,
            _ => null,
        };

    private static SimpleNameSyntax Called(SyntaxNode site) {
        ExpressionSyntax expression = site.FirstAncestorOrSelf<InvocationExpressionSyntax>()!.Expression;
        return expression is MemberAccessExpressionSyntax access ? access.Name : (SimpleNameSyntax)expression;
    }

    private static ExpressionSyntax Receiver(InvocationExpressionSyntax call) =>
        call.ArgumentList.Arguments.Count is 0 ? ((MemberAccessExpressionSyntax)call.Expression).Expression : call.ArgumentList.Arguments[0].Expression;

    private static ExpressionSyntax Unwrapped(ExpressionSyntax expression) =>
        expression.DescendantNodesAndSelf(static node => node is ParenthesizedExpressionSyntax).OfType<ExpressionSyntax>().First(static node => node is not ParenthesizedExpressionSyntax);

    // --- [NARROWINGS]

    private static ExpressionSyntax Narrowing(SyntaxNode site) =>
        site.FirstAncestorOrSelf<ExpressionSyntax>(static node => node is InvocationExpressionSyntax or PrefixUnaryExpressionSyntax or BinaryExpressionSyntax)!;

    private static ExpressionSyntax Narrowed(ExpressionSyntax narrowing) =>
        narrowing switch {
            PrefixUnaryExpressionSyntax unary => unary.Operand,
            BinaryExpressionSyntax binary => binary.Left,
            _ => Receiver((InvocationExpressionSyntax)narrowing),
        };

    private static void Unnarrow(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        Replaced(editor, Narrowing(site), static (current, _) =>
            current.CopyAnnotationsTo(Parenthesized(Extracted(current, Narrowed((ExpressionSyntax)current))))
                .WithAdditionalAnnotations(Formatter.Annotation));

    // --- [LIFTS]

    private static void Unlift(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        Replaced(editor, site, static (current, _) =>
            current.CopyAnnotationsTo(Parenthesized(Extracted(current, Unlifted(current)!)))
                .WithAdditionalAnnotations(Formatter.Annotation));

    // --- [CONTINUATIONS]

    private static T Kept<T>(SyntaxNode owner, T value) where T : SyntaxNode =>
        Extracted(owner, value).WithTrailingTrivia(owner.DescendantTrivia(TextSpan.FromBounds(value.Span.End, owner.Span.End)).Concat(owner.GetTrailingTrivia()));

    private static ExpressionSyntax Lifted(InvocationExpressionSyntax step) =>
        step.ArgumentList.Arguments[0].Expression is LambdaExpressionSyntax { ExpressionBody: { } body } ? body : step.ArgumentList.Arguments[0].Expression;

    private static void Continue(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) {
        InvocationExpressionSyntax located = site.FirstAncestorOrSelf<InvocationExpressionSyntax>()!;
        if (diagnostic.Properties.ContainsKey(nameof(LetClauseSyntax))) {
            Replaced(editor, located.Parent!, static (current, _) => {
                FromClauseSyntax from = (FromClauseSyntax)current;
                InvocationExpressionSyntax step = (InvocationExpressionSyntax)from.Expression;
                return current.CopyAnnotationsTo(SyntaxFactory.LetClause(
                    SyntaxFactory.Token(from.FromKeyword.LeadingTrivia, SyntaxKind.LetKeyword, from.FromKeyword.TrailingTrivia),
                    from.Identifier,
                    SyntaxFactory.Token(from.InKeyword.LeadingTrivia, SyntaxKind.EqualsToken, from.InKeyword.TrailingTrivia),
                    Kept(step, Lifted(step)))).WithAdditionalAnnotations(Formatter.Annotation);
            });
            return;
        }
        Replaced(editor, located, (current, generator) => {
            InvocationExpressionSyntax call = (InvocationExpressionSyntax)current;
            ExpressionSyntax argument = call.ArgumentList.Arguments[0].Expression;
            return current.CopyAnnotationsTo(diagnostic.Properties.TryGetValue(nameof(IMethodSymbol), out string? name) switch {
                _ when diagnostic.Properties.ContainsKey(nameof(IParameterReferenceOperation)) => Extracted(call, ((MemberAccessExpressionSyntax)call.Expression).Expression),
                true when name is not null && (InvocationExpressionSyntax)((LambdaExpressionSyntax)argument).ExpressionBody! is var step
                    && call.ReplaceNode(step, Kept(step, Lifted(step))) is var mapped && (MemberAccessExpressionSyntax)mapped.Expression is var access =>
                    mapped.WithExpression(access.WithName(diagnostic.Properties.TryGetValue(nameof(ITypeSymbol), out string? type) && type is not null
                        ? SyntaxFactory.GenericName(SyntaxFactory.Identifier(default, name, default), SyntaxFactory.TypeArgumentList(
                            Punctuation(SyntaxKind.LessThanToken), SyntaxFactory.SingletonSeparatedList(SyntaxFactory.ParseTypeName(type)), Punctuation(SyntaxKind.GreaterThanToken))).WithAdditionalAnnotations(Simplifier.Annotation).WithTriviaFrom(access.Name)
                        : Identifier(generator, name).WithTriviaFrom(access.Name))),
                _ => call.ReplaceNode(argument, Kept(argument, Lifted(call))),
            }).WithAdditionalAnnotations(Formatter.Annotation);
        });
    }

    // --- [ROUND_TRIPS]

    private static void Unwrap(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        diagnostic.AdditionalLocations.Select(location => Site(editor.OriginalRoot, location)).ToList().ForEach(hop =>
            Replaced(editor, hop, (current, _) => {
                ExpressionSyntax value = Extracted(current, Unwrapped(Receiver((InvocationExpressionSyntax)current)));
                return current.CopyAnnotationsTo(hop.Parent is LambdaExpressionSyntax ? value : Parenthesized(value))
                    .WithAdditionalAnnotations(Formatter.Annotation);
            }));

    // --- [SPREADS]

    private static void Append(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) =>
        Replaced(editor, site, static (current, generator) => {
            CollectionExpressionSyntax collection = (CollectionExpressionSyntax)current;
            SpreadElementSyntax spread = (SpreadElementSyntax)collection.Elements[0];
            SyntaxToken separator = collection.Elements.GetSeparator(0);
            ExpressionSyntax item = ((ExpressionElementSyntax)collection.Elements[1]).Expression;
            InvocationExpressionSyntax call = Invoked(Access(Parenthesized(Extracted(spread, spread.Expression)), Identifier(generator, "Add")),
                [item.WithTrailingTrivia(item.GetTrailingTrivia().Concat(Following(collection.Elements.GetSeparators().Skip(1)
                    .SelectMany(static separator => separator.LeadingTrivia.Concat(separator.TrailingTrivia)).Concat(collection.CloseBracketToken.LeadingTrivia))))]);
            return current.CopyAnnotationsTo(call
                .WithLeadingTrivia(collection.OpenBracketToken.LeadingTrivia.Concat(Relocated(collection.OpenBracketToken.TrailingTrivia)).Concat(call.GetLeadingTrivia()))
                .WithArgumentList(call.ArgumentList
                    .WithOpenParenToken(call.ArgumentList.OpenParenToken.WithLeadingTrivia(separator.LeadingTrivia)
                        .WithTrailingTrivia(Relocated(separator.TrailingTrivia)))
                    .WithCloseParenToken(call.ArgumentList.CloseParenToken
                        .WithTrailingTrivia(collection.CloseBracketToken.TrailingTrivia))))
                .WithAdditionalAnnotations(Simplifier.Annotation, Formatter.Annotation);
        });

    // --- [RECOVERIES]

    private static void Recover(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) {
        IInvocationOperation operation = (IInvocationOperation)editor.SemanticModel.GetOperation(site, cancellation)!;
        ImmutableArray<ITypeSymbol> types = ((INamedTypeSymbol)((INamedTypeSymbol)operation.TargetMethod.Parameters[1].Type).DelegateInvokeMethod!.ReturnType).TypeArguments;
        IMethodSymbol method = (IMethodSymbol)DocumentationCommentId.GetFirstSymbolForDeclarationId(
            "M:LanguageExt.Prelude.catch``2(System.Func{LanguageExt.Common.Error,System.Boolean},System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
            editor.SemanticModel.Compilation)!;
        ImmutableArray<string> names = [.. operation.Arguments.Select(argument => method.Parameters[argument.Parameter!.Ordinal].Name)];
        Replaced(editor, site, (rewritten, generator) => {
            InvocationExpressionSyntax current = (InvocationExpressionSyntax)rewritten;
            ExpressionSyntax source = Extracted(current.Expression, ((MemberAccessExpressionSyntax)current.Expression).Expression);
            InvocationExpressionSyntax recovery = Invoked(Access(TypeExpression(generator, method.ContainingType),
                SyntaxFactory.GenericName(Identifier(generator, method.Name).Identifier,
                    SyntaxFactory.TypeArgumentList(Punctuation(SyntaxKind.LessThanToken), Separated(types.Select(type => TypeExpression(generator, type))), Punctuation(SyntaxKind.GreaterThanToken)))), []);
            SeparatedSyntaxList<ArgumentSyntax> arguments = SyntaxFactory.SeparatedList(current.ArgumentList.Arguments.Zip(names, (argument, name) =>
                argument.WithNameColon((argument.NameColon ?? SyntaxFactory.NameColon(Identifier(generator, name), Punctuation(SyntaxKind.ColonToken))) switch {
                    var colon => colon.WithName(Identifier(generator, name).WithTriviaFrom(colon.Name)),
                })), current.ArgumentList.Arguments.GetSeparators());
            return current.CopyAnnotationsTo(Parenthesized(SyntaxFactory.BinaryExpression(SyntaxKind.BitwiseOrExpression, source, Punctuation(SyntaxKind.BarToken),
                    recovery.WithArgumentList(current.ArgumentList.WithArguments(arguments)))))
                .WithAdditionalAnnotations(Simplifier.Annotation, Formatter.Annotation);
        });
    }
}
