using System.Collections.Immutable;
using System.Reflection.Metadata;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Reflection;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class MissingAccessorTargetRule() : CompilationStartAnalyzer(Descriptors.MissingAccessorTarget) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        if (host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorAttribute") is not { } accessorAttribute) return [];

        INamedTypeSymbol? accessorType = host.Type("T:System.Runtime.CompilerServices.UnsafeAccessorTypeAttribute");

        ISymbol? nameOption = host.Members("P:System.Runtime.CompilerServices.UnsafeAccessorAttribute.Name").FirstOrDefault();
        INamedTypeSymbol? referenceAssembly = host.AllMetadata.GetTypeByMetadataName(typeof(ReferenceAssemblyAttribute).FullName);
        ImmutableArray<(object? Value, string Description, bool IsStatic, bool IsField, string? MemberName)> kinds = [
            .. from row in new (string Field, string Description, bool IsStatic, bool IsField, string? MemberName)[] {
                   ("Constructor", "constructor", false, false, WellKnownMemberNames.InstanceConstructorName),
                   ("Method", "instance method", false, false, null), ("StaticMethod", "static method", true, false, null),
                   ("Field", "instance field", false, true, null), ("StaticField", "static field", true, true, null),
               }
               from field in host.Members($"F:System.Runtime.CompilerServices.UnsafeAccessorKind.{row.Field}").OfType<IFieldSymbol>()
               select (field.ConstantValue, row.Description, row.IsStatic, row.IsField, row.MemberName),
        ];

        ITypeSymbol? SignatureType(IMethodSymbol accessor, ITypeSymbol declared, ImmutableArray<AttributeData> attributes)
            => attributes.FirstOrDefault(attribute => IsSame(attribute.AttributeClass, accessorType))?.ConstructorArguments is [{ Value: string text }]
                ? TypeName.TryParse(text, out TypeName? name) ? host.Resolve(name, accessor) : null
                : declared;

        bool OmitsPrivateMembers(INamedTypeSymbol type) => !IsInSource(type) && FindAttribute(type.ContainingAssembly, referenceAssembly) is not null;

        return [
            new AnalyzerAction.Symbol([SymbolKind.Method], (symbol, _)
                => symbol is IMethodSymbol { IsExtern: true } accessor && FindAttribute(accessor, accessorAttribute) is { ConstructorArguments: [{ Value: var value }] } attribute
                    && kinds.FirstOrDefault(row => Equals(row.Value, value)) is { Description: { } description } kind
                    && SignatureType(accessor, accessor.ReturnType, accessor.GetReturnTypeAttributes()) is var result
                    && accessor.Parameters.Select(parameter => (parameter.RefKind, Type: SignatureType(accessor, parameter.Type, parameter.GetAttributes()))).ToImmutableArray() is var parameters
                    && host.WithPrivateMembers(kind.MemberName is null ? parameters.FirstOrDefault().Type : result) is { } type
                    && !OmitsPrivateMembers(type) && (attribute.Option(nameOption).Value as string ?? accessor.Name) is var name
                    && !type.GetMembers(kind.MemberName ?? name)
                        .Any(member => member.IsStatic == kind.IsStatic && (member is IMethodSymbol) != kind.IsField && Matches(member, accessor, parameters, result))
                        ? [
                            Diagnostic.Create(
                                Descriptors.MissingAccessorTarget, accessor.Locations[0], accessor.Name, description, kind.MemberName is null ? name : type.Name,
                                type.ToDisplayString(s_displayFormat), $"{type.ContainingAssembly.Identity.Name} {type.ContainingAssembly.Identity.Version}"),
                        ]
                        : []),
        ];
    }

    private static bool Matches(ISymbol member, IMethodSymbol accessor, ImmutableArray<(RefKind RefKind, ITypeSymbol? Type)> parameters, ITypeSymbol? result) {
        static bool Same(ITypeSymbol declared, ITypeSymbol? requested)
            => (declared, requested) switch {
                (_, null or { TypeKind: TypeKind.Error }) => true,
                _ when SymbolEqualityComparer.Default.Equals(declared, requested) => true,
                (IArrayTypeSymbol left, IArrayTypeSymbol right) => left.Rank == right.Rank && left.IsSZArray == right.IsSZArray && Same(left.ElementType, right.ElementType),
                (IPointerTypeSymbol left, IPointerTypeSymbol right) => Same(left.PointedAtType, right.PointedAtType),
                (INamedTypeSymbol left, INamedTypeSymbol right)
                    => left.ContainingAssembly?.Identity.Equals(right.ContainingAssembly?.Identity) is true
                    && string.Equals(left.MetadataName, right.MetadataName, StringComparison.Ordinal)
                    && (left.ContainingType, right.ContainingType) switch {
                        (null, null) => ContainingSymbols(left.ContainingNamespace).OfType<INamespaceSymbol>().Select(static member => member.Name)
                            .SequenceEqual(ContainingSymbols(right.ContainingNamespace).OfType<INamespaceSymbol>().Select(static member => member.Name), StringComparer.Ordinal),
                        ( { } enclosing, { } other) => Same(enclosing, other),
                        _ => false,
                    }
                    && left.TypeArguments.Length == right.TypeArguments.Length && left.TypeArguments.Zip(right.TypeArguments, Same).All(static same => same),
                (IDynamicTypeSymbol, { SpecialType: SpecialType.System_Object }) or ( { SpecialType: SpecialType.System_Object }, IDynamicTypeSymbol) => true,
                _ => false,
            };

        static bool Inputs(IMethodSymbol method, ImmutableArray<(RefKind RefKind, ITypeSymbol? Type)> inputs)
            => method.Parameters.Length == inputs.Length && method.Parameters.Zip(inputs, static (declared, supplied)
                => (declared.RefKind is RefKind.None) == (supplied.RefKind is RefKind.None) && Same(declared.Type, supplied.Type)).All(static same => same);

        return member switch {
            IMethodSymbol { MethodKind: MethodKind.Constructor } constructor => accessor.RefKind is RefKind.None && accessor.Arity is 0 && Inputs(constructor, parameters),
            { IsStatic: false, ContainingType.IsValueType: true } when parameters is [{ RefKind: RefKind.None }, ..] => false,
            IMethodSymbol method => method.Arity == accessor.Arity && method.IsVararg == accessor.IsVararg && (method.RefKind is RefKind.None) == (accessor.RefKind is RefKind.None)
                && (method.IsGenericMethod ? method.Construct(accessor.TypeArguments, typeArgumentNullableAnnotations: default) : method) is var bound
                && Inputs(bound, parameters.RemoveAt(0)) && Same(bound.ReturnType, result),
            IFieldSymbol or IEventSymbol { AddMethod.IsImplicitlyDeclared: true } => parameters.Length is 1 && accessor.RefKind is not RefKind.None
                && Same(member is IFieldSymbol field ? field.Type : ((IEventSymbol)member).Type, result),
            _ => false,
        };
    }
}
