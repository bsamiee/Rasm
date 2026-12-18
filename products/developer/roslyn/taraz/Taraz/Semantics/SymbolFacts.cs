using System.Collections.Immutable;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SymbolFacts {

    // --- [REPORTS]

    internal static readonly SymbolDisplayFormat s_shown
        = SymbolDisplayFormat.MinimallyQualifiedFormat.AddMiscellaneousOptions(SymbolDisplayMiscellaneousOptions.IncludeNullableReferenceTypeModifier);

    // --- [SYMBOLS]

    internal static ImmutableArray<IMethodSymbol> Members(INamedTypeSymbol? owner, params ImmutableArray<string> names)
        => [.. names.SelectMany(name => owner?.GetMembers(name) ?? []).OfType<IMethodSymbol>()];

    internal static bool Same(ISymbol? symbol, ISymbol? other) => symbol is not null && other is not null && DeclarationComparer.s_shared.Equals(symbol, other);

    internal static bool Among<T>(ISymbol? symbol, ImmutableArray<T> members) where T : class, ISymbol
        => symbol is not null && members.CastArray<ISymbol>().Contains(symbol, DeclarationComparer.s_shared);

    internal static IEnumerable<T> Chain<T>(T? seed, Func<T, T?> next) where T : class {
        for (T? held = seed; held is not null; held = next(held)) yield return held;
    }

    internal static IEnumerable<TNode> Reached<TNode>(IEnumerable<TNode> seeds, Func<TNode, IEnumerable<TNode>> next, IEqualityComparer<TNode>? comparer = null) {
        HashSet<TNode> seen = [with(comparer)];
        Queue<TNode> pending = new(seeds.Where(seen.Add));
        while (pending.Count > 0) {
            TNode held = pending.Dequeue();
            yield return held;
            foreach (TNode found in next(held).Where(seen.Add)) pending.Enqueue(found);
        }
    }

    internal static IEnumerable<ISymbol> Containers(ISymbol? symbol) => Chain(symbol, static held => held.ContainingSymbol);

    internal static IEnumerable<ITypeSymbol> Bases(ITypeSymbol? type) => Chain(type, static held => held.BaseType);

    internal static ISymbol Enclosing(ISymbol symbol)
        => Containers(symbol).First(static held => held is not IMethodSymbol { MethodKind: MethodKind.AnonymousFunction or MethodKind.LocalFunction });

    internal static bool Derives(ITypeSymbol? type, INamedTypeSymbol root) => Bases(type).Any(held => Same(held, root));

    internal static AttributeData? Marked(ISymbol symbol, INamedTypeSymbol? attribute)
        => symbol.GetAttributes().FirstOrDefault(data => attribute is not null && Same(data.AttributeClass, attribute));

    internal static bool InAssemblyOf(ISymbol? symbol, INamedTypeSymbol? package)
        => symbol is not null && package is not null && !IsInSource(symbol) && SymbolEqualityComparer.Default.Equals(symbol.ContainingAssembly, package.ContainingAssembly);

    internal static bool IsInSource(ISymbol symbol) => symbol.Locations.Any(static location => location.IsInSource);

    internal static bool HasFriendAssembly(CompilationStart host)
        => host.Type(typeof(InternalsVisibleToAttribute)) is var friend
        && (host.Options.AnalyzerConfigOptionsProvider.GlobalOptions.TryGetValue("build_property.TestAssemblyName", out string? named) ? named : null) is var tests
        && host.Compilation.Assembly.GetAttributes().Any(mark => Same(mark.AttributeClass, friend) && mark.ConstructorArguments is [{ Value: string name }]
            && !(AssemblyIdentity.TryParseDisplayName(name, out AssemblyIdentity? identity) && string.Equals(identity.Name, tests, StringComparison.OrdinalIgnoreCase)));

    internal static bool FixedDispatch(IMethodSymbol method)
        => method.IsSealed || method.ContainingType.IsSealed || method is { IsVirtual: false, IsOverride: false, IsAbstract: false };

    internal static bool Exposed(ISymbol symbol)
        => symbol is IPropertySymbol { ExplicitInterfaceImplementations.IsEmpty: false } or IEventSymbol { ExplicitInterfaceImplementations.IsEmpty: false }
            or IMethodSymbol { ExplicitInterfaceImplementations.IsEmpty: false }
        || Containers(symbol).TakeWhile(static held => held is not INamespaceSymbol)
            .All(static held => held.DeclaredAccessibility is Accessibility.Public or Accessibility.Protected or Accessibility.ProtectedOrInternal || held is IParameterSymbol);

    internal static bool Mentions(ITypeSymbol type, ITypeParameterSymbol held)
        => SymbolEqualityComparer.Default.Equals(type, held) || type switch {
            INamedTypeSymbol named => named.TypeArguments.Any(argument => Mentions(argument, held))
                || (named.ContainingType is { } owner && Mentions(owner, held)),
            IArrayTypeSymbol array => Mentions(array.ElementType, held),
            IPointerTypeSymbol pointer => Mentions(pointer.PointedAtType, held),
            IFunctionPointerTypeSymbol { Signature: var signature }
                => Mentions(signature.ReturnType, held) || signature.Parameters.Any(parameter => Mentions(parameter.Type, held)),
            _ => false,
        };

    internal static bool Implements(IMethodSymbol method, ISymbol member)
        => Same(method, member) || (member.ContainingType?.TypeKind is TypeKind.Interface && Contracts(method).Any(contract => Same(contract, member)));

    internal static IEnumerable<ISymbol> Contracts(ISymbol member)
        => member.ContainingType is { AllInterfaces.IsEmpty: false } owner && member.Kind is SymbolKind.Method or SymbolKind.Property or SymbolKind.Event
            ? from face in owner.AllInterfaces
              from contract in member.DeclaredAccessibility is Accessibility.Public ? face.GetMembers(member.Name) : face.GetMembers()
              where contract.Kind == member.Kind && Same(owner.FindImplementationForInterfaceMember(contract), member)
              select contract
            : [];

    internal static bool Contracted(ISymbol member) => Contracts(member).Any();

    internal static IEnumerable<ISymbol> Fulfilled(ISymbol member) => Overridden(member).SelectMany(static held => Contracts(held).Prepend(held));

    internal static bool Fulfills(IMethodSymbol method, Func<ISymbol, bool> contract) => Fulfilled(method).Any(contract);

    internal static ITypeSymbol? Typed(ISymbol? member)
        => member switch {
            IMethodSymbol method => method.ReturnType,
            IPropertySymbol property => property.Type,
            IFieldSymbol field => field.Type,
            ILocalSymbol local => local.Type,
            IParameterSymbol parameter => parameter.Type,
            _ => null,
        };

    internal static bool Backed(ISymbol member)
        => member is IFieldSymbol || member.ContainingType.GetMembers().OfType<IFieldSymbol>().Any(field => Same(field.AssociatedSymbol, member));

    internal static ISymbol Member(ISymbol symbol) => symbol is IMethodSymbol { AssociatedSymbol: { } associated } ? associated : symbol;

    internal static IEnumerable<ISymbol> Overridden(ISymbol? member)
        => Chain(member, static held => held switch {
            IMethodSymbol method => method.OverriddenMethod,
            IPropertySymbol property => property.OverriddenProperty,
            IEventSymbol notification => notification.OverriddenEvent,
            _ => null,
        });

    internal static string Label(ISymbol member)
        => member is IMethodSymbol { MethodKind: MethodKind.Constructor } ? $"new {member.ContainingType.Name}" : $"{member.ContainingType.Name}.{member.Name}";

    internal static ISymbol Declaration(ISymbol value)
        => value switch {
            IMethodSymbol { ReducedFrom: { } method } => Declaration(method),
            IMethodSymbol { AssociatedExtensionImplementation: { } implementation } => implementation.OriginalDefinition,
            IMethodSymbol { PartialDefinitionPart: { } method } => method.OriginalDefinition,
            IPropertySymbol { PartialDefinitionPart: { } property } => property.OriginalDefinition,
            IEventSymbol { PartialDefinitionPart: { } notification } => notification.OriginalDefinition,
            _ => value.OriginalDefinition,
        };
}

internal sealed class DeclarationComparer : IEqualityComparer<ISymbol> {
    internal static readonly DeclarationComparer s_shared = new();

    public bool Equals(ISymbol? x, ISymbol? y) => x is null ? y is null : y is not null && SymbolEqualityComparer.Default.Equals(Declaration(x), Declaration(y));

    public int GetHashCode(ISymbol obj) => SymbolEqualityComparer.Default.GetHashCode(Declaration(obj));
}
