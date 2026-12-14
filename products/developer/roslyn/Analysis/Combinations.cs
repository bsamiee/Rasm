using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

/// <summary>Commutative operands of one operator family, constants folded into <paramref name="Factor"/>.</summary>
internal sealed record Combination(BinaryOperatorKind Family, double Factor, ImmutableArray<(IOperation Term, bool Inverse)> Terms) {
    /// <summary>Short-circuiting operands swap only where none has an effect.</summary>
    internal bool Commutes => Family is not (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) || Terms.All(static term => Template.Pure(term.Term));

    internal static Combination? Of(IOperation operation)
        => FamilyOf(operation) is { } family && Flattened(operation, family, inverse: false).ToImmutableArray() is var terms
            ? new(family, Folded(family, terms), [.. terms.Where(static term => Number(term.Term) is null)])
            : null;

    internal bool Covers(Combination pattern, SpecialType? type)
        => Family == pattern.Family && Terms.Length == pattern.Terms.Length
        && Math.Abs(Factor - pattern.Factor) <= Math.Abs(pattern.Factor) * (type is SpecialType.System_Single ? 2.4e-7 : 4.5e-16);

    private static double Folded(BinaryOperatorKind family, ImmutableArray<(IOperation Term, bool Inverse)> terms)
        => terms.Select(static term => (Value: Number(term.Term), term.Inverse)).Aggregate(family is BinaryOperatorKind.Multiply ? 1d : 0d, (held, term) => (family, term) switch {
            (BinaryOperatorKind.Multiply, ({ } value, false)) => held * value,
            (BinaryOperatorKind.Multiply, ({ } value, true)) => held / value,
            (BinaryOperatorKind.Multiply, (null, _)) => held,
            (_, ({ } value, false)) => held + value,
            (_, ({ } value, true)) => held - value,
            _ => held,
        });

    internal static BinaryOperatorKind? FamilyOf(IOperation operation)
        => (operation, operation.Type?.SpecialType) switch {
            (_, null or SpecialType.System_String) => null,
            (IBinaryOperation { OperatorMethod.ContainingType.TypeKind: not TypeKind.Interface }, _) => null,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Add or BinaryOperatorKind.Subtract }, _) => BinaryOperatorKind.Add,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Multiply }, _) => BinaryOperatorKind.Multiply,
            (IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide }, SpecialType.System_Double or SpecialType.System_Single) => BinaryOperatorKind.Multiply,
            (IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.And or BinaryOperatorKind.Or or BinaryOperatorKind.ExclusiveOr or BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) }, _) => kind,
            (IUnaryOperation { OperatorKind: UnaryOperatorKind.Minus, OperatorMethod: null }, _) => BinaryOperatorKind.Add,
            _ => null,
        };

    private static IEnumerable<(IOperation Term, bool Inverse)> Flattened(IOperation operation, BinaryOperatorKind family, bool inverse)
        => Stripped(operation) is var held && FamilyOf(held) == family && SymbolEqualityComparer.Default.Equals(held.Type, operation.Type) && held.ConstantValue is not { HasValue: true }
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
            long number and > -(1L << 53) and < 1L << 53 => number,
            _ => null,
        } : null;
}
