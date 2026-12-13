using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Analyzer.Utilities;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class QuantityProjectionAnalyzer() : RuleAnalyzer(Descriptors.s_quantityProjection) {
    private protected override IEnumerable<Rule> Rules(Compilation compilation) {
        WellKnownTypeProvider types = WellKnownTypeProvider.GetOrCreate(compilation);
        INamedTypeSymbol? expression = types.Resolved(typeof(Expression<>));
        INamedTypeSymbol? caller = types.Resolved(typeof(CallerArgumentExpressionAttribute));
        INamedTypeSymbol? quantity = types.GetOrCreateTypeByMetadataName("UnitsNet.IQuantity");
        INamedTypeSymbol? converter = types.GetOrCreateTypeByMetadataName("UnitsNet.UnitConverter");
        INamedTypeSymbol? extensions = types.GetOrCreateTypeByMetadataName("UnitsNet.QuantityExtensions");
        IPropertySymbol? value = quantity?.GetMembers("Value").OfType<IPropertySymbol>().SingleOrDefault();
        ImmutableArray<IMethodSymbol> unit = [.. Members(extensions, "ToUnit").Where(static method => method.Arity is 2)];
        ImmutableArray<IMethodSymbol> scalar = [.. Members(extensions, "As").Where(static method => method.Arity is 2)];
        IMethodSymbol? convert = Members(converter, "ConvertToUnit").SingleOrDefault(static method => method is { Arity: 2, Parameters.Length: 2 });
        IMethodSymbol? convertValue = Members(converter, "ConvertValue").SingleOrDefault(static method => method is { Arity: 2, Parameters.Length: 2 });
        return value is null || Sourced(value) || !string.Equals(value.ContainingAssembly.Identity.Name, "UnitsNet", StringComparison.Ordinal)
            ? []
            : [new Rule.Operations<IPropertyReferenceOperation>([OperationKind.PropertyReference], (reference, _) =>
                reference.Property.ContainingType is { IsReadOnly: true, IsValueType: true } builtIn
                && Same(builtIn.ContainingAssembly, value.ContainingAssembly)
                && Same(reference.Property.Type, value.Type)
                && reference.Instance is IInvocationOperation call && Projection(call) is { } member
                && Same(reference.Property, builtIn.FindImplementationForInterfaceMember(value))
                && !CapturesText(reference, caller) && Ancestor<IConversionOperation>(reference, cast => Same(cast.Type, expression)) is null
                    ? [Diagnostic.Create(Descriptors.s_quantityProjection, reference.Syntax.GetLocation(), member)]
                    : [])];

        string? Projection(IInvocationOperation call)
            => Same(call.TargetMethod, convert) && call.Instance is { } owner && Same(Stripped(owner).Type, converter) ? convertValue?.Name
                : Among(call.TargetMethod, unit) ? scalar.FirstOrDefault(method => method.Parameters.Length == call.TargetMethod.Parameters.Length)?.Name
                : null;
    }
}
