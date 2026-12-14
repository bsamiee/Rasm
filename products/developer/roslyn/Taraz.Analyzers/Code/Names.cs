using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class QualifiedNameRule() : RuleSource(Descriptors.s_shadowedName, Descriptors.s_qualifiedName, Descriptors.s_aliasDeclaration, Descriptors.s_aliasQualifier) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        ConcurrentDictionary<SyntaxTree, ILookup<string, SimpleNameSyntax>> unqualified = new();
        ConcurrentDictionary<SyntaxTree, ConcurrentDictionary<INamespaceSymbol, bool>> ambiguous = new();
        static bool Looked(SimpleNameSyntax name)
            => name.Parent switch {
                QualifiedNameSyntax qualified => qualified.Right != name,
                MemberAccessExpressionSyntax access => access.Name != name,
                AliasQualifiedNameSyntax aliased => aliased.Name != name,
                MemberBindingExpressionSyntax => false,
                _ => true,
            };
        static bool Used(ExpressionSyntax node)
            => !node.Ancestors().Any(static held => held is UsingDirectiveSyntax)
            && !(node.FirstAncestorOrSelf<BaseNamespaceDeclarationSyntax>() is { Name: var declared } && declared.Span.Contains(node.Span));
        static ISymbol? Typed(ISymbol found)
            => found switch {
                IFieldSymbol field => field.Type,
                IPropertySymbol property => property.Type,
                ILocalSymbol local => local.Type,
                IParameterSymbol parameter => parameter.Type,
                _ => null,
            };
        IEnumerable<Diagnostic> Qualified(ExpressionSyntax node, ExpressionSyntax left, SimpleNameSyntax right, SemanticModel model, CancellationToken token) {
            bool Ambiguous(INamedTypeSymbol member)
                => unqualified.GetOrAdd(node.SyntaxTree, tree => tree.GetRoot(token).DescendantNodes().OfType<SimpleNameSyntax>().Where(Looked).ToLookup(static held => held.Identifier.ValueText, StringComparer.Ordinal))[member.Name]
                    .Any(held => held.Arity == member.Arity && model.GetAliasInfo(held, token) is null
                        && model.GetSymbolInfo(held, token).Symbol is INamedTypeSymbol { ContainingType: null } bound && !Same(bound, member));
            return model.GetSymbolInfo(left, token).Symbol is INamespaceOrTypeSymbol owner && !Sourced(owner)
                && Chain(left, static held => held switch { QualifiedNameSyntax name => name.Left, MemberAccessExpressionSyntax access => access.Expression, _ => null }).Last() is var root
                && root is not AliasQualifiedNameSyntax && (root is not IdentifierNameSyntax name || model.GetAliasInfo(name, token) is null)
                && (owner is INamedTypeSymbol) == Among(owner, model.GetImportScopes(node.SpanStart, token).SelectMany(static scope => scope.Imports).Select(static import => import.NamespaceOrType).ToImmutableArray())
                && model.GetSymbolInfo(right, token).Symbol is { } target and not INamespaceSymbol
                && SyntaxFacts.IsInNamespaceOrTypeContext(node) is var typed
                && model.LookupSymbols(node.SpanStart, name: right.Identifier.ValueText)
                    .Where(found => !Same(found, target) && (!typed || found is INamespaceOrTypeSymbol or IAliasSymbol) && !Same(Typed(found), target)).ToImmutableArray() is var visible
                ? (visible.FirstOrDefault(static found => found is not IAliasSymbol && Sourced(found)), visible.IsEmpty, owner) switch {
                    ( { } shadowing, _, _) => [Diagnostic.Create(Descriptors.s_shadowedName, node.GetLocation(), node, shadowing.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat), owner.ToDisplayString())],
                    (null, true, INamespaceSymbol space)
                        when !space.GetTypeMembers().Select(static member => member.Name).Intersect(model.LookupSymbols(node.SpanStart).Where(Sourced).Select(static symbol => symbol.Name), StringComparer.Ordinal).Any()
                        && !ambiguous.GetOrAdd(node.SyntaxTree, static _ => new(SymbolEqualityComparer.Default)).GetOrAdd(space, imported => imported.GetTypeMembers().Any(Ambiguous)) =>
                        [Edit.Report(Descriptors.s_qualifiedName, node.GetLocation(), node.GetLocation(), $"global::{space.ToDisplayString()}.{right}", node, owner.ToDisplayString(), right)],
                    _ => [],
                }
                : [];
        }

        return [
            new SyntaxRule([SyntaxKind.UsingDirective], static (node, _) =>
                node is UsingDirectiveSyntax { Alias.Name.Identifier: { RawKind: (int)SyntaxKind.IdentifierToken, IsMissing: false } alias }
                    ? [Diagnostic.Create(Descriptors.s_aliasDeclaration, alias.GetLocation(), alias.ValueText)]
                    : []),
            new SyntaxRule([SyntaxKind.AliasQualifiedName], static (node, analysis) =>
                node is AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } qualified
                && Same(analysis.SemanticModel.GetSymbolInfo(qualified, analysis.CancellationToken).Symbol,
                    analysis.SemanticModel.GetSpeculativeSymbolInfo(qualified.SpanStart, qualified.Name, SpeculativeBindingOption.BindAsTypeOrNamespace).Symbol)
                    ? [Edit.Report(Descriptors.s_aliasQualifier, qualified.GetLocation(), qualified.GetLocation(), $"{qualified.Name}", qualified)]
                    : []),
            new SyntaxRule([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression], (node, analysis) => node switch {
                QualifiedNameSyntax qualified when Used(qualified) => Qualified(qualified, qualified.Left, qualified.Right, analysis.SemanticModel, analysis.CancellationToken),
                MemberAccessExpressionSyntax access when Used(access) => Qualified(access, access.Expression, access.Name, analysis.SemanticModel, analysis.CancellationToken),
                _ => [],
            }),
        ];
    }
}
