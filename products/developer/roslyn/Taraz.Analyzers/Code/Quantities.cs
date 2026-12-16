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
        ImmutableArray<IMethodSymbol> unit = [.. Members(extensions, "ToUnit").Where(static method => method.Arity is 2)];
        ImmutableArray<IMethodSymbol> scalar = [.. Members(extensions, "As").Where(static method => method.Arity is 2)];
        ImmutableArray<IMethodSymbol> convert = [.. Members(converter, "ConvertToUnit").Where(static method => method is { Arity: 2, Parameters.Length: 2 })];
        IMethodSymbol? convertValue = Members(converter, "ConvertValue").SingleOrDefault(static method => method is { Arity: 2, Parameters.Length: 2 });
        IMethodSymbol? Projection(IInvocationOperation call, INamedTypeSymbol quantity, ImmutableArray<IArgumentOperation> given)
            => Among(call.TargetMethod, convert) && call.Instance is { } owner && Same(Stripped(owner).Type, converter) ? convertValue
                : Among(call.TargetMethod, unit) && scalar.FirstOrDefault(method => method.Parameters.Length == call.TargetMethod.Parameters.Length) is { } extension
                    ? Members(quantity, extension.Name).FirstOrDefault(method => !method.IsStatic && method.Parameters.Length == given.Length
                        && method.Parameters.Zip(given, static (parameter, argument) => SymbolEqualityComparer.Default.Equals(parameter.Type, argument.Value.Type)).All(static held => held))
                        ?? extension
                : null;
        return [
            new Rule.Call([.. unit, .. convert], (found, analysis) => {
                if (found is IInvocationOperation {
                        Parent: IPropertyReferenceOperation { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } builtIn } read } reference, SemanticModel: { } model,
                    } call
                    && value is not null
                    && Shipped(builtIn, value.ContainingType)
                    && SymbolEqualityComparer.Default.Equals(read.Type, value.Type)
                    && Same(read, builtIn.FindImplementationForInterfaceMember(value))
                    && Receiver(call) is { } receiver
                    && call.Arguments.Where(argument => argument.Value != receiver && argument.ArgumentKind is ArgumentKind.Explicit).ToImmutableArray() is var given
                    && Projection(call, builtIn, given) is { } member
                    && !Quoted(reference, host))
                    analysis.ReportDiagnostic(Descriptors.s_quantityProjection.With(
                        reference.Syntax.GetLocation(), model, Projected(reference, receiver, member, given), analysis.CancellationToken, member.Name));
            }),
        ];
    }

    private static ImmutableArray<Edit> Projected(IOperation reference, IOperation receiver, IMethodSymbol member, ImmutableArray<IArgumentOperation> given)
        => given switch {
            [var only] => [Edits.Replace(reference.Syntax, $"{receiver}.{member}({only})")],
            [var first, var second] => [Edits.Replace(reference.Syntax, $"{receiver}.{member}({first}, {second})")],
            _ => [],
        };
}
