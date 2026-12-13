using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QualifiedNameAnalyzer() : RuleAnalyzer(Descriptors.s_shadowedName, Descriptors.s_qualifiedName, Descriptors.s_renamedType, Descriptors.s_aliasQualifier) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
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
        static bool Outermost(ExpressionSyntax node)
            => node.Parent switch {
                QualifiedNameSyntax { Left: var outer } => outer != node,
                MemberAccessExpressionSyntax { Expression: var receiver } => receiver != node,
                _ => true,
            }
            && !node.Ancestors().Any(static held => held is UsingDirectiveSyntax)
            && !(node.FirstAncestorOrSelf<BaseNamespaceDeclarationSyntax>() is { Name: var declared } && declared.Span.Contains(node.Span))
            && !Chain(node, static held => held switch { QualifiedNameSyntax name => name.Left, MemberAccessExpressionSyntax access => access.Expression, _ => null })
                .Any(static held => held is AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword });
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
                        [Diagnostic.Create(Descriptors.s_qualifiedName, node.GetLocation(), node, owner.ToDisplayString(), right)],
                    _ => [],
                }
                : [];
        }

        return [new Rule.Nodes([SyntaxKind.UsingDirective, SyntaxKind.AliasQualifiedName, SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression], (node, analysis) =>
            node switch {
                UsingDirectiveSyntax { Alias: not null } directive =>
                    analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Target: var target } alias && !string.Equals(alias.Name, target.Name, StringComparison.Ordinal)
                        ? [Diagnostic.Create(Descriptors.s_renamedType, directive.GetLocation(), alias.Name, target switch {
                            INamespaceSymbol => "namespace",
                            INamedTypeSymbol { IsTupleType: true } => "tuple",
                            INamedTypeSymbol { TypeKind: TypeKind.Delegate } => "delegate",
                            _ => "type",
                        })]
                        : [],
                AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } qualified
                    when analysis.SemanticModel.GetSymbolInfo(qualified, analysis.CancellationToken).Symbol is { } target
                        && (Same(target, analysis.SemanticModel.GetSpeculativeSymbolInfo(qualified.SpanStart, qualified.Name, SpeculativeBindingOption.BindAsTypeOrNamespace).Symbol)
                            || analysis.SemanticModel.LookupNamespacesAndTypes(qualified.SpanStart, name: qualified.Name.Identifier.ValueText).Any(found =>
                                Sourced(found) && (Same(found.ContainingAssembly, compilation.Assembly)
                                    || (found is INamespaceSymbol space && space.ConstituentNamespaces.Any(part => Same(part.ContainingAssembly, compilation.Assembly)))))) =>
                    [Diagnostic.Create(Descriptors.s_aliasQualifier, qualified.GetLocation(), qualified)],
                QualifiedNameSyntax qualified when Outermost(qualified) => Qualified(qualified, qualified.Left, qualified.Right, analysis.SemanticModel, analysis.CancellationToken),
                MemberAccessExpressionSyntax access when Outermost(access) => Qualified(access, access.Expression, access.Name, analysis.SemanticModel, analysis.CancellationToken),
                _ => [],
            })];
    }
}
