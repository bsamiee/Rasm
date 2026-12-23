using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Declarations;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ValueFactoryOverloadRule() : CompilationStartAnalyzer(Descriptors.ValueFactoryOverload) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token)
        => [
            new AnalyzerAction.Symbol([SymbolKind.Method], static (symbol, _)
                => symbol is IMethodSymbol { Parameters.Length: >= 2, IsImplicitlyDeclared: false } method && IsCandidate(method)
                    ? (from other in method.Alternatives()
                       where other.MethodKind == method.MethodKind && other.Parameters.Length == method.Parameters.Length && method.HasSameResult(other)
                           && IsCandidate(other.ConstructedFrom) && method.TypeParameters.Zip(other.TypeParameters, SameConstraints).All(static same => same)
                       from value in method.Parameters
                       where value is { RefKind: RefKind.None or RefKind.In, Type: ITypeParameterSymbol } && TakesDelegateOver(method, value)
                           && method.Parameters.Zip(other.Parameters, (left, right) => Matches(left, right, value.Ordinal)).All(static same => same)
                       select Diagnostic.Create(Descriptors.ValueFactoryOverload, method.Locations[0], [other.Locations[0]], DisplayName(method), value.Name, other.Parameters[value.Ordinal].Name))
                        .Take(1)
                    : []),
        ];

    private static bool IsCandidate(IMethodSymbol method)
        => !method.IsOverride && method.ExplicitInterfaceImplementations.IsEmpty && !ImplementsInterfaceMember(method);

    private static bool SameConstraints(ITypeParameterSymbol left, ITypeParameterSymbol right)
        => Constraints(left) == Constraints(right) && left.ConstraintTypes.Length == right.ConstraintTypes.Length
        && left.ConstraintTypes.All(constraint => right.ConstraintTypes.Any(candidate => SameConstraint(constraint, candidate)));

    private static (bool Constructor, bool Value, bool Reference, NullableAnnotation Nullable, bool NotNull, bool Unmanaged, bool RefLike) Constraints(ITypeParameterSymbol type)
        => (type.HasConstructorConstraint, type.HasValueTypeConstraint, type.HasReferenceTypeConstraint, type.ReferenceTypeConstraintNullableAnnotation,
            type.HasNotNullConstraint, type.HasUnmanagedTypeConstraint, type.AllowsRefLikeType);

    private static bool SameConstraint(ITypeSymbol? left, ITypeSymbol? right)
        => SymbolEqualityComparer.IncludeNullability.Equals(left, right) || (left?.NullableAnnotation == right?.NullableAnnotation && (left, right) switch {
            (ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } first, ITypeParameterSymbol { TypeParameterKind: TypeParameterKind.Method } second)
                => first.Ordinal == second.Ordinal,
            (INamedTypeSymbol first, INamedTypeSymbol second) => IsSame(first, second) && first.TypeArguments.Zip(second.TypeArguments, SameConstraint).All(static same => same)
                && SameConstraint(first.ContainingType, second.ContainingType),
            (IArrayTypeSymbol first, IArrayTypeSymbol second) => first.Rank == second.Rank && SameConstraint(first.ElementType, second.ElementType),
            _ => false,
        });

    private static bool Matches(IParameterSymbol input, IParameterSymbol candidate, int ordinal)
        => input.RefKind == candidate.RefKind && input.ScopedKind == candidate.ScopedKind && input.IsOptional == candidate.IsOptional
        && input.IsParams == candidate.IsParams && input.HasExplicitDefaultValue == candidate.HasExplicitDefaultValue
        && (!input.HasExplicitDefaultValue || Equals(input.ExplicitDefaultValue, candidate.ExplicitDefaultValue))
        && (input.Ordinal == ordinal
            ? candidate.Type is INamedTypeSymbol { DelegateInvokeMethod: { Parameters.IsEmpty: true, RefKind: RefKind.None } invoke } && input.NullableAnnotation == invoke.ReturnNullableAnnotation
                && SymbolEqualityComparer.IncludeNullability.Equals(input.Type, invoke.ReturnType)
            : input.NullableAnnotation == candidate.NullableAnnotation && SymbolEqualityComparer.IncludeNullability.Equals(input.Type, candidate.Type));

    private static bool TakesDelegateOver(IMethodSymbol method, IParameterSymbol input)
        => input.Type is ITypeParameterSymbol type && method.Parameters.Any(parameter => parameter.Type is INamedTypeSymbol { DelegateInvokeMethod: { } invoke }
            && (ContainsTypeParameter(invoke.ReturnType, type) || invoke.Parameters.Any(argument => ContainsTypeParameter(argument.Type, type))));
}
