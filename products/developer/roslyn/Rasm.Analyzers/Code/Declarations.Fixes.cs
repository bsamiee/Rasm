using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Editing;
using Microsoft.CodeAnalysis.Formatting;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Simplification;
using QuikGraph;
using QuikGraph.Algorithms;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[ExportCodeFixProvider(LanguageNames.CSharp)]
public sealed class SingleReaderCodeFix() : RasmCodeFix(("RASM3001", static (site, generator) => $"Inline `{generator.GetName(site)}`", Folded)) {
    private static async Task<Document> Folded(Document document, ImmutableArray<Diagnostic> diagnostics, CancellationToken cancellation) {
        SyntaxNode root = (await document.GetSyntaxRootAsync(cancellation).ConfigureAwait(false))!;
        SemanticModel model = (await document.GetSemanticModelAsync(cancellation).ConfigureAwait(false))!;
        ImmutableArray<(SyntaxNode Declaration, SyntaxNode Site)> moves = [
            .. diagnostics.OrderBy(static diagnostic => diagnostic.Location.SourceSpan.Start).Select(diagnostic => (
                root.FindToken(diagnostic.Location.SourceSpan.Start).Parent!,
                root.FindNode(diagnostic.AdditionalLocations[0].SourceSpan, getInnermostNodeForTie: true))),
        ];
        ImmutableDictionary<SyntaxNode, ImmutableDictionary<SyntaxNode, ExpressionSyntax>> bindings = moves.ToImmutableDictionary(
            static move => move.Declaration,
            move => {
                cancellation.ThrowIfCancellationRequested();
                return move.Declaration is MethodDeclarationSyntax && model.GetOperation(move.Site, cancellation) is IInvocationOperation call
                    && model.GetOperation(move.Declaration, cancellation)!.DescendantsAndSelf().OfType<IParameterReferenceOperation>()
                        .ToLookup<IParameterReferenceOperation, IParameterSymbol, SyntaxNode>(static reference => reference.Parameter, static reference => reference.Syntax, SymbolEqualityComparer.Default) is var uses
                    ? (from argument in call.Arguments from use in uses[argument.Parameter!] select (Use: use, Value: (ExpressionSyntax)argument.Value.Syntax)).ToImmutableDictionary(static binding => binding.Use, static binding => binding.Value)
                    : [];
            });
        SyntaxGenerator generator = SyntaxGenerator.GetGenerator(document);
        ImmutableDictionary<SyntaxNode, ImmutableDictionary<SyntaxNode, TypeSyntax>> typings = moves.ToImmutableDictionary(
            static move => move.Declaration,
            move => move.Declaration is MethodDeclarationSyntax declared && model.GetDeclaredSymbol(declared, cancellation) is { TypeParameters.IsEmpty: false } method
                && model.GetOperation(move.Site, cancellation) is IInvocationOperation call
                ? (from name in declared.DescendantNodes().OfType<IdentifierNameSyntax>()
                   where model.GetSymbolInfo(name, cancellation).Symbol is ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } held
                       && SymbolEqualityComparer.Default.Equals(held.DeclaringMethod, method)
                   select (Use: (SyntaxNode)name, Type: TypeExpression(generator, call.TargetMethod.TypeArguments[((ITypeParameterSymbol)model.GetSymbolInfo(name, cancellation).Symbol!).Ordinal])))
                    .ToImmutableDictionary(static typing => typing.Use, static typing => typing.Type)
                : []);
        ImmutableDictionary<SyntaxNode, SyntaxNode> declarations = moves.ToImmutableDictionary(static move => move.Declaration, static move => move.Site);
        SyntaxNode inlined = moves.Select(static move => move.Declaration).ToAdjacencyGraph<SyntaxNode, SEdge<SyntaxNode>>(
            declaration => declarations[declaration].AncestorsAndSelf().FirstOrDefault(declarations.ContainsKey) is { } reader ? [new SEdge<SyntaxNode>(declaration, reader)] : [],
            allowParallelEdges: false).SourceFirstTopologicalSort().Aggregate(
            root.TrackNodes(moves.SelectMany(static move => new[] { move.Declaration, move.Site }).Concat(bindings.Values.SelectMany(static bound => bound.Keys.Concat(bound.Values)))
                .Concat(typings.Values.SelectMany(static typed => typed.Keys))),
            (current, declaration) => {
                cancellation.ThrowIfCancellationRequested();
                return Inlined(current, declaration, declarations[declaration], bindings[declaration], typings[declaration], generator, model, cancellation);
            });
        return document.WithSyntaxRoot(inlined);
    }

    private static SyntaxNode Inlined(SyntaxNode root, SyntaxNode original, SyntaxNode read, ImmutableDictionary<SyntaxNode, ExpressionSyntax> bindings,
        ImmutableDictionary<SyntaxNode, TypeSyntax> typings, SyntaxGenerator generator, SemanticModel model, CancellationToken cancellation) {
        SyntaxNode declaration = root.GetCurrentNode(original)!;
        SyntaxNode site = root.GetCurrentNode(read)!;
        SyntaxNode target = declaration is MethodDeclarationSyntax { Modifiers: var modifiers } && modifiers.Any(SyntaxKind.AsyncKeyword) && site.Parent is AwaitExpressionSyntax awaited ? awaited : site;
        static ExpressionSyntax Placed(ExpressionSyntax expression, SyntaxNode site) =>
            expression.WithLeadingTrivia(site.GetLeadingTrivia().Concat(expression.GetLeadingTrivia()))
                .WithTrailingTrivia(expression.GetTrailingTrivia().Concat(site.GetTrailingTrivia()))
                .WithAdditionalAnnotations(Formatter.Annotation);
        ExpressionSyntax Grouped(ExpressionSyntax expression) =>
            Placed(target.Parent is ExpressionStatementSyntax ? expression : Parenthesized(expression), target);
        static ImmutableArray<ExpressionSyntax> Elements(ExpressionSyntax value) =>
            value.DescendantNodesAndSelf(static node => node is InvocationExpressionSyntax or MemberAccessExpressionSyntax or ParenthesizedExpressionSyntax)
                .First(static node => node is not (InvocationExpressionSyntax or MemberAccessExpressionSyntax or ParenthesizedExpressionSyntax)) switch {
                    CollectionExpressionSyntax collection => [.. collection.Elements.OfType<ExpressionElementSyntax>().Select(static element => element.Expression)],
                    ArrayCreationExpressionSyntax { Initializer: { } initializer } => [.. initializer.Expressions],
                    ImplicitArrayCreationExpressionSyntax { Initializer: var initializer } => [.. initializer.Expressions],
                    BaseObjectCreationExpressionSyntax { Initializer: { } initializer } => [.. initializer.Expressions],
                    _ => [],
                };
        static ExpressionSyntax Tested(ExpressionSyntax operand, PatternSyntax pattern, SyntaxNode replaced) =>
            Parenthesized(SyntaxFactory.IsPatternExpression(Parenthesized(operand.WithoutTrivia()), Punctuation(SyntaxKind.IsKeyword), pattern))
                .WithTriviaFrom(replaced)
                .WithAdditionalAnnotations(Simplifier.Annotation, Formatter.Annotation);
        (SyntaxNode Replaced, SyntaxNode Replacement) Matched(SyntaxNode site, ImmutableArray<ExpressionSyntax> elements) {
            PatternSyntax pattern = elements.Select(static element => (PatternSyntax)SyntaxFactory.ConstantPattern(element.WithoutTrivia()))
                .Aggregate(static (left, right) => SyntaxFactory.BinaryPattern(SyntaxKind.OrPattern, left, Punctuation(SyntaxKind.OrKeyword), right));
            InvocationExpressionSyntax call = site.Ancestors().OfType<InvocationExpressionSyntax>().First();
            IInvocationOperation invoked = (IInvocationOperation)model.GetOperation(read.Ancestors().OfType<InvocationExpressionSyntax>().First(), cancellation)!;
            ExpressionSyntax operand = (call.ArgumentList.Arguments.Select(static argument => argument.Expression).Single(expression => !expression.Span.Contains(site.Span)), invoked.Arguments.Single(argument => !argument.Syntax.Span.Contains(read.Span)).Value) switch {
                (var written, IConversionOperation { IsImplicit: true, Type: { } type }) => SyntaxFactory.CastExpression(Punctuation(SyntaxKind.OpenParenToken), TypeExpression(generator, type), Punctuation(SyntaxKind.CloseParenToken), Parenthesized(written)),
                (var written, _) => written,
            };
            SyntaxNode grouped = call.AncestorsAndSelf().First(static node => node.Parent is not ParenthesizedExpressionSyntax);
            return grouped.Parent is PrefixUnaryExpressionSyntax negated && negated.IsKind(SyntaxKind.LogicalNotExpression)
                    ? (negated, Tested(operand, SyntaxFactory.UnaryPattern(Punctuation(SyntaxKind.NotKeyword), elements.Length is 1 ? pattern
                        : SyntaxFactory.ParenthesizedPattern(Punctuation(SyntaxKind.OpenParenToken), pattern, Punctuation(SyntaxKind.CloseParenToken))), negated))
                    : (call, Tested(operand, pattern, call));
        }
        ExpressionSyntax Substituted(ExpressionSyntax body) {
            ImmutableDictionary<SyntaxNode, ExpressionSyntax> bound = (from binding in bindings from use in root.GetCurrentNodes(binding.Key) select (Use: use, Value: root.GetCurrentNode(binding.Value)!))
                .ToImmutableDictionary(static binding => binding.Use, static binding => binding.Value);
            ImmutableDictionary<SyntaxNode, TypeSyntax> typed = (from typing in typings from use in root.GetCurrentNodes(typing.Key) select (Use: use, typing.Value))
                .ToImmutableDictionary(static typing => typing.Use, static typing => typing.Value);
            return body.ReplaceNodes(bound.Keys.Concat(typed.Keys),
                (original, _) => original.CopyAnnotationsTo(typed.TryGetValue(original, out TypeSyntax? type)
                    ? type.WithTriviaFrom(original).WithAdditionalAnnotations(Simplifier.Annotation)
                    : Placed(Parenthesized(bound[original]), original)));
        }
        static ExpressionSyntax Lambda(MethodDeclarationSyntax method, ExpressionSyntax body) =>
            (method.Modifiers.Any(SyntaxKind.StaticKeyword) ? SyntaxFactory.TokenList(Punctuation(SyntaxKind.StaticKeyword)) : default) is var modifiers
            && method.ParameterList.Parameters is { Count: 1 } single
                ? SyntaxFactory.SimpleLambdaExpression(default, modifiers, SyntaxFactory.Parameter(single[0].Identifier.WithoutTrivia()), Punctuation(SyntaxKind.EqualsGreaterThanToken), block: null, body.WithoutTrivia())
                : SyntaxFactory.ParenthesizedLambdaExpression(default, modifiers, returnType: null,
                    SyntaxFactory.ParameterList(Punctuation(SyntaxKind.OpenParenToken), Separated(method.ParameterList.Parameters.Select(static parameter => SyntaxFactory.Parameter(parameter.Identifier.WithoutTrivia()))), Punctuation(SyntaxKind.CloseParenToken)),
                    Punctuation(SyntaxKind.EqualsGreaterThanToken), block: null, body.WithoutTrivia());
        static ExpressionSyntax Returned(BlockSyntax block) =>
            block.Statements[0] switch {
                ReturnStatementSyntax { Expression: { } returned } => returned,
                var statement => ((ExpressionStatementSyntax)statement).Expression,
            };
        ExpressionSyntax body = declaration switch {
            PropertyDeclarationSyntax { ExpressionBody: null, AccessorList.Accessors: var accessors } => accessors[0] switch {
                { ExpressionBody: { } arrow } => arrow.Expression,
                var accessor => Returned(accessor.Body!),
            },
            MethodDeclarationSyntax { ExpressionBody: null, Body: { } block } => Returned(block),
            _ => (ExpressionSyntax)generator.GetExpression(declaration)!,
        };
        ImmutableArray<ExpressionSyntax> elements = declaration is VariableDeclaratorSyntax ? Elements(body) : [];
        (SyntaxNode replaced, SyntaxNode replacement) = !elements.IsEmpty ? Matched(site, elements)
            : (target, Grouped(declaration is MethodDeclarationSyntax method
                ? site is InvocationExpressionSyntax ? Substituted(body) : Lambda(method, body)
                : body));
        SyntaxNode placed = root.ReplaceNode(replaced, replaced.CopyAnnotationsTo(replacement));
        SyntaxNode removed = placed.GetCurrentNode(original)! switch {
            VariableDeclaratorSyntax { Parent: VariableDeclarationSyntax { Variables.Count: 1, Parent: FieldDeclarationSyntax field } } => field,
            var node => node,
        };
        SyntaxRemoveOptions options = (Relocated(removed.GetLeadingTrivia().Concat(removed.GetTrailingTrivia())).Count is 0 ? SyntaxRemoveOptions.KeepNoTrivia : SyntaxRemoveOptions.KeepExteriorTrivia)
            | SyntaxRemoveOptions.KeepUnbalancedDirectives;
        return removed is MemberDeclarationSyntax member && member.Parent is TypeDeclarationSyntax { Members.Count: >= 2 } parent && parent.Members[0] == member && parent.Members[1] is var next
            && parent.WithMembers(parent.Members.Replace(next, next.WithLeadingTrivia(Relocated(next.GetLeadingTrivia())).WithAdditionalAnnotations(Formatter.Annotation))) is var prepared
            ? placed.ReplaceNode(parent, prepared.RemoveNode(prepared.Members[0], options)!)
            : placed.RemoveNode(removed, options)!;
    }
}
