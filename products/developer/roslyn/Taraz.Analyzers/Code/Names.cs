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
            new Rule.Syntax([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], (node, analysis) => {
                if (node is ExpressionSyntax use && Written(use) is (var left, { } right) && Listed(use, left, host, analysis.CancellationToken)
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

    private static bool Listed(ExpressionSyntax use, ExpressionSyntax? left, Host host, CancellationToken token)
        => !use.AncestorsAndSelf().Any(static held => held is UsingDirectiveSyntax || (held.Parent is BaseNamespaceDeclarationSyntax space && space.Name == held))
        && (left is null || host.Table(table => new Owners(table, token)).Names.Contains(left.GetLastToken().ValueText));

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
            IFieldSymbol field => field.Type,
            IPropertySymbol property => property.Type,
            ILocalSymbol local => local.Type,
            IParameterSymbol parameter => parameter.Type,
            _ => null,
        };

    private sealed class Owners(Host host, CancellationToken token) {
        internal ImmutableHashSet<string> Names { get; } = [
            with(StringComparer.Ordinal),
            .. Reached(host.Compilation.GlobalNamespace.GetNamespaceMembers(), static space => space.GetNamespaceMembers()).Select(static space => space.Name),
            .. host.Compilation.SyntaxTrees
                .SelectMany(tree => tree.GetRoot(token).DescendantNodes(static node => node is CompilationUnitSyntax or BaseNamespaceDeclarationSyntax).OfType<UsingDirectiveSyntax>())
                .Where(static import => import.StaticKeyword.IsKind(SyntaxKind.StaticKeyword))
                .Select(static import => import.NamespaceOrType.GetLastToken().ValueText),
        ];
    }
}

public sealed class AliasDeclarationRule() : RuleSource(Descriptors.s_aliasDeclaration) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Syntax([SyntaxKind.UsingDirective], static (node, analysis) => {
                if (node is UsingDirectiveSyntax { Alias.Name.Identifier: { IsMissing: false } alias } directive && !Separates(directive, analysis))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_aliasDeclaration, alias.GetLocation(), alias.ValueText));
            }),
        ];

    private static bool Separates(UsingDirectiveSyntax directive, SyntaxNodeAnalysisContext analysis)
        => analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Name: var alias, Target: INamedTypeSymbol held } && !Sourced(held)
        && Named(directive, [alias, held.Name], analysis).ToImmutableArray() is var named
        && named.Any(type => Same(type, held))
        && named.Any(type => !Same(type, held) && !Sourced(type) && string.Equals(type.Name, held.Name, StringComparison.Ordinal)
            && !SymbolEqualityComparer.Default.Equals(type.ContainingAssembly, held.ContainingAssembly));

    private static IEnumerable<INamedTypeSymbol> Named(UsingDirectiveSyntax directive, ImmutableArray<string> written, SyntaxNodeAnalysisContext analysis)
        => (from tree in directive.GlobalKeyword.IsKind(SyntaxKind.GlobalKeyword) ? analysis.Compilation.SyntaxTrees : [directive.SyntaxTree]
            let model = tree == analysis.SemanticModel.SyntaxTree ? analysis.SemanticModel : analysis.Compilation.GetSemanticModel(tree)
            from name in tree.GetRoot(analysis.CancellationToken).DescendantNodes().OfType<SimpleNameSyntax>()
            where written.Contains(name.Identifier.ValueText, StringComparer.Ordinal) && name.FirstAncestorOrSelf<UsingDirectiveSyntax>() is null
            select model.GetSymbolInfo(name, analysis.CancellationToken).Symbol).OfType<INamedTypeSymbol>();
}

public sealed class QueryKeywordNameRule() : RuleSource(Descriptors.s_queryKeywordName) {
    private static readonly ImmutableHashSet<SyntaxKind> s_keywords = [
        SyntaxKind.FromKeyword, SyntaxKind.LetKeyword, SyntaxKind.SelectKeyword, SyntaxKind.WhereKeyword, SyntaxKind.JoinKeyword, SyntaxKind.IntoKeyword,
        SyntaxKind.OrderByKeyword, SyntaxKind.GroupKeyword, SyntaxKind.ByKeyword, SyntaxKind.OnKeyword, SyntaxKind.EqualsKeyword, SyntaxKind.AscendingKeyword,
        SyntaxKind.DescendingKeyword,
    ];

    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token)
        => [
            new Rule.Syntax([SyntaxKind.QueryExpression], static (node, analysis) => {
                foreach (IdentifierNameSyntax name in node.DescendantNodes().OfType<IdentifierNameSyntax>().Where(held => held.FirstAncestorOrSelf<QueryExpressionSyntax>() == node
                    && s_keywords.Contains(SyntaxFacts.GetContextualKeywordKind(held.Identifier.ValueText))
                    && analysis.SemanticModel.GetSymbolInfo(held, analysis.CancellationToken).Symbol is ILocalSymbol or IParameterSymbol))
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.s_queryKeywordName, name.GetLocation(), name.Identifier.ValueText));
            }),
        ];
}
