using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;

namespace Rasm.Analyzers;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QualifiedNameAnalyzer : DiagnosticAnalyzer {

    // --- [RULES]

    private static readonly DiagnosticDescriptor Shadowed = new(
        "RASM3009",
        "Qualified name around a project declaration, rename the declaration",
        "`{0}` is qualified around project declaration `{1}`, rename `{1}` and import `{2}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Rename each project type, member, parameter, or local shadowing a package or statically imported name, then import its owner.",
        Link());

    private static readonly DiagnosticDescriptor Qualified = new(
        "RASM3010",
        "Qualified name with no clash, import and write the simple name",
        "`{0}` clashes with nothing in scope, import `{1}` and write `{2}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Import package namespaces and write simple names when no namespace type clashes with project declarations or file simple names.",
        Link());

    private static readonly DiagnosticDescriptor Renamed = new(
        "RASM3014",
        "Using alias renames a type or namespace, write its name at each use",
        "`{0}` renames a {1}, write the {1} at each use",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Write types, delegates, and namespaces by their own names, which an alias choosing between two imported types of one name keeps. A tuple alias stays where more than one use reads its shape.",
        Link());

    public override ImmutableArray<DiagnosticDescriptor> SupportedDiagnostics => [Shadowed, Qualified, Renamed];

    public override void Initialize(AnalysisContext context) {
        context.EnableConcurrentExecution();
        context.ConfigureGeneratedCodeAnalysis(GeneratedCodeAnalysisFlags.None);
        context.RegisterSyntaxNodeAction(
            static node => {
                if (node.Node is UsingDirectiveSyntax { Alias: not null } directive
                    && node.SemanticModel.GetDeclaredSymbol(directive, node.CancellationToken) is { Target: var target } alias
                    && (target is INamedTypeSymbol { IsTupleType: true }
                        ? directive.GlobalKeyword.IsKind(SyntaxKind.None) && !directive.Parent!.DescendantNodes().OfType<IdentifierNameSyntax>()
                            .Where(used => string.Equals(used.Identifier.ValueText, alias.Name, StringComparison.Ordinal)
                                && SymbolEqualityComparer.Default.Equals(node.SemanticModel.GetAliasInfo(used, node.CancellationToken), alias)).Skip(1).Any()
                        : !string.Equals(alias.Name, target.Name, StringComparison.Ordinal)))
                    node.ReportDiagnostic(Diagnostic.Create(Renamed, directive.GetLocation(), alias.Name, target switch {
                        INamespaceSymbol => "namespace",
                        INamedTypeSymbol { IsTupleType: true } => "tuple",
                        INamedTypeSymbol { TypeKind: TypeKind.Delegate } => "delegate",
                        _ => "type",
                    }));
            },
            SyntaxKind.UsingDirective);
        context.RegisterCompilationStartAction(static start => {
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
                        node.ReportDiagnostic(Diagnostic.Create(Shadowed, node.Node.GetLocation(), node.Node, shadowing.ToDisplayString(SymbolDisplayFormat.MinimallyQualifiedFormat), owner.ToDisplayString()));
                    else if (visible.IsEmpty && owner is INamespaceSymbol space
                        && !space.GetTypeMembers().Select(static member => member.Name).Intersect(model.LookupSymbols(node.Node.SpanStart).Where(Sourced).Select(static symbol => symbol.Name), StringComparer.Ordinal).Any()
                        && !ambiguous.GetOrAdd(node.Node.SyntaxTree, static _ => new(SymbolEqualityComparer.Default)).GetOrAdd(space, importedSpace => importedSpace.GetTypeMembers().Any(Ambiguous)))
                        node.ReportDiagnostic(Diagnostic.Create(Qualified, node.Node.GetLocation(), node.Node, owner.ToDisplayString(), right));
                },
                SyntaxKind.QualifiedName,
                SyntaxKind.SimpleMemberAccessExpression);
        });
    }
}
