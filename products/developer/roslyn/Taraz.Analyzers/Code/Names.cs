using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class ShadowedNameRule() : RuleSource(Descriptors.s_shadowedName) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Syntax([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], static (node, analysis) => {
                if (node is ExpressionSyntax use && Written(use) is (var left, { } right) && !use.AncestorsAndSelf().Any(static held => held is UsingDirectiveSyntax || (held.Parent is BaseNamespaceDeclarationSyntax space && space.Name == held))
                    && Hidden(use, left, right, analysis.SemanticModel, analysis.CancellationToken) is { } hider)
                    analysis.ReportDiagnostic(Diagnostic.Create(
                        Descriptors.s_shadowedName, use.GetLocation(), use, hider.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat)));
            }),
        ];

    private static (ExpressionSyntax? Left, SimpleNameSyntax? Right) Written(ExpressionSyntax use)
        => use switch {
            QualifiedNameSyntax name => (name.Left, name.Right),
            MemberAccessExpressionSyntax access => (access.Expression, access.Name),
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } name => (null, name.Name),
            _ => (null, null),
        };

    private static ISymbol? Hidden(ExpressionSyntax use, ExpressionSyntax? left, SimpleNameSyntax right, SemanticModel model, CancellationToken token)
        => model.GetSymbolInfo(right, token).Symbol is { } target && !Sourced(target)
        && (left is null ? target : model.GetSymbolInfo(left, token).Symbol) is INamespaceOrTypeSymbol owner
        && (left is null || (target is not INamespaceSymbol
            && (owner is INamespaceSymbol || model.GetImportScopes(use.SpanStart, token).Any(scope => scope.Imports.Any(import => Same(import.NamespaceOrType, owner))))))
        && Chain(left, static held => held switch { QualifiedNameSyntax name => name.Left, MemberAccessExpressionSyntax access => access.Expression, _ => null }).LastOrDefault() switch {
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: not (int)SyntaxKind.GlobalKeyword } => false,
            IdentifierNameSyntax root => model.GetAliasInfo(root, token) is null,
            _ => true,
        }
            ? (SyntaxFacts.IsInNamespaceOrTypeContext(use)
                ? model.LookupNamespacesAndTypes(use.SpanStart, name: right.Identifier.ValueText)
                : model.LookupSymbols(use.SpanStart, name: right.Identifier.ValueText))
                .FirstOrDefault(found => Same(found.ContainingAssembly, model.Compilation.Assembly) && found is not (INamespaceSymbol or IAliasSymbol) && !Same(found, target) && !Same(Holding(found), target)
                    && (found is not INamedTypeSymbol named || named.Arity == right.Arity))
            : null;

    private static ITypeSymbol? Holding(ISymbol found)
        => found switch {
            IFieldSymbol or IPropertySymbol => Typed(found),
            ILocalSymbol local => local.Type,
            IParameterSymbol parameter => parameter.Type,
            _ => null,
        };

}

public sealed class AliasDeclarationRule() : RuleSource(Descriptors.s_aliasDeclaration) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        ConcurrentDictionary<SyntaxTree, ILookup<string, SimpleNameSyntax>> names = new();
        IEnumerable<INamedTypeSymbol> Named(UsingDirectiveSyntax directive, string alias, string type, SyntaxNodeAnalysisContext analysis)
            => (from tree in directive.GlobalKeyword.IsKind(SyntaxKind.GlobalKeyword) ? analysis.Compilation.SyntaxTrees : [directive.SyntaxTree]
                let index = names.GetOrAdd(tree, source => source.GetRoot(analysis.CancellationToken).DescendantNodes(static node => node is not UsingDirectiveSyntax)
                    .OfType<SimpleNameSyntax>().ToLookup(static name => name.Identifier.ValueText, StringComparer.Ordinal))
                let model = tree == analysis.SemanticModel.SyntaxTree ? analysis.SemanticModel : analysis.Compilation.GetSemanticModel(tree)
                from name in string.Equals(alias, type, StringComparison.Ordinal) ? index[type] : index[alias].Concat(index[type])
                select model.GetSymbolInfo(name, analysis.CancellationToken).Symbol).OfType<INamedTypeSymbol>();
        bool Separates(UsingDirectiveSyntax directive, SyntaxNodeAnalysisContext analysis)
            => analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Name: var alias, Target: INamedTypeSymbol held } && !Sourced(held)
            && Named(directive, alias, held.Name, analysis).ToImmutableArray() is var named
            && named.Any(type => Same(type, held))
            && named.Any(type => !Same(type, held) && !Sourced(type) && string.Equals(type.Name, held.Name, StringComparison.Ordinal)
                && !SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, held.ContainingAssembly));
        return [
            new Rule.Syntax([SyntaxKind.UsingDirective], (node, analysis) => {
                if (node is UsingDirectiveSyntax { Alias.Name.Identifier: { IsMissing: false } alias } directive && !Separates(directive, analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_aliasDeclaration, alias.GetLocation(), alias.ValueText));
            }),
        ];
    }
}

public sealed class QueryKeywordNameRule() : RuleSource(Descriptors.s_queryKeywordName) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [new Rule.Syntax([SyntaxKind.QueryExpression], static (node, analysis) => {
            foreach (IdentifierNameSyntax name in node.DescendantNodes(child => child == node || child is not QueryExpressionSyntax).OfType<IdentifierNameSyntax>()
                .Where(held => held.Parent is not NameColonSyntax && SyntaxFacts.IsQueryContextualKeyword(SyntaxFacts.GetContextualKeywordKind(held.Identifier.ValueText))
                    && analysis.SemanticModel.GetSymbolInfo(held, analysis.CancellationToken).Symbol is ILocalSymbol or IParameterSymbol))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_queryKeywordName, name.GetLocation(), name.Identifier.ValueText));
        })];
}
