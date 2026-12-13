using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QualifiedNameAnalyzer() : RasmAnalyzer(Descriptors.ShadowedName, Descriptors.QualifiedName, Descriptors.RenamedType) {
    protected override void Start(CompilationStartAnalysisContext start) {
        start.RegisterSyntaxNodeAction(
            static node =>
                (node.Node is UsingDirectiveSyntax { Alias: not null } directive
                && node.SemanticModel.GetDeclaredSymbol(directive, node.CancellationToken) is { Target: var target } alias
                && !string.Equals(alias.Name, target.Name, StringComparison.Ordinal)
                    ? [Diagnostic.Create(Descriptors.RenamedType, directive.GetLocation(), alias.Name, target switch {
                        INamespaceSymbol => "namespace",
                        INamedTypeSymbol { IsTupleType: true } => "tuple",
                        INamedTypeSymbol { TypeKind: TypeKind.Delegate } => "delegate",
                        _ => "type",
                    })]
                    : Enumerable.Empty<Diagnostic>()).ToList().ForEach(node.ReportDiagnostic),
            SyntaxKind.UsingDirective);
        ConcurrentDictionary<SyntaxTree, ILookup<string, SimpleNameSyntax>> unqualified = new();
        ConcurrentDictionary<SyntaxTree, ConcurrentDictionary<INamespaceSymbol, bool>> ambiguous = new();
        static bool Looked(SimpleNameSyntax name) =>
            name.Parent switch {
                QualifiedNameSyntax qualified => qualified.Right != name,
                MemberAccessExpressionSyntax access => access.Name != name,
                AliasQualifiedNameSyntax aliased => aliased.Name != name,
                MemberBindingExpressionSyntax => false,
                _ => true,
            };
        start.RegisterSyntaxNodeAction(
            node => {
                (ExpressionSyntax Left, SimpleNameSyntax Right)? parts = node.Node switch {
                    QualifiedNameSyntax qualified => (qualified.Left, qualified.Right),
                    MemberAccessExpressionSyntax access => (access.Expression, access.Name),
                    _ => null,
                };
                if (parts is not (var left, var right)
                    || (node.Node.Parent is QualifiedNameSyntax { Left: var outer } && outer == node.Node)
                    || (node.Node.Parent is MemberAccessExpressionSyntax { Expression: var receiver } && receiver == node.Node)
                    || node.Node.Ancestors().Any(static held => held is UsingDirectiveSyntax)
                    || (node.Node.FirstAncestorOrSelf<BaseNamespaceDeclarationSyntax>() is { Name: var declared } && declared.Span.Contains(node.Node.Span)))
                    return;
                CancellationToken token = node.CancellationToken;
                SemanticModel model = node.SemanticModel;
                ISymbol? owner = model.GetSymbolInfo(left, token).Symbol;
                if (owner is not (INamespaceSymbol or INamedTypeSymbol) || Sourced(owner)) return;
                ImmutableArray<ISymbol> scopes = [.. model.GetImportScopes(node.Node.SpanStart, token).SelectMany(static scope => scope.Imports).Select(static import => import.NamespaceOrType)];
                if ((owner is INamedTypeSymbol) != Among(owner, scopes) || model.GetSymbolInfo(right, token).Symbol is not { } target || target is INamespaceSymbol) return;
                bool typed = SyntaxFacts.IsInNamespaceOrTypeContext((ExpressionSyntax)node.Node);
                ImmutableArray<ISymbol> visible = [..
                    from found in model.LookupSymbols(node.Node.SpanStart, name: right.Identifier.ValueText)
                    where !Same(found, target) && (!typed || found is INamespaceOrTypeSymbol or IAliasSymbol)
                    where !Same(found switch {
                        IFieldSymbol field => field.Type,
                        IPropertySymbol property => property.Type,
                        ILocalSymbol local => local.Type,
                        IParameterSymbol parameter => parameter.Type,
                        _ => null,
                    }, target)
                    select found];
                ILookup<string, SimpleNameSyntax> used = unqualified.GetOrAdd(
                    node.Node.SyntaxTree,
                    tree => tree.GetRoot(token).DescendantNodes().OfType<SimpleNameSyntax>().Where(Looked).ToLookup(static held => held.Identifier.ValueText, StringComparer.Ordinal));
                bool Ambiguous(INamedTypeSymbol member) =>
                    used[member.Name].Any(held => held.Arity == member.Arity && model.GetAliasInfo(held, token) is null
                        && model.GetSymbolInfo(held, token).Symbol is INamedTypeSymbol { ContainingType: null } bound && !Same(bound, member));
                if (visible.FirstOrDefault(static found => found is not IAliasSymbol && Sourced(found)) is { } shadowing)
                    node.ReportDiagnostic(Diagnostic.Create(Descriptors.ShadowedName, node.Node.GetLocation(), node.Node, shadowing.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat), owner.ToDisplayString()));
                else if (visible.IsEmpty && owner is INamespaceSymbol space
                    && !space.GetTypeMembers().Select(static member => member.Name).Intersect(model.LookupSymbols(node.Node.SpanStart).Where(Sourced).Select(static symbol => symbol.Name), StringComparer.Ordinal).Any()
                    && !ambiguous.GetOrAdd(node.Node.SyntaxTree, static _ => new(SymbolEqualityComparer.Default)).GetOrAdd(space, importedSpace => importedSpace.GetTypeMembers().Any(Ambiguous)))
                    node.ReportDiagnostic(Diagnostic.Create(Descriptors.QualifiedName, node.Node.GetLocation(), node.Node, owner.ToDisplayString(), right));
            },
            SyntaxKind.QualifiedName,
            SyntaxKind.SimpleMemberAccessExpression);
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class AliasQualifierAnalyzer() : RasmAnalyzer(Descriptors.AliasQualifier) {
    protected override void Start(CompilationStartAnalysisContext start) =>
        start.RegisterSyntaxNodeAction(
            static node =>
                (node.Node is AliasQualifiedNameSyntax { Alias.Identifier.RawKind: (int)SyntaxKind.GlobalKeyword } qualified
                    ? [Diagnostic.Create(Descriptors.AliasQualifier, qualified.GetLocation(), qualified)]
                    : Enumerable.Empty<Diagnostic>()).ToList().ForEach(node.ReportDiagnostic),
            SyntaxKind.AliasQualifiedName);
}
