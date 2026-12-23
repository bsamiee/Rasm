using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.Projections;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

public sealed partial class IntermediateValueRule {
    private static AnalyzerAction.MemberReference? Spectra(CompilationStart host) {
        if (host.Type("T:MathNet.Numerics.LinearAlgebra.Matrix`1") is not { } package) return null;

        ImmutableArray<ISymbol> spectrum = host.Members(
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.S",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.Rank",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.L2Norm",
            "P:MathNet.Numerics.LinearAlgebra.Factorization.Svd`1.ConditionNumber");
        return PartialReads(host, host.Members("M:MathNet.Numerics.LinearAlgebra.Matrix`1.Svd(System.Boolean)"), (operation, _)
            => operation is IInvocationOperation {
                Arguments: [{ Parameter: { } choice, Value: { ConstantValue: { HasValue: true, Value: true } } vectors } argument],
            } call
                && InAssemblyOf(call.TargetMethod, package)
                && Usages(call) is { IsEmpty: false } reads
                && reads.All(read => AccessedProperty(read) is { } part && OverriddenMembersAndSelf(part.Property).Any(member => IsOneOf(member, spectrum)))
                    ? (NameLocation(call), call.TargetMethod.Name, $"pass `{choice.Name}: false`",
                        argument.ArgumentKind is ArgumentKind.Explicit ? [Edits.Replace(vectors.Syntax, $"false")]
                            : call.Syntax is InvocationExpressionSyntax invocation ? [Edits.Replace(invocation.ArgumentList, $"({choice}: false)")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Derivatives(CompilationStart host) {
        if (host.Type("T:HyperJet.DDScalar") is not { } package) return null;

        ImmutableDictionary<ISymbol, (int Size, IMethodSymbol Direct)> extracts = (
            from type in package.ContainingNamespace.GetTypeMembers()
            where InAssemblyOf(type, package) && type.IsValueType && type.TypeParameters.Length is 1
            from size in type.GetMembers("Size").OfType<IFieldSymbol>().Where(static field => field.IsConst).Select(static field => field.ConstantValue).OfType<int>()
            where size > 0
            let scalar = type.TypeParameters[0]
            from form in new[] { (Extract: "GetGradient", Read: "G", Rank: 1), (Extract: "GetHessian", Read: "H", Rank: 2) }
            from read in GetMethods(type, form.Read)
            where read.IsReadOnly && IsSame(read.ReturnType, scalar) && read.Parameters.Length == form.Rank
                && read.Parameters.All(static parameter => parameter.Type.SpecialType is SpecialType.System_Int32 && parameter.RefKind is RefKind.None)
            from extract in GetMethods(type, form.Extract)
            where extract.IsReadOnly && extract.Parameters.IsEmpty && extract.ReturnType is IArrayTypeSymbol { Rank: var rank, ElementType: var component }
                && rank == form.Rank && IsSame(component, scalar)
            select (Extract: (ISymbol)extract, Site: (Size: size, Direct: read)))
            .ToImmutableDictionary(static row => row.Extract, static row => row.Site, SymbolEqualityComparer.Default);
        return PartialReads(host, [.. extracts.Keys], (operation, _)
            => operation is IInvocationOperation { Instance: { } scalar } call
                && Usages(call) is [{ Parent: IArrayElementReferenceOperation element } read] && element.ArrayReference == read
                && extracts.TryGetValue(OriginalDeclaration(call.TargetMethod), out (int Size, IMethodSymbol Direct) extract)
                && element.Indices.Length == extract.Direct.Parameters.Length
                && element.Indices.All(index => index.ConstantValue is { HasValue: true, Value: int position } && position >= 0 && position < extract.Size)
                && !IsWrite(element)
                && Iterate(element.Syntax.Parent, static parent => parent is ParenthesizedExpressionSyntax ? parent.Parent : null).LastOrDefault() is not RefExpressionSyntax
                && ExplicitParent(element) is not (IAddressOfOperation or IArgumentOperation { Parameter.RefKind: not RefKind.None })
                    ? (read == call ? element.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the coefficient with `{extract.Direct.Name}`",
                        read == call ? [Edits.Replace(element.Syntax, $"{scalar}.{extract.Direct}({element.Indices:,})")] : [])
                    : null);
    }

    private static AnalyzerAction.MemberReference? Quantities(CompilationStart host) {
        if (host.Members("P:UnitsNet.IQuantity.Value").OfType<IPropertySymbol>().FirstOrDefault() is not { } value) return null;

        ImmutableDictionary<ISymbol, IMethodSymbol> projections = (
            from pair in new[] {
                (Owner: host.Type("T:UnitsNet.QuantityExtensions"), Convert: "ToUnit", Read: "As"),
                (Owner: host.Type("T:UnitsNet.UnitConverter"), Convert: "ConvertToUnit", Read: "ConvertValue"),
            }
            from convert in GetMethods(pair.Owner, pair.Convert)
            where convert.ReturnType is ITypeParameterSymbol { Ordinal: 0, DeclaringMethod: not null } && InAssemblyOf(convert, value.ContainingType)
            from read in convert.Alternatives(pair.Read)
            where SymbolEqualityComparer.Default.Equals(read.ReturnType, value.Type) && read.HasParameters(convert.Parameters)
            select (Convert: (ISymbol)convert, Read: read.ConstructedFrom))
            .ToImmutableDictionary(static row => row.Convert, static row => row.Read, SymbolEqualityComparer.Default);
        bool IsScalar(IOperation read)
            => AccessedProperty(read) is { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } quantity } property }
            && InAssemblyOf(quantity, value.ContainingType) && IsSame(quantity.FindImplementationForInterfaceMember(value), property);

        return PartialReads(host, [.. projections.Keys], (operation, _)
            => operation is IInvocationOperation call
                && (call.Instance is null || IsSame(SkipConversions(call.Instance).Type, call.TargetMethod.ContainingType))
                && projections.TryGetValue(OriginalDeclaration(call.TargetMethod), out IMethodSymbol? projection)
                && Usages(call) is [var first, ..] reads && reads.All(IsScalar) && AccessedProperty(first) is { } part
                    ? (first == call ? part.Syntax.GetLocation() : NameLocation(call), call.TargetMethod.Name, $"read the number with `{projection.Name}`",
                        first == call ? [Edits.Replace(part.Syntax, $"{call}"), .. DeclaredOperations.Retarget(call, projection)] : [])
                    : null);
    }
}
