using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Combination(BinaryOperatorKind Operator, double Constant, ImmutableArray<(IOperation Operand, bool Inverse)> Terms) {
    internal bool CanReorder => Terms.All(static term => IsSideEffectFree(term.Operand));

    internal static Combination? Of(IOperation operation) {
        if (OperatorOf(operation) is not { } combining) return null;

        IEnumerable<(IOperation Operand, bool Inverse)> terms = Flatten(operation, combining, inverse: false);
        if (combining is not (BinaryOperatorKind.Add or BinaryOperatorKind.Multiply)) return new(combining, 0d, [.. terms]);

        ILookup<bool, (IOperation Operand, bool Inverse, double? Number)> termsByConstancy = terms
            .Select(static term => (term.Operand, term.Inverse, Number: ConstantNumber(term.Operand))).ToLookup(static term => term.Number is not null);
        (double value, double denominator) = termsByConstancy[true].Aggregate(
            (Value: combining is BinaryOperatorKind.Multiply ? 1d : 0d, Denominator: 1d),
            (total, term) => (combining, term.Inverse) switch {
                (BinaryOperatorKind.Multiply, true) => (total.Value, total.Denominator * term.Number.GetValueOrDefault()),
                (BinaryOperatorKind.Multiply, false) => (total.Value * term.Number.GetValueOrDefault(), total.Denominator),
                (_, true) => (total.Value - term.Number.GetValueOrDefault(), total.Denominator),
                (_, false) => (total.Value + term.Number.GetValueOrDefault(), total.Denominator),
            });
        double constant = value / denominator;
        return new(combining, operation.Type?.SpecialType is SpecialType.System_Single ? (float)constant : constant,
            [.. termsByConstancy[false].Select(static term => (term.Operand, term.Inverse))]);
    }

    internal bool HasShapeOf(Combination pattern)
        => Operator == pattern.Operator && Terms.Length == pattern.Terms.Length
        && Constant is > double.NegativeInfinity and < double.PositiveInfinity
        && BitConverter.DoubleToInt64Bits(Constant) == BitConverter.DoubleToInt64Bits(pattern.Constant);

    internal static BinaryOperatorKind? OperatorOf(IOperation operation)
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

    private static IEnumerable<(IOperation Operand, bool Inverse)> Flatten(IOperation operation, BinaryOperatorKind combining, bool inverse)
        => SkipConversions(operation) is { ConstantValue.HasValue: false } inner && OperatorOf(inner) == combining && SymbolEqualityComparer.Default.Equals(inner.Type, operation.Type)
            ? inner switch {
                IBinaryOperation binary => Flatten(binary.LeftOperand, combining, inverse)
                    .Concat(Flatten(binary.RightOperand, combining, inverse ^ binary.OperatorKind is BinaryOperatorKind.Subtract or BinaryOperatorKind.Divide)),
                IUnaryOperation unary => Flatten(unary.Operand, combining, !inverse),
                _ => [(operation, inverse)],
            }
            : [(operation, inverse)];

    private static double? ConstantNumber(IOperation operation)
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
