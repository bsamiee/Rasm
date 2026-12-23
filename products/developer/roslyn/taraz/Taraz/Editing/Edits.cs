using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Edits {
    private static readonly SymbolDisplayFormat s_escapedFormat
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.EscapeKeywordIdentifiers);

    // --- [REWRITES]

    internal static Edit.Replacement Replace(SyntaxNode target, Rewrite rewrite) => rewrite.ToEdit(target.GetLocation());

    internal static ImmutableArray<Edit> Fold(SyntaxNode site, IOperation read, SyntaxNode body, SemanticModel model, CancellationToken token) {
        ISymbol? member = TargetSymbol(read);
        ImmutableArray<IArgumentOperation> arguments = CallGraph.Arguments(read);
        IOperation? receiver = CallGraph.Instance(read) is not IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } and { } instance ? instance : null;
        Edit? Substitute(SyntaxNode node)
            => (node, model.GetSymbolInfo(node, token).Symbol) switch {
                (ThisExpressionSyntax, _) when receiver is { } target => Replace(node, $"{target}"),
                (IdentifierNameSyntax, IParameterSymbol parameter) when IsSame(parameter.ContainingSymbol, member) => read is IMethodReferenceOperation
                    ? Replace(node, $"{parameter}")
                    : arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == parameter.Ordinal) is { Value: var value } ? Replace(node, $"{value}") : null,
                (IdentifierNameSyntax, ITypeParameterSymbol type) when member is IMethodSymbol method && IsSame(type.ContainingSymbol, method)
                    => Replace(node, $"{method.TypeArguments[type.Ordinal]}"),
                (SimpleNameSyntax name, { IsStatic: false, Kind: SymbolKind.Field or SymbolKind.Property or SymbolKind.Method or SymbolKind.Event, ContainingType: { } owner })
                    when receiver is { } target && !(name.Parent is MemberAccessExpressionSyntax access && access.Name == name)
                    && name.Parent is not (MemberBindingExpressionSyntax or NameColonSyntax) && InheritsFrom(member?.ContainingType, owner) => Replace(node, $"{target}.{node}"),
                _ => null,
            };
        return [
            (member, read) switch {
                (IMethodSymbol { Parameters: [var only] }, IMethodReferenceOperation) => Replace(site, $"{only} => {body}"),
                (IMethodSymbol { Parameters: var parameters }, IMethodReferenceOperation) => Replace(site, $"({parameters:,}) => {body}"),
                _ => Replace(site, $"{body}"),
            },
            .. body.DescendantNodesAndSelf().Where(static node => node is SimpleNameSyntax or ThisExpressionSyntax).Select(Substitute).OfType<Edit>(),
        ];
    }

    internal static Edit Remove(SyntaxNode target, CancellationToken token)
        => new Edit.Removal(Location.Create(target.SyntaxTree, SpanWithSeparator(target is AttributeSyntax { Parent: AttributeListSyntax { Attributes.Count: 1 } list } ? list : target, token)));

    private static TextSpan SpanWithSeparator(SyntaxNode target, CancellationToken token) {
        (SyntaxToken first, SyntaxToken last) = (target.GetFirstToken(), target.GetLastToken());
        (SyntaxToken previous, SyntaxToken next) = (first.GetPreviousToken(), last.GetNextToken());
        bool IsSeparator(SyntaxToken separator) => separator.IsKind(SyntaxKind.CommaToken) && separator.Parent == target.Parent;
        return IsSeparator(next)
            ? TextChanges.RemovalSpan(first, next, token)
            : IsSeparator(previous) ? TextSpan.FromBounds(previous.SpanStart, last.Span.End) : TextChanges.RemovalSpan(first, last, token);
    }

    // --- [REPORTS]

    internal static Diagnostic With(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments)
        => rule.TryWith(site, model, edits, token, arguments) ?? Diagnostic.Create(rule, site, [.. arguments]);

    internal static Diagnostic? TryWith(
        this DiagnosticDescriptor rule, Location site, SemanticModel model, ImmutableArray<Edit> edits, CancellationToken token, params ImmutableArray<object?> arguments) {
        ImmutableArray<Edit> flat = TextChanges.Compose(edits, token, (replacement, target) => WriteTypes(replacement, target, model));
        if (!new EditBinding(model, flat, token).PreservesMeaning) return null;
        (ImmutableArray<Location> locations, ImmutableDictionary<string, string?> properties) = TextChanges.Encode(flat);
        return Diagnostic.Create(rule, site, locations, properties, [.. arguments]);
    }

    private static Edit.Replacement WriteTypes(Edit.Replacement replacement, Location target, SemanticModel model)
        => replacement.Types.IsEmpty || target.SourceTree is not { } tree ? replacement : replacement with {
            Text = TextChanges.Expand(replacement.Text, Edit.Type, replacement.Types.Select(type =>
                type.ToMinimalDisplayString(tree == model.SyntaxTree ? model : model.Compilation.GetSemanticModel(tree), target.SourceSpan.Start, s_escapedFormat))),
            Members = [.. replacement.Members, .. replacement.Types.SelectMany(NamedTypes)],
            Types = [],
        };

    private static IEnumerable<ISymbol> NamedTypes(ITypeSymbol type)
        => type switch {
            IArrayTypeSymbol array => NamedTypes(array.ElementType),
            INamedTypeSymbol { IsTupleType: true, TupleElements: var elements } => elements.SelectMany(static element => NamedTypes(element.Type)),
            INamedTypeSymbol { OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, TypeArguments: [var underlying] } => NamedTypes(underlying),
            INamedTypeSymbol { SpecialType: not SpecialType.None } => [],
            INamedTypeSymbol named => named.TypeArguments.SelectMany(NamedTypes).Prepend(named),
            ITypeParameterSymbol => [type],
            _ => [],
        };
}
