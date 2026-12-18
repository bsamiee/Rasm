using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct OperationShape(OperationKind Kind, int Children, ITypeSymbol? Type, ISymbol? Member, object? Detail) {
    public bool Equals(OperationShape other)
        => Kind == other.Kind && Children == other.Children && SymbolEqualityComparer.IncludeNullability.Equals(Type, other.Type)
        && SymbolEqualityComparer.IncludeNullability.Equals(Member, other.Member) && Equals(Detail, other.Detail);

    public override int GetHashCode()
        => (Kind, Children, SymbolEqualityComparer.IncludeNullability.GetHashCode(Type), SymbolEqualityComparer.IncludeNullability.GetHashCode(Member), Detail).GetHashCode();

    internal static OperationShape Of(IOperation operation, Func<ISymbol, int?> bound, IMethodSymbol? excluded) {
        OperationShape With(ISymbol? member = null, object? detail = null)
            => new(operation.Kind, operation.ChildOperations.Count, operation is IPatternOperation pattern ? pattern.NarrowedType : operation.Type, member, detail);
        OperationShape Bound(ISymbol symbol, ITypeSymbol type, RefKind reference)
            => bound(symbol) is { } ordinal ? With(type, (ordinal, reference)) : default;
        return operation switch {
            { Type: IErrorTypeSymbol } => default,
            IParameterReferenceOperation { Parameter: var held } => Bound(held, held.Type, held.RefKind),
            ILocalReferenceOperation { Local: var held } => Bound(held, held.Type, held.RefKind),
            IVariableDeclaratorOperation { Symbol: var held } => Bound(held, held.Type, held.RefKind),
            IInvocationOperation call when call.ConstrainedToType is null && !Same(call.TargetMethod, excluded) => With(call.TargetMethod, call.IsVirtual),
            IArgumentOperation { Parameter: { } parameter, InConversion.IsIdentity: true, OutConversion.IsIdentity: true } argument
                => With(
                    parameter.Type,
                    (parameter.Ordinal, parameter.RefKind, argument.ArgumentKind, argument.Syntax is ArgumentSyntax supplied ? supplied.RefKindKeyword.RawKind : 0)),
            IMethodReferenceOperation { ConstrainedToType: null } reference => With(reference.Method, reference.IsVirtual),
            IMemberReferenceOperation { ConstrainedToType: null } reference => With(reference.Member),
            IObjectCreationOperation { Constructor: { } constructor } => With(constructor),
            IWithOperation copy => With(copy.CloneMethod),
            IInstanceReferenceOperation instance => With(detail: (instance.ReferenceKind, instance.Syntax is BaseExpressionSyntax)),
            IBinaryOperation { ConstrainedToType: null } binary => With(binary.OperatorMethod, (binary.OperatorKind, binary.IsChecked, binary.IsLifted, binary.IsCompareText)),
            IUnaryOperation unary when unary.ConstrainedToType is null => With(unary.OperatorMethod, (unary.OperatorKind, unary.IsChecked, unary.IsLifted)),
            IConversionOperation { ConstrainedToType: null, Operand: not IAnonymousFunctionOperation } conversion
                => With(conversion.OperatorMethod, (conversion.IsChecked, conversion.IsTryCast, Conversion(conversion.Conversion))),
            ICoalesceOperation coalesce when coalesce.ValueConversion.IsIdentity => With(),
            IConditionalOperation conditional => With(detail: conditional.IsRef),
            ISimpleAssignmentOperation assignment => With(detail: assignment.IsRef),
            IAnonymousFunctionOperation { Symbol.IsAsync: false } => With(),
            ICompoundAssignmentOperation { ConstrainedToType: null } assignment when !assignment.InConversion.IsUserDefined && !assignment.OutConversion.IsUserDefined
                => With(
                    assignment.OperatorMethod,
                    (assignment.OperatorKind, assignment.IsChecked, assignment.IsLifted, Conversion(assignment.InConversion), Conversion(assignment.OutConversion))),
            IIncrementOrDecrementOperation { ConstrainedToType: null } step
                => With(step.OperatorMethod, (step.IsChecked, step.IsLifted, step.IsPostfix && step.Parent is not IExpressionStatementOperation)),
            IWhileLoopOperation loop => With(detail: (loop.LoopKind, loop.ConditionIsTop, loop.ConditionIsUntil)),
            IForLoopOperation loop => With(detail: (loop.LoopKind, loop.Before.Length, loop.Condition is not null, loop.AtLoopBottom.Length)),
            IForEachLoopOperation loop => With(detail: (loop.LoopKind, loop.IsAsynchronous)),
            ILoopOperation loop => With(detail: loop.LoopKind),
            ITypeOfOperation type => With(type.TypeOperand),
            IIsTypeOperation type => With(type.TypeOperand, type.IsNegated),
            IDeclarationPatternOperation { DeclaredSymbol: ILocalSymbol local } pattern => With(pattern.MatchedType, (bound(local), pattern.MatchesNull)),
            IRecursivePatternOperation pattern
                => With(pattern.DeconstructSymbol, (pattern.MatchedType, pattern.DeclaredSymbol is { } symbol ? bound(symbol) : -1, pattern.PropertySubpatterns.Length)),
            IListPatternOperation pattern
                => With(pattern.LengthSymbol, (pattern.IndexerSymbol, pattern.DeclaredSymbol is { } symbol ? bound(symbol) : -1)),
            ISlicePatternOperation pattern => With(pattern.SliceSymbol),
            IRelationalPatternOperation pattern => With(detail: pattern.OperatorKind),
            IBinaryPatternOperation pattern => With(detail: pattern.OperatorKind),
            ITypePatternOperation pattern => With(pattern.MatchedType),
            ICollectionExpressionOperation collection => With(collection.ConstructMethod),
            IInterpolationOperation interpolation => With(detail: (interpolation.Alignment is not null, interpolation.FormatString is not null)),
            ILiteralOperation or INameOfOperation when operation.ConstantValue is { HasValue: true, Value: var constant } => With(detail: Literal(constant)),
            IBlockOperation or IReturnOperation or IExpressionStatementOperation
                or IVariableDeclarationGroupOperation or IVariableDeclarationOperation or IVariableInitializerOperation
                or IObjectOrCollectionInitializerOperation or IDefaultValueOperation or IArrayElementReferenceOperation
                or IArrayCreationOperation or IArrayInitializerOperation or IConditionalAccessOperation or IConditionalAccessInstanceOperation
                or IDelegateCreationOperation or ITranslatedQueryOperation or ITupleOperation or IIsPatternOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation
                or IDiscardPatternOperation or INegatedPatternOperation or IConstantPatternOperation or IPropertySubpatternOperation or IDeclarationExpressionOperation
                or IThrowOperation or IInterpolatedStringOperation or IInterpolatedStringTextOperation
                => With(),
            _ => default,
        };
    }

    internal static bool Equivalent(IOperation left, IOperation right) {
        if (Variable(left) is not null || Variable(right) is not null) return SameValue(left, right);

        OperationShape shape = Of(left, static _ => null, excluded: null);
        return shape.Kind is not OperationKind.None && shape.Equals(Of(right, static _ => null, excluded: null))
            && left.ChildOperations.Zip(right.ChildOperations, Equivalent).All(static equal => equal);
    }

    private static (bool Identity, bool Implicit, bool Numeric, bool Nullable, bool Reference, bool Union) Conversion(CommonConversion conversion)
        => (conversion.IsIdentity, conversion.IsImplicit, conversion.IsNumeric, conversion.IsNullable, conversion.IsReference, conversion.IsUnion);

    internal static object? Literal(object? value)
        => value switch {
            double number => BitConverter.DoubleToInt64Bits(number),
            float number => BitConverter.DoubleToInt64Bits(number),
            decimal number => decimal.GetBits(number) is [var a, var b, var c, var flags] ? (a, b, c, flags) : null,
            _ => value,
        };
}
