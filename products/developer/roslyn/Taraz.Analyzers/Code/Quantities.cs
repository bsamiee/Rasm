using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class QuantityProjectionRule() : RuleSource(Descriptors.s_quantityProjection) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        INamedTypeSymbol? converter = host.Type("T:UnitsNet.UnitConverter");
        INamedTypeSymbol? extensions = host.Type("T:UnitsNet.QuantityExtensions");
        IPropertySymbol? value = host.Members("P:UnitsNet.IQuantity.Value").OfType<IPropertySymbol>().FirstOrDefault();
        ImmutableDictionary<ISymbol, IMethodSymbol> projections = (
            from pair in new[] {
                (Owner: extensions, Convert: "ToUnit", Read: "As"),
                (Owner: converter, Convert: "ConvertToUnit", Read: "ConvertValue"),
            }
            from convert in Members(pair.Owner, pair.Convert)
            where convert.IsGenericMethod && convert.ReturnType is ITypeParameterSymbol { Ordinal: 0 }
            from read in Members(pair.Owner, pair.Read)
            where read.IsStatic == convert.IsStatic && read.Arity == convert.Arity && read.Parameters.Length == convert.Parameters.Length
                && SymbolEqualityComparer.Default.Equals(read.ReturnType, value?.Type)
                && read.Construct([.. convert.TypeArguments]).Parameters.Zip(convert.Parameters, static (left, right)
                    => left.RefKind == right.RefKind && SymbolEqualityComparer.Default.Equals(left.Type, right.Type)).All(static matches => matches)
            select (Convert: (ISymbol)convert, Read: read))
            .ToImmutableDictionary(static row => row.Convert, static row => row.Read, SymbolEqualityComparer.Default);
        return [new Rule.Call([.. projections.Keys], (found, analysis) => {
            if (found is IInvocationOperation {
                Parent: IPropertyReferenceOperation { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } quantity } property } reference, SemanticModel: { } model,
            } call
                && value is not null && Shipped(quantity, value.ContainingType) && Same(property, quantity.FindImplementationForInterfaceMember(value))
                && projections.TryGetValue(Declaration(call.TargetMethod), out IMethodSymbol? projection)
                && Receiver(call) is { } receiver && (call.Instance is null || Same(Stripped(receiver).Type, converter))
                && !Quoted(reference, host)) {
                ImmutableArray<IArgumentOperation> given = [.. call.Arguments.Where(argument => argument.Value != receiver && argument.ArgumentKind is ArgumentKind.Explicit)];
                IMethodSymbol member = Members(quantity, projection.Name).FirstOrDefault(method => !method.IsStatic && method.Parameters.Length == given.Length
                    && SymbolEqualityComparer.Default.Equals(method.ReturnType, value.Type)
                    && given.All(argument => argument.Parameter is { Ordinal: > 0 and var ordinal } && ordinal <= method.Parameters.Length
                        && SymbolEqualityComparer.Default.Equals(method.Parameters[ordinal - 1].Type, argument.Value.Type))) ?? projection;
                analysis.ReportDiagnostic(Descriptors.s_quantityProjection.With(
                    reference.Syntax.GetLocation(), model, [Edits.Replace(reference.Syntax, $"{receiver}.{member}({given:,})")], analysis.CancellationToken, member.Name));
            }
        })];
    }
}
