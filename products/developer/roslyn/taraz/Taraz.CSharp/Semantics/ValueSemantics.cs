using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.Semantics;

// --- [TYPES] ---------------------------------------------------------------------------

internal static class ValueSemantics {
    internal static bool IsTotal(IOperation expression)
        => expression.ConstantValue.HasValue || expression switch {
            ILocalReferenceOperation { Local.RefKind: RefKind.None } or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
                or IInstanceReferenceOperation or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation => true,
            IConversionOperation {
                OperatorMethod: null, IsChecked: false, Conversion: { IsUnion: false, IsImplicit: var implicitConversion }, IsTryCast: var tryCast,
                Operand: { Type.TypeKind: not TypeKind.Dynamic } source,
            } => (implicitConversion || tryCast) && IsTotal(source),
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not SpecialType.System_Decimal }, Operand: var operand }
                => IsTotal(operand),
            IBinaryOperation {
                OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null,
                LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
            } or IBinaryOperation {
                OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder),
                Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not (SpecialType.System_Decimal or SpecialType.System_String) },
            } or IParenthesizedOperation or ICoalesceOperation { ValueConversion.IsIdentity: true } or ITupleOperation or IConditionalOperation or IIsTypeOperation or IIsNullOperation
                => expression.ChildOperations.All(IsTotal),
            _ => false,
        };
}
