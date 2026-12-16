using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers.Code;

// --- [COMPOSITION] ---------------------------------------------------------------------

public sealed class WindowProjectionRule() : RuleSource(Descriptors.s_windowProjection) {
    internal override IEnumerable<Rule> Rules(Host host, CancellationToken token) {
        LanguageExtTypes package = host.Table(static held => new LanguageExtTypes(held));
        INamedTypeSymbol? super = host.Type("T:SuperLinq.SuperEnumerable");
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        INamedTypeSymbol? immutable = host.Type(typeof(ImmutableArray<>));
        ImmutableArray<IMethodSymbol> windows = Members(super, "Window");
        IMethodSymbol? unbuffered = windows.SingleOrDefault(static method => method is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] });
        IMethodSymbol? buffered = windows.FirstOrDefault(static method
            => method is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] });
        IPropertySymbol? item = host.Type(typeof(IList<>))?.GetMembers().OfType<IPropertySymbol>().SingleOrDefault(static property => property.IsIndexer);
        ImmutableArray<IMethodSymbol> views = [.. Members(package.Seq, "AsIterable", "AsEnumerable"), .. Members(enumerable, nameof(Enumerable.AsEnumerable))];
        ImmutableArray<IMethodSymbol> owned = [
            .. Members(enumerable, nameof(Enumerable.ToArray), nameof(Enumerable.ToList)), .. Members(host.Type(typeof(ImmutableArray)), nameof(ImmutableArray.ToImmutableArray)),
        ];
        ImmutableArray<IMethodSymbol> select = Members(enumerable, nameof(Enumerable.Select));
        ImmutableArray<IMethodSymbol> toSeq = Members(package.Prelude, "toSeq");
        IMethodSymbol? strict = Members(package.Seq, "Strict").SingleOrDefault(static method => method.Parameters.IsEmpty);

        bool Stable(IOperation value)
            => Stripped(value) switch {
                IInvocationOperation call when Same(call.TargetMethod, strict) => true,
                IInvocationOperation view when Among(view.TargetMethod, views) && Receiver(view) is { } source => Stable(source),
                { Type: IArrayTypeSymbol { IsSZArray: true } } => true,
                ICollectionExpressionOperation created when Same(created.Type, package.Seq) => true,
                var held => Same(held.Type, immutable),
            };

        bool Projected(IOperation operation, IParameterSymbol window, int size)
            => operation switch {
                IParameterReferenceOperation reference => !Same(reference.Parameter, window)
                    || (reference.Parent is IPropertyReferenceOperation property && property.Instance == reference && Same(property.Property, item)),
                IPropertyReferenceOperation { Instance: IParameterReferenceOperation reference, Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }] } property
                    => Same(reference.Parameter, window) && Same(property.Property, item) && index >= 0 && index < size,
                IBinaryOperation binary => binary.OperatorMethod is null,
                IUnaryOperation unary => unary.OperatorMethod is null,
                IConversionOperation conversion => conversion.OperatorMethod is null,
                IFieldReferenceOperation field => field.Field.IsConst || field.Field.ContainingType.IsTupleType,
                ILocalReferenceOperation or ITupleOperation or ILiteralOperation or IArgumentOperation or IParenthesizedOperation => true,
                _ => false,
            };

        bool Consumed(IInvocationOperation projected)
            => Consumer(projected) switch {
                ISpreadOperation { Parent: ICollectionExpressionOperation } => true,
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation next } => Among(next.TargetMethod, owned)
                    || (Among(next.TargetMethod, toSeq) && Consumer(next) is IInvocationOperation { Instance: { } instance } force
                        && Stripped(instance) == next && Same(force.TargetMethod, strict)),
                _ => false,
            };

        return unbuffered is null || buffered is null || !Shipped(unbuffered, super) ? [] : [
            new Rule.Call([unbuffered], (found, analysis) => {
                if (found is IInvocationOperation { SemanticModel: { } model } call
                    && Given(call, ordinal: 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                    && Argument(call, ordinal: 0) is { } source && Stable(source)
                    && Consumer(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                    && Among(projected.TargetMethod, select)
                    && Given(projected, ordinal: 1) is { } selector
                    && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                    && value.DescendantsAndSelf().All(operation => Projected(operation, window, size))
                    && Consumed(projected)
                    && !Quoted(call, host))
                    analysis.ReportDiagnostic(Descriptors.s_windowProjection.With(
                        Named(call), model, [Edits.Replace(projected.Syntax, $"{source}.{buffered}({width}, {selector})")], analysis.CancellationToken));
            }),
        ];
    }

    private static IArgumentOperation? Given(IInvocationOperation call, int ordinal) => call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal);
}
