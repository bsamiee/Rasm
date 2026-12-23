using System.Collections.Immutable;
using System.Globalization;
using System.Reflection.Metadata;
using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MetadataNames {
    extension(CompilationStart host) {
        internal INamedTypeSymbol? Type(Type type) => host.Resolve(type) as INamedTypeSymbol;

        private ITypeSymbol? Resolve(Type type)
            => type switch {
                { IsArray: true } when type.GetElementType() is { } elementType && host.Resolve(elementType) is { } element
                    && (type.GetArrayRank() > 1 || type == elementType.MakeArrayType()) => host.Compilation.CreateArrayTypeSymbol(element, type.GetArrayRank()),
                { IsPointer: true } when type.GetElementType() is { } elementType && host.Resolve(elementType) is { } element
                    => host.Compilation.CreatePointerTypeSymbol(element),
                { IsByRef: true } when type.GetElementType() is { } element => host.Resolve(element),
                { IsConstructedGenericType: true } when host.Resolve(type.GetGenericTypeDefinition()) is INamedTypeSymbol definition
                    => Construct(definition, [.. type.GetGenericArguments().Select(argument => host.Resolve(argument))]),
                { IsArray: false, IsPointer: false, IsByRef: false, IsConstructedGenericType: false, FullName: { } name }
                    => host.Type($"T:{name.Replace('+', '.')}"),
                _ => null,
            };

        internal ITypeSymbol? Resolve(TypeName name, IMethodSymbol context)
            => name switch {
                { IsSimple: true, AssemblyName: null, FullName: ['!', '!', .. var index] } => Parameter(context.TypeArguments, index),
                { IsSimple: true, AssemblyName: null, FullName: ['!', .. var index] } => Parameter(TypeArguments(context.ContainingType), index),
                { IsConstructedGenericType: true } when host.Definition(name.GetGenericTypeDefinition(), name.AssemblyName) is { } definition
                    => Construct(definition, [.. name.GetGenericArguments().Select(argument => host.Resolve(argument, context))]),
                { IsSimple: true } => host.Definition(name, name.AssemblyName),
                { IsArray: true } when (name.IsSZArray || name.GetArrayRank() > 1) && host.Resolve(name.GetElementType(), context) is { } element
                    => host.Compilation.CreateArrayTypeSymbol(element, name.GetArrayRank()),
                { IsPointer: true } when host.Resolve(name.GetElementType(), context) is { } element => host.Compilation.CreatePointerTypeSymbol(element),
                { IsByRef: true } => host.Resolve(name.GetElementType(), context),
                _ => null,
            };

        private INamedTypeSymbol? Definition(TypeName name, AssemblyNameInfo? assembly) {
            string metadataName = TypeName.Unescape(name.FullName);
            IEnumerable<INamedTypeSymbol> InReferences()
                => from candidate in host.AllMetadata.SourceModule.ReferencedAssemblySymbols.Prepend(host.Compilation.Assembly)
                   where assembly is null || host.Compilation.Options.AssemblyIdentityComparer.ReferenceMatchesDefinition(assembly.FullName, candidate.Identity)
                   let resolved = FindInAssembly(name, candidate)
                   where resolved is { TypeKind: not TypeKind.Error }
                   select resolved;

            return assembly is null ? host.Compilation.GetTypeByMetadataName(metadataName) ?? Unique(InReferences()) : Unique(InReferences());
        }

        internal INamedTypeSymbol? WithPrivateMembers(ITypeSymbol? type)
            => type switch {
                INamedTypeSymbol { TypeKind: not TypeKind.Error } named when IsInSource(named) || ReferenceEquals(host.AllMetadata, host.Compilation) => named,
                INamedTypeSymbol { TypeKind: not TypeKind.Error } named when Unique(
                    from assembly in host.AllMetadata.SourceModule.ReferencedAssemblySymbols
                    where assembly.Identity.Equals(named.ContainingAssembly.Identity)
                    let resolved = assembly.GetTypeByMetadataName(ClrName(named))
                    where resolved is not null
                    select resolved) is { } definition
                    => named switch {
                        { IsUnboundGenericType: true } => definition.ConstructUnboundGenericType(),
                        { IsDefinition: true } => definition,
                        _ => Construct(definition, [.. TypeArguments(named)]),
                    },
                _ => null,
            };
    }

    private static INamedTypeSymbol? FindInAssembly(TypeName name, IAssemblySymbol assembly)
        => assembly.GetTypeByMetadataName(TypeName.Unescape(name.FullName)) ?? (name.IsNested
            ? FindInAssembly(name.DeclaringType, assembly) is { TypeKind: not TypeKind.Error } outer
                ? Unique(outer.GetTypeMembers().Where(type => string.Equals(type.MetadataName, TypeName.Unescape(name.Name), StringComparison.Ordinal)))
                : null
            : assembly.ResolveForwardedType(TypeName.Unescape(name.FullName)));

    private static string ClrName(INamedTypeSymbol type)
        => string.Join(".", ContainingSymbols(type.ContainingNamespace).OfType<INamespaceSymbol>().Where(static space => !space.IsGlobalNamespace)
            .Reverse().Select(static space => space.MetadataName)
            .Append(string.Join("+", Iterate(type, static nested => nested.ContainingType).Reverse().Select(static nested => nested.MetadataName))));

    private static INamedTypeSymbol? Unique(IEnumerable<INamedTypeSymbol> types)
        => types.Distinct<INamedTypeSymbol>(SymbolEqualityComparer.Default).Take(2).ToImmutableArray() is [var type] ? type : null;

    private static IEnumerable<ITypeSymbol> TypeArguments(INamedTypeSymbol? owner)
        => Iterate(owner, static type => type.ContainingType).Reverse().SelectMany(static type => type.TypeArguments);

    private static ITypeSymbol? Parameter(IEnumerable<ITypeSymbol> parameters, string index)
        => int.TryParse(index, NumberStyles.None, CultureInfo.InvariantCulture, out int ordinal) ? parameters.ElementAtOrDefault(ordinal) : null;

    internal static ITypeSymbol Substitute(Compilation compilation, ITypeSymbol type, Func<ITypeParameterSymbol, ITypeSymbol?> arguments) {
        ITypeSymbol Apply(ITypeSymbol symbol) => Substitute(compilation, symbol, arguments);
        return type switch {
            ITypeParameterSymbol { NullableAnnotation: NullableAnnotation.Annotated } parameter when arguments(parameter) is { } supplied
                => supplied.WithNullableAnnotation(NullableAnnotation.Annotated),
            ITypeParameterSymbol parameter => arguments(parameter) ?? parameter,
            INamedTypeSymbol { IsTupleType: true } tuple when tuple.TupleElements.Select(element => Apply(element.Type)).ToImmutableArray() is var elements
                && !elements.SequenceEqual<ITypeSymbol>(tuple.TupleElements.Select(static element => element.Type), SymbolEqualityComparer.IncludeNullability)
                => compilation.CreateTupleTypeSymbol(elements, [.. tuple.TupleElements.Select(static element => element.IsExplicitlyNamedTupleElement ? element.Name : null)],
                    elementNullableAnnotations: [.. elements.Select(static element => element.NullableAnnotation)]),
            INamedTypeSymbol { IsTupleType: false, IsGenericType: true, IsUnboundGenericType: false } named
                => Construct(named.OriginalDefinition, [.. TypeArguments(named).Select(Apply)])?.WithNullableAnnotation(named.NullableAnnotation) ?? named,
            IArrayTypeSymbol array when (array.IsSZArray || array.Rank > 1) && Apply(array.ElementType) is { } element
                && !SymbolEqualityComparer.IncludeNullability.Equals(element, array.ElementType)
                => compilation.CreateArrayTypeSymbol(element, array.Rank, element.NullableAnnotation).WithNullableAnnotation(array.NullableAnnotation),
            IPointerTypeSymbol pointer when Apply(pointer.PointedAtType) is { } element && !SymbolEqualityComparer.Default.Equals(element, pointer.PointedAtType)
                => compilation.CreatePointerTypeSymbol(element),
            IFunctionPointerTypeSymbol { Signature: var signature } => compilation.CreateFunctionPointerTypeSymbol(
                Apply(signature.ReturnType), signature.RefKind, [.. signature.Parameters.Select(parameter => Apply(parameter.Type))],
                [.. signature.Parameters.Select(static parameter => parameter.RefKind)], signature.CallingConvention, signature.UnmanagedCallingConventionTypes),
            _ => type,
        };
    }

    private static INamedTypeSymbol? Construct(INamedTypeSymbol definition, ImmutableArray<ITypeSymbol?> arguments)
        => (arguments.Length >= definition.Arity ? definition.ContainingType switch {
            { } owner => Construct(owner, arguments[..^definition.Arity])?.GetTypeMembers(definition.Name, definition.Arity)
                .FirstOrDefault(nested => SymbolEqualityComparer.Default.Equals(nested.OriginalDefinition, definition)),
            _ when arguments.Length == definition.Arity => definition,
            _ => null,
        } : null) switch {
            { Arity: 0 } type => type,
            { Arity: var arity } type when arguments[^arity..].OfType<ITypeSymbol>().ToImmutableArray() is var supplied && supplied.Length == arity
                => type.Construct(supplied, [.. supplied.Select(static argument => argument.NullableAnnotation)]),
            _ => null,
        };
}
