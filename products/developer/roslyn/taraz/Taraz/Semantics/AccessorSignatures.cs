using System.Collections.Immutable;
using System.Reflection.Metadata;
using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class AccessorSignatures(CompilationStart host, bool exact) {
    private readonly ISymbol? _name = host.Member("P:System.Runtime.CompilerServices.UnsafeAccessorAttribute.Name");

    internal INamedTypeSymbol? TypeAttribute { get; } = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");

    internal string Name(IMethodSymbol method, AttributeData attribute) => attribute.Option(_name).Value as string ?? method.Name;

    internal ITypeSymbol? TypeOf(IMethodSymbol method, IParameterSymbol? parameter = null)
        => (parameter?.GetAttributes() ?? method.GetReturnTypeAttributes()).FirstOrDefault(attribute => IsSame(attribute.AttributeClass, TypeAttribute)) switch {
            null => parameter?.Type ?? method.ReturnType,
            { ConstructorArguments: [{ Value: string text }] } when TypeName.TryParse(text, out TypeName? name) => host.Resolve(name, method),
            _ => null,
        };

    internal ImmutableArray<(RefKind RefKind, ITypeSymbol? Type)> Parameters(IMethodSymbol method)
        => [.. method.Parameters.Select(parameter => (parameter.RefKind, TypeOf(method, parameter)))];

    internal bool Matches(ISymbol member, IMethodSymbol accessor, ImmutableArray<(RefKind RefKind, ITypeSymbol? Type)> parameters, ITypeSymbol? result) {
        bool Inputs(IMethodSymbol method, int offset)
            => method.Parameters.Length + offset == parameters.Length && method.Parameters.All(declared => parameters[declared.Ordinal + offset] is var supplied
                && SameRef(declared.RefKind, supplied.RefKind) && SameType(declared.Type, supplied.Type));

        return member switch {
            IMethodSymbol { MethodKind: MethodKind.Constructor } constructor => accessor.RefKind is RefKind.None && accessor.Arity is 0 && Inputs(constructor, 0),
            { IsStatic: false, ContainingType.IsValueType: true } when parameters is [{ RefKind: RefKind.None }, ..] => false,
            IMethodSymbol method => method.Arity == accessor.Arity && method.IsVararg == accessor.IsVararg && SameRef(method.RefKind, accessor.RefKind)
                && (method.IsGenericMethod ? method.Construct(accessor.TypeArguments, typeArgumentNullableAnnotations: default) : method) is var bound
                && Inputs(bound, 1) && SameType(bound.ReturnType, result),
            IFieldSymbol or IEventSymbol { AddMethod.IsImplicitlyDeclared: true } => parameters.Length is 1 && accessor.RefKind is not RefKind.None
                && SameType(member is IFieldSymbol field ? field.Type : ((IEventSymbol)member).Type, result),
            _ => false,
        };
    }

    private bool SameRef(RefKind declared, RefKind supplied) => exact ? declared == supplied : (declared is RefKind.None) == (supplied is RefKind.None);

    internal bool SameType(ITypeSymbol declared, ITypeSymbol? requested)
        => (declared, requested) switch {
            ( { TypeKind: TypeKind.Error }, _) or (_, null or { TypeKind: TypeKind.Error }) => !exact,
            (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank && left.IsSZArray == right.IsSZArray && SameType(left.ElementType, right.ElementType),
            (IPointerTypeSymbol left, IPointerTypeSymbol right) => SameType(left.PointedAtType, right.PointedAtType),
            (IFunctionPointerTypeSymbol { Signature: var left }, IFunctionPointerTypeSymbol { Signature: var right })
                => left.CallingConvention == right.CallingConvention && SameRef(left.RefKind, right.RefKind) && SameType(left.ReturnType, right.ReturnType)
                && left.UnmanagedCallingConventionTypes.SequenceEqual(right.UnmanagedCallingConventionTypes, SameType)
                && left.Parameters.SequenceEqual(right.Parameters, (a, b) => SameRef(a.RefKind, b.RefKind) && SameType(a.Type, b.Type)),
            (IDynamicTypeSymbol, { SpecialType: SpecialType.System_Object }) or ( { SpecialType: SpecialType.System_Object }, IDynamicTypeSymbol) => true,
            (INamedTypeSymbol left, INamedTypeSymbol right)
                => string.Equals(left.MetadataName, right.MetadataName, StringComparison.Ordinal) && (left.ContainingType, right.ContainingType) switch {
                    (null, null) => IsSame(left, right) || (left.ContainingAssembly.Identity.Equals(right.ContainingAssembly.Identity)
                        && SameNamespace(left.ContainingNamespace, right.ContainingNamespace)),
                    ( { } owner, { } other) => SameType(owner, other),
                    _ => false,
                }
                && left.TypeArguments.SequenceEqual(right.TypeArguments, SameType),
            _ => SymbolEqualityComparer.Default.Equals(declared, requested),
        };

    private static bool SameNamespace(INamespaceSymbol left, INamespaceSymbol right)
        => left.IsGlobalNamespace || right.IsGlobalNamespace ? left.IsGlobalNamespace == right.IsGlobalNamespace
            : string.Equals(left.MetadataName, right.MetadataName, StringComparison.Ordinal) && SameNamespace(left.ContainingNamespace, right.ContainingNamespace);
}
