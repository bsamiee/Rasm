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
        ImmutableArray<IMethodSymbol> complete = Members(super, "Window");
        ImmutableArray<IMethodSymbol> windows = [.. complete, .. Members(super, "WindowLeft", "WindowRight")];
        ImmutableArray<(IMethodSymbol Window, IMethodSymbol Projection)> projections = [
            .. from window in windows
               where Shipped(window, super) && window is { Arity: 1, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }] }
               from projected in windows
               where string.Equals(projected.Name, window.Name, StringComparison.Ordinal)
                   && projected is { Arity: 2, Parameters: [_, { Type.SpecialType: SpecialType.System_Int32 }, { Type.TypeKind: TypeKind.Delegate }] }
               select (window, projected),
        ];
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
                IPropertyReferenceOperation {
                    Instance: IParameterReferenceOperation reference,
                    Arguments: [{ Value.ConstantValue: { HasValue: true, Value: int index } }]
                } property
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

        return projections.Select(pair => new Rule.Call([pair.Window], (found, analysis) => {
            if (found is IInvocationOperation { SemanticModel: { } model } call
                && call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { Value.ConstantValue: { HasValue: true, Value: int size and > 0 } } width
                && Argument(call, ordinal: 0) is { } source && Stable(source)
                && Consumer(call) is IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation projected }
                && Among(projected.TargetMethod, select)
                && projected.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 1) is { } selector
                && Lambda(selector.Value) is { Symbol.Parameters: [var window], Body.Operations: [IReturnOperation { ReturnedValue: { } value }] }
                && (Among(pair.Window, complete) ? size : 1) is var guaranteed
                && value.DescendantsAndSelf().All(operation => Projected(operation, window, guaranteed))
                && Consumed(projected)
                && !Quoted(call, host))
                analysis.ReportDiagnostic(Descriptors.s_windowProjection.With(
                    Named(call), model,
                    [Edits.Replace(projected.Syntax, $"{source}.{pair.Projection}({(width, pair.Projection.Parameters[1])}, {(selector, pair.Projection.Parameters[2])})")],
                    analysis.CancellationToken));
        }));
    }
}
