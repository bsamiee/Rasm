using System.Collections.Immutable;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class QuantityProjectionRule() : RuleSource(Descriptors.s_quantityProjection) {
    internal override IEnumerable<Rule> Rules(Compilation compilation, AnalyzerOptions options) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? quantity = types.GetOrCreateTypeByMetadataName("UnitsNet.IQuantity");
        INamedTypeSymbol? converter = types.GetOrCreateTypeByMetadataName("UnitsNet.UnitConverter");
        INamedTypeSymbol? extensions = types.GetOrCreateTypeByMetadataName("UnitsNet.QuantityExtensions");
        IPropertySymbol? value = quantity?.GetMembers("Value").OfType<IPropertySymbol>().SingleOrDefault();
        ImmutableArray<IMethodSymbol> unit = [.. Members(extensions, "ToUnit").Where(static method => method.Arity is 2)];
        ImmutableArray<IMethodSymbol> scalar = [.. Members(extensions, "As").Where(static method => method.Arity is 2)];
        IMethodSymbol? convert = Members(converter, "ConvertToUnit").SingleOrDefault(static method => method is { Arity: 2, Parameters.Length: 2 });
        IMethodSymbol? convertValue = Members(converter, "ConvertValue").SingleOrDefault(static method => method is { Arity: 2, Parameters.Length: 2 });
        return !Shipped(value, "UnitsNet")
            ? []
            : [new Rule.Members<IInvocationOperation>([.. unit, .. convert is null ? [] : new[] { convert }], (call, _) =>
                call.Parent is IPropertyReferenceOperation { Property: { ContainingType: { IsReadOnly: true, IsValueType: true } builtIn } read } reference
                && Same(builtIn.ContainingAssembly, value!.ContainingAssembly)
                && Same(read.Type, value.Type)
                && Projection(call) is { } member && Receiver(call) is { } receiver
                && Same(read, builtIn.FindImplementationForInterfaceMember(value))
                && !Quoted(reference)
                    ? [Edit.Report(Descriptors.s_quantityProjection, reference.Syntax.GetLocation(), reference.Syntax.GetLocation(),
                        Edit.Call(receiver, member, [.. call.Arguments.Select(static argument => argument.Value).Where(argument => argument != receiver)]), member)]
                    : [])];

        string? Projection(IInvocationOperation call)
            => Same(call.TargetMethod, convert) && call.Instance is { } owner && Same(Stripped(owner).Type, converter) ? convertValue?.Name
                : Among(call.TargetMethod, unit) ? scalar.FirstOrDefault(method => method.Parameters.Length == call.TargetMethod.Parameters.Length)?.Name
                : null;
    }
}
