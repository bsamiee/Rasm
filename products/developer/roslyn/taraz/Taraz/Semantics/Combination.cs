using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Combination(BinaryOperatorKind Family, double Factor, ImmutableArray<(IOperation Term, bool Inverse)> Terms) {
    internal bool Commutes => Terms.All(static term => IsSideEffectFree(term.Term));

    internal static Combination? Of(IOperation operation) {
        if (FamilyOf(operation) is not { } family) return null;

        IEnumerable<(IOperation Term, bool Inverse)> terms = Flattened(operation, family, inverse: false);
        if (family is not (BinaryOperatorKind.Add or BinaryOperatorKind.Multiply)) return new(family, 0d, [.. terms]);

        ILookup<bool, (IOperation Term, bool Inverse, double? Number)> values = terms
            .Select(static term => (term.Term, term.Inverse, Number: Number(term.Term))).ToLookup(static term => term.Number is not null);
        double factor = values[true].Aggregate(family is BinaryOperatorKind.Multiply ? 1d : 0d, (held, term) => (family, term.Inverse) switch {
            (BinaryOperatorKind.Multiply, true) => held / term.Number.GetValueOrDefault(),
            (BinaryOperatorKind.Multiply, false) => held * term.Number.GetValueOrDefault(),
            (_, true) => held - term.Number.GetValueOrDefault(),
            (_, false) => held + term.Number.GetValueOrDefault(),
        });
        return new(family, operation.Type?.SpecialType is SpecialType.System_Single ? (float)factor : factor,
            [.. values[false].Select(static term => (term.Term, term.Inverse))]);
    }

    internal bool Covers(Combination pattern)
        => Family == pattern.Family && Terms.Length == pattern.Terms.Length
        && Factor is > double.NegativeInfinity and < double.PositiveInfinity
        && BitConverter.DoubleToInt64Bits(Factor) == BitConverter.DoubleToInt64Bits(pattern.Factor);

    internal static BinaryOperatorKind? FamilyOf(IOperation operation)
        => (operation, operation.Type?.SpecialType) switch {
            (_, null or SpecialType.System_String or SpecialType.System_Decimal) => null,
            (IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsLifted: true } or IBinaryOperation { IsChecked: true }, _) => null,
            (IUnaryOperation { IsChecked: true } or IUnaryOperation { IsLifted: true }, _) => null,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Subtract }, _) => BinaryOperatorKind.Add,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply }, _) => BinaryOperatorKind.Multiply,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide }, SpecialType.System_Double or SpecialType.System_Single) => BinaryOperatorKind.Multiply,
            (IBinaryOperation {
                OperatorKind: var kind and (BinaryOperatorKind.And or BinaryOperatorKind.Or or BinaryOperatorKind.ExclusiveOr
                    or BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr),
            }, _) => kind,
            (IUnaryOperation { OperatorKind: UnaryOperatorKind.Minus, OperatorMethod: null }, _) => BinaryOperatorKind.Add,
            _ => null,
        };

    private static IEnumerable<(IOperation Term, bool Inverse)> Flattened(IOperation operation, BinaryOperatorKind family, bool inverse)
        => SkipConversions(operation) is { ConstantValue.HasValue: false } held && FamilyOf(held) == family && SymbolEqualityComparer.Default.Equals(held.Type, operation.Type)
            ? held switch {
                IBinaryOperation binary => Flattened(binary.LeftOperand, family, inverse)
                    .Concat(Flattened(binary.RightOperand, family, inverse ^ binary.OperatorKind is BinaryOperatorKind.Subtract or BinaryOperatorKind.Divide)),
                IUnaryOperation unary => Flattened(unary.Operand, family, !inverse),
                _ => [(operation, inverse)],
            }
            : [(operation, inverse)];

    private static double? Number(IOperation operation)
        => operation.ConstantValue is { HasValue: true, Value: var value } ? value switch {
            double number => number,
            float number => number,
            int number => number,
            uint number => number,
            long number and >= -(1L << 53) and <= 1L << 53 => number,
            ulong number and <= 1UL << 53 => number,
            _ => null,
        } : null;
}
