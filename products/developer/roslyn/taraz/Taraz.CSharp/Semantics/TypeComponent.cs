using System.Collections.Immutable;
using Microsoft.CodeAnalysis;

namespace Taraz.CSharp.Semantics;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TypeComponent(ITypeSymbol Type, ISymbol? Symbol = null) {
    private INamedTypeSymbol? Owner { get; init; }

    internal static IEnumerable<TypeComponent> Fields(ITypeSymbol type)
        => type.GetMembers().OfType<IFieldSymbol>().Where(static field => !field.IsStatic).Select(static field => new TypeComponent(field.Type, field.AssociatedSymbol ?? field));

    internal static IEnumerable<TypeComponent> Variants(INamedTypeSymbol type, ISymbol? symbol, CancellationToken token)
        => (type.IsClosed ? type.GetClosedDerivedTypeInfo(token).ClosedDerivedTypes : type.GetTypeMembers().Where(nested => InheritsFrom(nested.BaseType, type)))
            .Select(derived => new TypeComponent(derived, symbol));

    internal static IEnumerable<TypeComponent> From(IEnumerable<ITypeSymbol> roots, Func<TypeComponent, IEnumerable<TypeComponent>> children) {
        ImmutableArray<TypeComponent> start = [.. roots.Select(static type => new TypeComponent(type))];
        Dictionary<TypeComponent, ImmutableArray<TypeComponent>> components = [];
        ImmutableArray<TypeComponent> DeclaredParts(TypeComponent item)
            => components.TryGetValue(item, out ImmutableArray<TypeComponent> parts) ? parts
                : components[item] = [.. children(item).Select(child => child with {
                    Owner = item.Type is INamedTypeSymbol { IsGenericType: true, IsDefinition: true } open ? open : item.Owner,
                })];

        ImmutableList<TypeComponent>? Expand(ImmutableList<TypeComponent> known) {
            ILookup<(INamedTypeSymbol? Owner, ITypeSymbol Parameter), ISymbol?> uses = known.Where(static item => item.Type is ITypeParameterSymbol)
                .ToLookup(static item => (item.Owner, item.Type), static item => item.Symbol);
            IEnumerable<TypeComponent> Parts(TypeComponent item)
                => item.Type is INamedTypeSymbol { IsGenericType: true, IsDefinition: false, IsTupleType: false } bound
                    ? [
                        new(bound.OriginalDefinition, item.Symbol),
                        .. from owner in Iterate(bound, static enclosing => enclosing.ContainingType)
                           from slot in owner.OriginalDefinition.TypeParameters
                           from use in uses[(bound.OriginalDefinition, slot)]
                           select item with { Type = owner.TypeArguments[slot.Ordinal], Symbol = item.Symbol ?? use },
                    ]
                    : DeclaredParts(item);
            ImmutableArray<TypeComponent> discovered = [.. TraverseBreadthFirst(start, Parts).Except(known)];
            return discovered.IsEmpty ? null : known.AddRange(discovered);
        }

        return Iterate(Expand([]), known => known.Any(static item => item.Type is ITypeParameterSymbol) ? Expand(known) : null).LastOrDefault() ?? [];
    }
}
