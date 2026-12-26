using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ShadowedNameRule() : CompilationStartAnalyzer(Descriptors.ShadowedName) {
    private sealed class ScopeCache(CompilationStart host) {
        private readonly ImmutableHashSet<string> _assemblyNames = CollectAssemblyNames(host.Compilation.Assembly);
        private readonly ConcurrentDictionary<SyntaxTree, ImmutableHashSet<string>> _treeNames = new();
        private readonly ConcurrentDictionary<SyntaxNode, ImmutableHashSet<INamespaceOrTypeSymbol>> _imports = new();

        internal bool MayShadow(SyntaxTree tree, string name, CancellationToken token)
            => _assemblyNames.Contains(name) || _treeNames.GetOrAdd(tree, source => CollectTreeNames(source, token)).Contains(name);

        internal bool IsImported(SyntaxNode use, INamespaceOrTypeSymbol owner, SemanticModel model, CancellationToken token)
            => _imports.GetOrAdd(
                use.Ancestors().FirstOrDefault(static ancestor => ancestor is BaseNamespaceDeclarationSyntax) ?? use.SyntaxTree.GetRoot(token),
                _ => [
                    with(DeclarationComparer.s_shared),
                    .. model.GetImportScopes(use.SpanStart, token).SelectMany(static scope => scope.Imports).Select(static import => import.NamespaceOrType),
                ]).Contains(owner);

        private static ImmutableHashSet<string> CollectAssemblyNames(IAssemblySymbol assembly)
            => [
                with(StringComparer.Ordinal),
                "value", "field",
                .. TraverseBreadthFirst<INamespaceOrTypeSymbol>([assembly.GlobalNamespace], static container => container switch {
                    INamespaceSymbol space => space.GetMembers(),
                    INamedTypeSymbol type => type.GetTypeMembers(),
                    _ => [],
                }, DeclarationComparer.s_shared).OfType<INamedTypeSymbol>().SelectMany(static type => (IEnumerable<string>)[
                    type.Name,
                    .. type.TypeParameters.Select(static parameter => parameter.Name),
                    .. type.GetMembers().SelectMany(static member => member is IMethodSymbol method
                        ? method.TypeParameters.Select(static parameter => parameter.Name).Prepend(member.Name)
                        : [member.Name]),
                ]),
            ];

        private static ImmutableHashSet<string> CollectTreeNames(SyntaxTree tree, CancellationToken token)
            => [
                with(StringComparer.Ordinal),
                .. tree.GetRoot(token).DescendantNodes().Select(static node => node switch {
                    ParameterSyntax parameter => parameter.Identifier.ValueText,
                    VariableDeclaratorSyntax variable => variable.Identifier.ValueText,
                    SingleVariableDesignationSyntax designation => designation.Identifier.ValueText,
                    ForEachStatementSyntax loop => loop.Identifier.ValueText,
                    CatchDeclarationSyntax caught => caught.Identifier.ValueText,
                    LocalFunctionStatementSyntax local => local.Identifier.ValueText,
                    TypeParameterSyntax parameter => parameter.Identifier.ValueText,
                    FromClauseSyntax from => from.Identifier.ValueText,
                    LetClauseSyntax let => let.Identifier.ValueText,
                    JoinClauseSyntax join => join.Identifier.ValueText,
                    JoinIntoClauseSyntax into => into.Identifier.ValueText,
                    QueryContinuationSyntax continuation => continuation.Identifier.ValueText,
                    _ => null,
                }).OfType<string>(),
            ];
    }

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ScopeCache scopes = host.Table(static start => new ScopeCache(start));
        return [
            new AnalyzerAction.Syntax([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], (node, analysis)
                => node is ExpressionSyntax use && Split(use) is (var qualifier, { } name)
                    && scopes.MayShadow(use.SyntaxTree, name.Identifier.ValueText, analysis.CancellationToken)
                    && !use.AncestorsAndSelf().Any(static part => part is UsingDirectiveSyntax || (part.Parent is BaseNamespaceDeclarationSyntax declaration && declaration.Name == part))
                    && HidingSymbol(use, qualifier, name, scopes, analysis.SemanticModel, analysis.CancellationToken) is { } symbol
                        ? [Diagnostic.Create(Descriptors.ShadowedName, use.GetLocation(), use, symbol.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat))]
                        : []),
        ];
    }

    private static (ExpressionSyntax? Qualifier, SimpleNameSyntax? Name) Split(ExpressionSyntax use)
        => use switch {
            QualifiedNameSyntax name => (name.Left, name.Right),
            MemberAccessExpressionSyntax access => (access.Expression, access.Name),
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } name => (null, name.Name),
            _ => (null, null),
        };

    private static ISymbol? HidingSymbol(ExpressionSyntax use, ExpressionSyntax? qualifier, SimpleNameSyntax name, ScopeCache scopes, SemanticModel model, CancellationToken token)
        => Iterate(qualifier, static part => Split(part).Qualifier).LastOrDefault() is var root
        && root is null or (TypeSyntax and not AliasQualifiedNameSyntax { Alias.Identifier.RawKind: not (int)SyntaxKind.GlobalKeyword })
        && (qualifier is null ? null : model.GetSymbolInfo(qualifier, token).Symbol) is var owner && (qualifier is null || owner is INamespaceOrTypeSymbol)
        && model.GetSymbolInfo(name, token).Symbol is { } target && !IsInSource(target)
        && (owner switch {
            null => target is INamespaceOrTypeSymbol,
            INamespaceOrTypeSymbol container => target is not INamespaceSymbol
                && (scopes.IsImported(use, container, model, token)
                    || (container is INamespaceSymbol && ContainingSymbols(model.GetEnclosingSymbol(use.SpanStart, token)).Any(enclosing => IsSame(enclosing, container)))),
            _ => false,
        })
        && (root is not IdentifierNameSyntax identifier || model.GetAliasInfo(identifier, token) is null)
            ? (SyntaxFacts.IsInNamespaceOrTypeContext(use)
                ? model.LookupNamespacesAndTypes(use.SpanStart, name: name.Identifier.ValueText)
                : model.LookupSymbols(use.SpanStart, name: name.Identifier.ValueText))
                .FirstOrDefault(symbol => IsSame(symbol.ContainingAssembly, model.Compilation.Assembly) && symbol is not (INamespaceSymbol or IAliasSymbol) && !IsSame(symbol, target)
                    && (symbol is IMethodSymbol || !IsSame(MemberType(symbol), target))
                    && (symbol is not INamedTypeSymbol type || type.Arity == name.Arity) && !HasExternalName(symbol))
            : null;

    private static bool HasExternalName(ISymbol symbol)
        => symbol is IParameterSymbol { ContainingSymbol: { } owner } parameter
            ? OverriddenOrImplementedMembers(owner).Any(contract => !IsInSource(contract)
                && (contract switch { IMethodSymbol method => method.Parameters, IPropertySymbol property => property.Parameters, _ => [] })
                    .ElementAtOrDefault(parameter.Ordinal) is { } original && string.Equals(original.Name, parameter.Name, StringComparison.Ordinal))
            : OverriddenOrImplementedMembers(symbol).Any(static contract => !IsInSource(contract));
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AliasDeclarationRule() : CompilationStartAnalyzer(Descriptors.AliasDeclaration) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        ConcurrentDictionary<SyntaxTree, ImmutableArray<INamedTypeSymbol>> references = new();
        bool SeparatesSameNames(INamedTypeSymbol target, UsingDirectiveSyntax directive, CancellationToken cancellation)
            => (directive.GlobalKeyword.IsKind(SyntaxKind.GlobalKeyword) ? host.Compilation.SyntaxTrees : [directive.SyntaxTree])
                .SelectMany(tree => references.GetOrAdd(tree, source => UsedTypes(host.Model(source), cancellation)))
                .Where(type => type.Arity == target.Arity && string.Equals(type.Name, target.Name, StringComparison.Ordinal))
                .ToImmutableArray() is var types && types.Any(type => IsSame(type, target)) && types.Any(type => !IsSame(type, target));
        return [
            new AnalyzerAction.Syntax([SyntaxKind.UsingDirective], (node, analysis)
                => node is UsingDirectiveSyntax { Alias.Name.Identifier: { IsMissing: false } alias } directive
                    && analysis.SemanticModel.GetDeclaredSymbol(directive, analysis.CancellationToken) is { Target: var target and not IErrorTypeSymbol }
                    && !(ReferencedType(target) is { } type && SeparatesSameNames(type, directive, analysis.CancellationToken))
                        ? [Diagnostic.Create(Descriptors.AliasDeclaration, alias.GetLocation(), alias.ValueText)]
                        : []),
        ];
    }

    private static ImmutableArray<INamedTypeSymbol> UsedTypes(SemanticModel model, CancellationToken token) {
        CompilationUnitSyntax root = model.SyntaxTree.GetCompilationUnitRoot(token);
        IEnumerable<int> positions = root.DescendantNodes(static node => node is CompilationUnitSyntax or BaseNamespaceDeclarationSyntax).OfType<BaseNamespaceDeclarationSyntax>()
            .Where(static scope => scope.Usings.Any(static directive => directive.Alias is not null) && scope.Members.Any())
            .Select(static scope => scope.Members[0].SpanStart).Prepend(root.Members.FirstOrDefault()?.SpanStart ?? root.Span.End);
        ImmutableHashSet<string> names = [
            with(StringComparer.Ordinal),
            .. from position in positions
               from scope in model.GetImportScopes(position, token)
               from alias in scope.Aliases
               where ReferencedType(alias.Target) is not null
               from name in new[] { alias.Name, alias.Target.Name }
               select name,
        ];
        return names.IsEmpty ? [] : [
            .. (from name in root.DescendantNodes(static node => node is not UsingDirectiveSyntax).OfType<SimpleNameSyntax>()
                where name.Parent is not (NameColonSyntax or NameEqualsSyntax)
                    && (names.Contains(name.Identifier.ValueText) || (name.Parent is AttributeSyntax && names.Contains($"{name.Identifier.ValueText}Attribute")))
                select ReferencedType(model.GetSymbolInfo(name, token).Symbol)).OfType<INamedTypeSymbol>().Distinct<INamedTypeSymbol>(DeclarationComparer.s_shared),
        ];
    }

    private static INamedTypeSymbol? ReferencedType(ISymbol? symbol)
        => (symbol is IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: var created } ? created : symbol) is INamedTypeSymbol type
            && !IsInSource(type) ? type : null;
}
