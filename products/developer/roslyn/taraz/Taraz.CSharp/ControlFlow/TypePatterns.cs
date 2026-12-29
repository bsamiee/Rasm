using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.ControlFlow;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class TypePatterns {
    internal static ITypeSymbol? MatchedType(IPatternOperation pattern)
        => pattern switch {
            ITypePatternOperation type => type.MatchedType,
            IDeclarationPatternOperation { MatchesNull: false } declaration => declaration.MatchedType,
            IRecursivePatternOperation recursive => recursive.MatchedType,
            _ => null,
        };

    internal static ISymbol? NonNullSymbol(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => NonNullSymbol(operand, !outcome),
            IIsNullOperation { Operand: var value } when !outcome => ReferencedSymbol(value),
            IIsTypeOperation { ValueOperand: var value, IsNegated: var negated } when outcome != negated => ReferencedSymbol(value),
            IIsPatternOperation { Value: var value, Pattern: var pattern } when MatchesNull(pattern) == !outcome => ReferencedSymbol(value),
            IBinaryOperation { OperatorKind: var kind and (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals), OperatorMethod: null, LeftOperand: var left, RightOperand: var right }
                when outcome == (kind is BinaryOperatorKind.NotEquals)
                => IsNullConstant(left) ? ReferencedSymbol(right) : IsNullConstant(right) ? ReferencedSymbol(left) : null,
            _ => null,
        };

    internal static bool? Matches(IPatternOperation pattern, Func<IPatternOperation, bool?> test)
        => pattern switch {
            IDiscardPatternOperation or IDeclarationPatternOperation { MatchesNull: true } => true,
            INegatedPatternOperation negated => !Matches(negated.Pattern, test),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => Matches(both.LeftPattern, test) & Matches(both.RightPattern, test),
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Matches(either.LeftPattern, test) | Matches(either.RightPattern, test),
            _ => test(pattern),
        };

    internal static bool? MatchesNull(IPatternOperation pattern)
        => Matches(pattern, static part => part switch {
            IConstantPatternOperation { Value: var value } => IsNullConstant(value),
            IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation or IRelationalPatternOperation or IListPatternOperation => false,
            _ => null,
        });

    internal static IEnumerable<IPatternOperation> Components(IPatternOperation pattern)
        => pattern.DescendantsAndSelf(static node => node is INegatedPatternOperation or IBinaryPatternOperation).OfType<IPatternOperation>();

    internal static IEnumerable<IPatternOperation> Alternatives(IPatternOperation pattern) {
        static bool IsChoice(IOperation part) => part is IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or };
        return pattern.DescendantsAndSelf(IsChoice).OfType<IPatternOperation>().Where(static part => !IsChoice(part));
    }
}
