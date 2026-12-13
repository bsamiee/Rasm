using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Simplification;
using Microsoft.CodeAnalysis.Text;

namespace Taraz.Analyzers.CodeFixes.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(LanguageExtCodeFix))]
public sealed class LanguageExtCodeFix() : RuleCodeFix(
    new Fix(Descriptors.s_resultLift, static (site, _) => FormattableString.Invariant($"Replace `{site}` with `{Unlifted(site)!}`"), Edited(Unlift)),
    new Fix(Descriptors.s_validationRoundTrip, static (site, _) => FormattableString.Invariant($"Delete `{Called(site)}()` round trip"), static (document, diagnostics, cancellation) =>
        Edited(Unwrap)(document, [.. diagnostics.SelectMany(static diagnostic => diagnostic.AdditionalLocations.Select(hop => Diagnostic.Create(diagnostic.Descriptor, hop)))], cancellation)),
    new Fix(Descriptors.s_seqSpread, static (site, _) => site is CollectionExpressionSyntax { Elements: [SpreadElementSyntax spread, var item] }
        ? FormattableString.Invariant($"Replace `{site}` with `{spread.Expression}.Add({item})`")
        : FormattableString.Invariant($"Append to `{site}` through `Add`"), Edited(Append)),
    new Fix(Descriptors.s_redundantNarrowing, static (site, _) => FormattableString.Invariant($"Replace `{Narrowing(site)}` with `{Narrowed(Narrowing(site))}`"), Edited(Unnarrow)),
    new Fix(Descriptors.s_liftedContinuation, static (site, _) => FormattableString.Invariant($"Write `{site.FirstAncestorOrSelf<InvocationExpressionSyntax>()}` without its lift"), Edited(Continue)),
    new Fix(Descriptors.s_catchPredicate, static (_, _) => "Apply failure predicate through @catch", Edited(Recover))) {

    // --- [CALLS]

    private static ExpressionSyntax? Unlifted(SyntaxNode lift)
        => lift switch {
            InvocationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments } => arguments[0].Expression,
            BaseObjectCreationExpressionSyntax { ArgumentList.Arguments: { Count: 1 } arguments, Initializer: null } => arguments[0].Expression,
            CastExpressionSyntax cast => cast.Expression,
            _ => null,
        };

    private static SimpleNameSyntax Called(SyntaxNode site)
        => site.FirstAncestorOrSelf<InvocationExpressionSyntax>()!.Expression switch {
            MemberAccessExpressionSyntax access => access.Name,
            var expression => (SimpleNameSyntax)expression,
        };

    private static ExpressionSyntax Receiver(InvocationExpressionSyntax call)
        => call.ArgumentList.Arguments.Count is 0 ? ((MemberAccessExpressionSyntax)call.Expression).Expression : call.ArgumentList.Arguments[0].Expression;

    private static ExpressionSyntax Unwrapped(ExpressionSyntax expression)
        => expression.DescendantNodesAndSelf(static node => node is ParenthesizedExpressionSyntax).OfType<ExpressionSyntax>().First(static node => node is not ParenthesizedExpressionSyntax);

    // --- [NARROWINGS]

    private static ExpressionSyntax Narrowing(SyntaxNode site)
        => site.FirstAncestorOrSelf<ExpressionSyntax>(static node => node is InvocationExpressionSyntax or PrefixUnaryExpressionSyntax or BinaryExpressionSyntax)!;

    private static ExpressionSyntax Narrowed(ExpressionSyntax narrowing)
        => narrowing switch {
            PrefixUnaryExpressionSyntax unary => unary.Operand,
            BinaryExpressionSyntax binary => binary.Left,
            _ => Receiver((InvocationExpressionSyntax)narrowing),
        };

    private static void Unnarrow(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation)
        => Replaced(editor, Narrowing(site), static (current, _) =>
            current.CopyAnnotationsTo(Parenthesized(Extracted(current, Narrowed((ExpressionSyntax)current))))
                .WithAdditionalAnnotations(Formatter.Annotation));

    // --- [LIFTS]

    private static void Unlift(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation)
        => Replaced(editor, site, static (current, _) =>
            current.CopyAnnotationsTo(Parenthesized(Extracted(current, Unlifted(current)!)))
                .WithAdditionalAnnotations(Formatter.Annotation));

    // --- [CONTINUATIONS]

    private static T Kept<T>(SyntaxNode owner, T value) where T : SyntaxNode
        => Extracted(owner, value).WithTrailingTrivia(owner.DescendantTrivia(TextSpan.FromBounds(value.Span.End, owner.Span.End)).Concat(owner.GetTrailingTrivia()));

    private static ExpressionSyntax Lifted(InvocationExpressionSyntax step)
        => step.ArgumentList.Arguments[0].Expression is LambdaExpressionSyntax { ExpressionBody: { } body } ? body : step.ArgumentList.Arguments[0].Expression;

    private static void Continue(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation) {
        SimpleNameSyntax ContinuedName(SyntaxGenerator generator, string name)
            => diagnostic.Properties.TryGetValue(nameof(ITypeSymbol), out string? type) && type is not null
                ? SyntaxFactory.GenericName(SyntaxFactory.Identifier(default, name, default), SyntaxFactory.TypeArgumentList(
                    Punctuation(SyntaxKind.LessThanToken), SyntaxFactory.SingletonSeparatedList(SyntaxFactory.ParseTypeName(type)), Punctuation(SyntaxKind.GreaterThanToken)))
                    .WithAdditionalAnnotations(Simplifier.Annotation)
                : Identifier(generator, name);
        Replaced(editor, site.FirstAncestorOrSelf<InvocationExpressionSyntax>()! switch {
            { Parent: FromClauseSyntax clause } when diagnostic.Properties.ContainsKey(nameof(LetClauseSyntax)) => clause,
            var located => located,
        }, (current, generator) => current.CopyAnnotationsTo(current switch {
            FromClauseSyntax { Expression: InvocationExpressionSyntax step } from => SyntaxFactory.LetClause(
                SyntaxFactory.Token(from.FromKeyword.LeadingTrivia, SyntaxKind.LetKeyword, from.FromKeyword.TrailingTrivia),
                from.Identifier,
                SyntaxFactory.Token(from.InKeyword.LeadingTrivia, SyntaxKind.EqualsToken, from.InKeyword.TrailingTrivia),
                Kept(step, Lifted(step))),
            InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } call when diagnostic.Properties.ContainsKey(nameof(IParameterReferenceOperation)) =>
                Extracted(call, access.Expression),
            InvocationExpressionSyntax { ArgumentList.Arguments: [{ Expression: LambdaExpressionSyntax { ExpressionBody: InvocationExpressionSyntax step } }, ..] } call
                when diagnostic.Properties.TryGetValue(nameof(IMethodSymbol), out string? name) && name is not null =>
                call.ReplaceNode(step, Kept(step, Lifted(step))) switch {
                    { Expression: MemberAccessExpressionSyntax access } mapped => mapped.WithExpression(access.WithName(ContinuedName(generator, name).WithTriviaFrom(access.Name))),
                    var mapped => mapped,
                },
            InvocationExpressionSyntax { ArgumentList.Arguments: [{ Expression: var argument }, ..] } call => call.ReplaceNode(argument, Kept(argument, Lifted(call))),
            _ => current,
        }).WithAdditionalAnnotations(Formatter.Annotation));
    }

    // --- [ROUND_TRIPS]

    private static void Unwrap(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation)
        => Replaced(editor, site, (current, _) => current.CopyAnnotationsTo(
            Extracted(current, Unwrapped(Receiver((InvocationExpressionSyntax)current))) is var value && site.Parent is LambdaExpressionSyntax ? value : Parenthesized(value))
            .WithAdditionalAnnotations(Formatter.Annotation));

    // --- [SPREADS]

    private static void Append(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation)
        => Replaced(editor, site, static (current, generator) =>
            current is CollectionExpressionSyntax { Elements: [SpreadElementSyntax spread, ExpressionElementSyntax { Expression: var item }] } collection
            && collection.Elements.GetSeparator(0) is var separator
            && Invoked(Access(Parenthesized(Extracted(spread, spread.Expression)), Identifier(generator, "Add")),
                [item.WithTrailingTrivia(item.GetTrailingTrivia().Concat(Following(collection.Elements.GetSeparators().Skip(1)
                    .SelectMany(static held => held.LeadingTrivia.Concat(held.TrailingTrivia)).Concat(collection.CloseBracketToken.LeadingTrivia))))]) is var call
                ? current.CopyAnnotationsTo(call
                    .WithLeadingTrivia(collection.OpenBracketToken.LeadingTrivia.Concat(Relocated(collection.OpenBracketToken.TrailingTrivia)).Concat(call.GetLeadingTrivia()))
                    .WithArgumentList(call.ArgumentList
                        .WithOpenParenToken(call.ArgumentList.OpenParenToken.WithLeadingTrivia(separator.LeadingTrivia)
                            .WithTrailingTrivia(Relocated(separator.TrailingTrivia)))
                        .WithCloseParenToken(call.ArgumentList.CloseParenToken
                            .WithTrailingTrivia(collection.CloseBracketToken.TrailingTrivia))))
                    .WithAdditionalAnnotations(Simplifier.Annotation, Formatter.Annotation)
                : current);

    // --- [RECOVERIES]

    private static void Recover(DocumentEditor editor, SyntaxNode site, Diagnostic diagnostic, CancellationToken cancellation)
        => Replaced(editor, site, (rewritten, generator) =>
            (editor.SemanticModel.GetOperation(site, cancellation), DocumentationCommentId.GetFirstSymbolForDeclarationId(
                "M:LanguageExt.Prelude.catch``2(System.Func{LanguageExt.Common.Error,System.Boolean},System.Func{LanguageExt.Common.Error,LanguageExt.Traits.K{``0,``1}})",
                editor.SemanticModel.Compilation), rewritten) is (IInvocationOperation operation, IMethodSymbol method, InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } current)
            && operation.TargetMethod.Parameters[1].Type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType: INamedTypeSymbol { TypeArguments: var types } }
                ? current.CopyAnnotationsTo(Parenthesized(SyntaxFactory.BinaryExpression(SyntaxKind.BitwiseOrExpression, Extracted(access, access.Expression), Punctuation(SyntaxKind.BarToken),
                    Invoked(Access(TypeExpression(generator, method.ContainingType), SyntaxFactory.GenericName(Identifier(generator, method.Name).Identifier,
                        SyntaxFactory.TypeArgumentList(Punctuation(SyntaxKind.LessThanToken), Separated(types.Select(type => TypeExpression(generator, type))), Punctuation(SyntaxKind.GreaterThanToken)))), [])
                        .WithArgumentList(current.ArgumentList.WithArguments(SyntaxFactory.SeparatedList(
                            current.ArgumentList.Arguments.Zip(operation.Arguments, (argument, held) =>
                                NamedArgument(argument, Identifier(generator, method.Parameters[held.Parameter!.Ordinal].Name))),
                            current.ArgumentList.Arguments.GetSeparators()))))))
                    .WithAdditionalAnnotations(Simplifier.Annotation, Formatter.Annotation)
                : rewritten);

    private static ArgumentSyntax NamedArgument(ArgumentSyntax argument, IdentifierNameSyntax name)
        => argument.WithNameColon(argument.NameColon is { } colon
            ? colon.WithName(name.WithTriviaFrom(colon.Name))
            : SyntaxFactory.NameColon(name, Punctuation(SyntaxKind.ColonToken)));
}
