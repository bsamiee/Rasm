using System.Globalization;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;

namespace Taraz.CSharp.Numerics;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Numeric {
    internal static bool? Compare(BinaryOperatorKind kind, double? left, double? right)
        => (left, right) is (double first, double second)
            ? kind switch {
                BinaryOperatorKind.Equals => first == second,
                BinaryOperatorKind.NotEquals => first != second,
                BinaryOperatorKind.LessThan => first < second,
                BinaryOperatorKind.LessThanOrEqual => first <= second,
                BinaryOperatorKind.GreaterThan => first > second,
                BinaryOperatorKind.GreaterThanOrEqual => first >= second,
                _ => null,
            }
            : null;

    internal static bool? Pattern(IPatternOperation pattern, double? value, Func<IOperation, double?> number)
        => TypePatterns.Matches(pattern, part => part switch {
            IConstantPatternOperation constant when value is { } input && number(constant.Value) is { } expected => input.Equals(expected),
            IRelationalPatternOperation relation => Compare(relation.OperatorKind, value, number(relation.Value)),
            _ => null,
        });

    internal static bool? Condition(IOperation condition, ISymbol variable, double value) {
        double? Bound(IOperation operand) => Constant(operand) ?? (double.IsNaN(value) ? 0d : null);
        return SkipConversions(condition) switch {
            IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => !Condition(operand, variable, value),
            IBinaryOperation {
                OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr or BinaryOperatorKind.And or BinaryOperatorKind.Or) and var kind,
                Type.SpecialType: SpecialType.System_Boolean, LeftOperand: var left, RightOperand: var right,
            } => kind is BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.And
                ? Condition(left, variable, value) & Condition(right, variable, value)
                : Condition(left, variable, value) | Condition(right, variable, value),
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(left)), variable)
                => Compare(kind, value, Bound(right)),
            IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } when IsSame(Variable(SkipConversions(right)), variable)
                => Compare(kind, Bound(left), value),
            IIsPatternOperation { Value: var operand, Pattern: var pattern } when IsSame(Variable(SkipConversions(operand)), variable)
                => Pattern(pattern, value, Bound),
            _ => null,
        };
    }

    internal static double? Constant(IOperation value)
        => SkipConversions(value) switch {
            { ConstantValue: { HasValue: true, Value: IConvertible number and not (string or char or bool) } } => number.ToDouble(CultureInfo.InvariantCulture),
            IConversionOperation { IsImplicit: true, Operand: var operand } => Constant(operand),
            _ => null,
        };

    internal static bool IsNaN(IOperation value) => value.ConstantValue is { HasValue: true, Value: double.NaN or float.NaN };

    internal static bool IsRelational(IOperation operation)
        => operation is IRelationalPatternOperation or IBinaryOperation {
            OperatorKind: BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual or BinaryOperatorKind.GreaterThan or BinaryOperatorKind.GreaterThanOrEqual,
        };

    internal static bool IsValidated(IOperation site, ISymbol variable, INamedTypeSymbol? exception)
        => References(site, variable).Any(read => ExplicitParent(read) switch {
            IArgumentOperation { Parameter.RefKind: not RefKind.Out, Parent: IInvocationOperation { TargetMethod: var method } call }
                => method.ReturnType.SpecialType is SpecialType.System_Boolean || (method.ReturnsVoid
                    && (call.Syntax.SpanStart < site.Syntax.SpanStart || (exception is not null && InheritsFrom(method.ContainingType, exception)))),
            IInvocationOperation { TargetMethod.ReturnType.SpecialType: SpecialType.System_Boolean } => true,
            _ => false,
        });

    internal static IOperation? ScaledOperand(IOperation operation)
        => operation switch {
            ICompoundAssignmentOperation { OperatorMethod: null, Target: var target, Value.ConstantValue.HasValue: true } => target,
            IBinaryOperation { OperatorMethod: null, LeftOperand: var left, RightOperand.ConstantValue.HasValue: true } => left,
            IBinaryOperation { OperatorMethod: null, LeftOperand.ConstantValue.HasValue: true, RightOperand: var right } => right,
            _ => null,
        };
}
