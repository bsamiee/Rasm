using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SymbolFacts {

    // --- [REPORTS]

    internal static readonly SymbolDisplayFormat s_displayFormat
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    // --- [SYMBOLS]

    internal static ImmutableArray<IMethodSymbol> GetMethods(INamedTypeSymbol? owner, params ImmutableArray<string> names)
        => owner is null ? [] : [.. names.SelectMany(name => owner.GetMembers(name)).OfType<IMethodSymbol>()];

    internal static bool IsSame(ISymbol? symbol, ISymbol? other) => symbol is not null && other is not null && DeclarationComparer.s_shared.Equals(symbol, other);

    internal static bool IsOneOf<T>(ISymbol? symbol, ImmutableArray<T> members) where T : class, ISymbol
        => symbol is not null && members.CastArray<ISymbol>().Contains(symbol, DeclarationComparer.s_shared);

    internal static IEnumerable<T> Iterate<T>(T? seed, Func<T, T?> next) where T : class {
        for (T? item = seed; item is not null; item = next(item)) yield return item;
    }

    internal static IEnumerable<TNode> TraverseBreadthFirst<TNode>(IEnumerable<TNode> seeds, Func<TNode, IEnumerable<TNode>> next, IEqualityComparer<TNode>? comparer = null)
        => Iterate(Frontier<TNode>.After(ImmutableHashSet<TNode>.Empty.WithComparer(comparer), seeds), frontier => Frontier<TNode>.After(frontier.Seen, frontier.Nodes.SelectMany(next)))
            .SelectMany(static frontier => frontier.Nodes);

    private sealed record Frontier<TNode>(ImmutableHashSet<TNode> Seen, ImmutableArray<TNode> Nodes) {
        internal static Frontier<TNode>? After(ImmutableHashSet<TNode> seen, IEnumerable<TNode> candidates)
            => candidates.Distinct(seen.KeyComparer).Where(node => !seen.Contains(node)).ToImmutableArray() is { IsEmpty: false } nodes ? new(seen.Union(nodes), nodes) : null;
    }

    internal static IEnumerable<ISymbol> ContainingSymbols(ISymbol? symbol) => Iterate(symbol, static inner => inner.ContainingSymbol);

    internal static IEnumerable<ITypeSymbol> BaseTypesAndSelf(ITypeSymbol? type) => Iterate(type, static derived => derived.BaseType);

    internal static ISymbol EnclosingMember(ISymbol symbol)
        => ContainingSymbols(symbol).First(static container => container is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction });

    internal static bool InheritsFrom(ITypeSymbol? type, INamedTypeSymbol? root) => root is not null && BaseTypesAndSelf(type).Any(ancestor => IsSame(ancestor, root));

    internal static AttributeData? FindAttribute(ISymbol symbol, INamedTypeSymbol? attribute)
        => attribute is null ? null : symbol.GetAttributes().FirstOrDefault(data => IsSame(data.AttributeClass, attribute));

    internal static bool InAssemblyOf(ISymbol? symbol, INamedTypeSymbol? package)
        => symbol is not null && package is not null && !IsInSource(symbol) && SymbolEqualityComparer.Default.Equals(symbol.ContainingAssembly, package.ContainingAssembly);

    internal static bool IsInSource(ISymbol symbol) => symbol.Locations.Any(static location => location.IsInSource);

    internal static bool HasFriendAssembly(CompilationStart host)
        => host.Type(typeof(InternalsVisibleToAttribute)) is { } friend
        && host.Compilation.Assembly.GetAttributes().Any(attribute => IsSame(attribute.AttributeClass, friend));

    internal static bool IsNonVirtual(IMethodSymbol method) => method.IsSealed || method.ContainingType?.IsSealed is true || method is { IsVirtual: false, IsOverride: false, IsAbstract: false };

    internal static bool IsExternallyVisible(ISymbol symbol)
        => !ExplicitImplementations(symbol).IsEmpty
        || ContainingSymbols(symbol).TakeWhile(static container => container is not INamespaceSymbol)
            .All(static declaration => declaration.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal || declaration is IParameterSymbol);

    internal static bool ContainsTypeParameter(ITypeSymbol type, ITypeParameterSymbol parameter)
        => SymbolEqualityComparer.Default.Equals(type, parameter) || type switch {
            INamedTypeSymbol named => named.TypeArguments.Any(argument => ContainsTypeParameter(argument, parameter))
                || (named.ContainingType is { } owner && ContainsTypeParameter(owner, parameter)),
            IArrayTypeSymbol array => ContainsTypeParameter(array.ElementType, parameter),
            IPointerTypeSymbol pointer => ContainsTypeParameter(pointer.PointedAtType, parameter),
            IFunctionPointerTypeSymbol { Signature: var signature }
                => ContainsTypeParameter(signature.ReturnType, parameter) || signature.Parameters.Any(input => ContainsTypeParameter(input.Type, parameter)),
            _ => false,
        };

    internal static bool IsOrImplements(IMethodSymbol method, ISymbol member)
        => IsSame(method, member) || (member.ContainingType?.TypeKind is TypeKind.Interface && ImplementedInterfaceMembers(method).Any(contract => IsSame(contract, member)));

    internal static IEnumerable<ISymbol> ImplementedInterfaceMembers(ISymbol member) {
        if (member.ContainingType is not { AllInterfaces.IsEmpty: false } owner || member.Kind is not (SymbolKind.Method or SymbolKind.Property or SymbolKind.Event)) return [];

        ImmutableArray<ISymbol> explicitMembers = ExplicitImplementations(member);
        if (member.DeclaredAccessibility is not Accessibility.Public) return explicitMembers;

        IEnumerable<ISymbol> implicitMembers =
            from face in owner.AllInterfaces
            from contract in face.GetMembers(member.Name)
            where contract.Kind == member.Kind && IsSame(owner.FindImplementationForInterfaceMember(contract), member)
            select contract;
        return explicitMembers.IsEmpty ? implicitMembers : explicitMembers.Concat(implicitMembers).Distinct(SymbolEqualityComparer.Default);
    }

    private static ImmutableArray<ISymbol> ExplicitImplementations(ISymbol member)
        => member switch {
            IMethodSymbol method => method.ExplicitInterfaceImplementations.CastArray<ISymbol>(),
            IPropertySymbol property => property.ExplicitInterfaceImplementations.CastArray<ISymbol>(),
            IEventSymbol notification => notification.ExplicitInterfaceImplementations.CastArray<ISymbol>(),
            _ => [],
        };

    internal static bool ImplementsInterfaceMember(ISymbol member) => ImplementedInterfaceMembers(member).Any();

    internal static IEnumerable<ISymbol> OverriddenOrImplementedMembers(ISymbol member)
        => OverriddenMembersAndSelf(member).SelectMany(static overridden => ImplementedInterfaceMembers(overridden).Prepend(overridden));

    internal static bool OverridesOrImplements(IMethodSymbol method, Func<ISymbol, bool> contract) => OverriddenOrImplementedMembers(method).Any(contract);

    internal static ITypeSymbol? MemberType(ISymbol? member)
        => member switch {
            IMethodSymbol method => method.ReturnType,
            IPropertySymbol property => property.Type,
            IFieldSymbol field => field.Type,
            ILocalSymbol local => local.Type,
            IParameterSymbol parameter => parameter.Type,
            _ => null,
        };

    internal static bool HasBackingField(ISymbol member)
        => member is IFieldSymbol || (member.ContainingType is { } owner && owner.GetMembers().OfType<IFieldSymbol>().Any(field => IsSame(field.AssociatedSymbol, member)));

    internal static ISymbol AssociatedMember(ISymbol symbol) => symbol is IMethodSymbol { AssociatedSymbol: { } associated } ? associated : symbol;

    internal static IEnumerable<ISymbol> OverriddenMembersAndSelf(ISymbol? member)
        => Iterate(member, static overriding => overriding switch {
            IMethodSymbol method => method.OverriddenMethod,
            IPropertySymbol property => property.OverriddenProperty,
            IEventSymbol notification => notification.OverriddenEvent,
            _ => null,
        });

    internal static string DisplayName(ISymbol member)
        => member switch {
            IMethodSymbol { MethodKind: MethodKind.Constructor, ContainingType: { } type } => $"new {type.Name}",
            { ContainingType: { } type } => $"{type.Name}.{member.Name}",
            _ => member.Name,
        };

    internal static ISymbol OriginalDeclaration(ISymbol value)
        => value switch {
            IMethodSymbol { ReducedFrom: { } method } => OriginalDeclaration(method),
            IMethodSymbol { AssociatedExtensionImplementation: { } implementation } => implementation.OriginalDefinition,
            IMethodSymbol { PartialDefinitionPart: { } method } => method.OriginalDefinition,
            IPropertySymbol { PartialDefinitionPart: { } property } => property.OriginalDefinition,
            IEventSymbol { PartialDefinitionPart: { } notification } => notification.OriginalDefinition,
            _ => value.OriginalDefinition,
        };
}

internal sealed class DeclarationComparer : IEqualityComparer<ISymbol> {
    internal static readonly DeclarationComparer s_shared = new();

    public bool Equals(ISymbol? x, ISymbol? y)
        => ReferenceEquals(x, y) || (x is not null && y is not null && SymbolEqualityComparer.Default.Equals(OriginalDeclaration(x), OriginalDeclaration(y)));

    public int GetHashCode(ISymbol obj) => obj is null ? 0 : SymbolEqualityComparer.Default.GetHashCode(OriginalDeclaration(obj));
}
