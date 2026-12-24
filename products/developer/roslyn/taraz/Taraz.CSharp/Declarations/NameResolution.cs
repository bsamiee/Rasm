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
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Syntax([SyntaxKind.QualifiedName, SyntaxKind.SimpleMemberAccessExpression, SyntaxKind.AliasQualifiedName], static (node, analysis)
                => node is ExpressionSyntax use && Split(use) is (var qualifier, { } name)
                    && !use.AncestorsAndSelf().Any(static part => part is UsingDirectiveSyntax || (part.Parent is BaseNamespaceDeclarationSyntax declaration && declaration.Name == part))
                    && HidingSymbol(use, qualifier, name, analysis.SemanticModel, analysis.CancellationToken) is { } symbol
                        ? [Diagnostic.Create(Descriptors.ShadowedName, use.GetLocation(), use, symbol.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat))]
                        : []),
        ];

    private static (ExpressionSyntax? Qualifier, SimpleNameSyntax? Name) Split(ExpressionSyntax use)
        => use switch {
            QualifiedNameSyntax name => (name.Left, name.Right),
            MemberAccessExpressionSyntax access => (access.Expression, access.Name),
            AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } name => (null, name.Name),
            _ => (null, null),
        };

    private static ISymbol? HidingSymbol(ExpressionSyntax use, ExpressionSyntax? qualifier, SimpleNameSyntax name, SemanticModel model, CancellationToken token)
        => Iterate(qualifier, static part => Split(part).Qualifier).LastOrDefault() is var root
        && root is null or (TypeSyntax and not AliasQualifiedNameSyntax { Alias.Identifier.RawKind: not (int)SyntaxKind.GlobalKeyword })
        && (qualifier is null ? null : model.GetSymbolInfo(qualifier, token).Symbol) is var owner && (qualifier is null || owner is INamespaceOrTypeSymbol)
        && model.GetSymbolInfo(name, token).Symbol is { } target && !IsInSource(target)
        && (owner is null ? target is INamespaceOrTypeSymbol : target is not INamespaceSymbol
            && (model.GetImportScopes(use.SpanStart, token).Any(scope => scope.Imports.Any(import => IsSame(import.NamespaceOrType, owner)))
                || (owner is INamespaceSymbol && ContainingSymbols(model.GetEnclosingSymbol(use.SpanStart, token)).Any(container => IsSame(container, owner)))))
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
