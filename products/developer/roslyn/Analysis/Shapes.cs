using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Analyzers;

// --- [MODELS] --------------------------------------------------------------------------

internal readonly record struct Shape(OperationKind Kind, int Children, ITypeSymbol? Type, ISymbol? Member, object? Detail) {
    public bool Equals(Shape other)
        => Kind == other.Kind && Children == other.Children && SymbolEqualityComparer.IncludeNullability.Equals(Type, other.Type)
        && SymbolEqualityComparer.IncludeNullability.Equals(Member, other.Member) && Equals(Detail, other.Detail);

    public override int GetHashCode()
        => (Kind, Children, SymbolEqualityComparer.IncludeNullability.GetHashCode(Type), SymbolEqualityComparer.IncludeNullability.GetHashCode(Member), Detail).GetHashCode();

    internal static Shape Of(IOperation operation, Func<ISymbol, int?> bound, IMethodSymbol? excluded) {
        Shape With(ISymbol? member = null, object? detail = null)
            => new(operation.Kind, operation.ChildOperations.Count, operation is IPatternOperation pattern ? pattern.NarrowedType : operation.Type, member, detail);
        Shape Bound(ISymbol symbol, ITypeSymbol type, RefKind reference)
            => bound(symbol) is { } ordinal ? With(type, (ordinal, reference)) : default;
        return operation switch {
            IParameterReferenceOperation { Parameter: var held } => Bound(held, held.Type, held.RefKind),
            ILocalReferenceOperation { Local: var held } => Bound(held, held.Type, held.RefKind),
            IVariableDeclaratorOperation { Symbol: var held } => Bound(held, held.Type, held.RefKind),
            IInvocationOperation call when call.ConstrainedToType is null && !Same(call.TargetMethod, excluded) => With(call.TargetMethod, call.IsVirtual),
            IArgumentOperation { Parameter: { } parameter, InConversion.IsIdentity: true, OutConversion.IsIdentity: true } argument
                => With(parameter.Type, (parameter.Ordinal, parameter.RefKind, argument.ArgumentKind, argument.Syntax is ArgumentSyntax supplied ? supplied.RefKindKeyword.RawKind : 0)),
            IMemberReferenceOperation reference when reference is not IMethodReferenceOperation => With(reference.Member),
            IObjectCreationOperation { Constructor: { } constructor } => With(constructor),
            IWithOperation copy => With(copy.CloneMethod),
            IInstanceReferenceOperation instance => With(detail: (instance.ReferenceKind, instance.Syntax is BaseExpressionSyntax)),
            IBinaryOperation binary when binary.ConstrainedToType is null => With(binary.OperatorMethod, (binary.OperatorKind, binary.IsChecked, binary.IsLifted)),
            IUnaryOperation unary when unary.ConstrainedToType is null => With(unary.OperatorMethod, (unary.OperatorKind, unary.IsChecked, unary.IsLifted)),
            IConversionOperation { ConstrainedToType: null, Operand: not IAnonymousFunctionOperation } conversion
                => With(conversion.OperatorMethod, (conversion.IsChecked, conversion.IsTryCast)),
            ICoalesceOperation coalesce when coalesce.ValueConversion.IsIdentity => With(),
            IConditionalOperation conditional => With(detail: conditional.IsRef),
            ISimpleAssignmentOperation assignment => With(detail: assignment.IsRef),
            IAnonymousFunctionOperation { Symbol.IsAsync: false } => With(),
            ICompoundAssignmentOperation { ConstrainedToType: null } assignment => With(assignment.OperatorMethod, (assignment.OperatorKind, assignment.IsChecked, assignment.IsLifted)),
            IIncrementOrDecrementOperation { ConstrainedToType: null } step => With(step.OperatorMethod, (step.IsChecked, step.IsLifted)),
            ILoopOperation loop => With(detail: loop is IForEachLoopOperation { IsAsynchronous: true } or IWhileLoopOperation { ConditionIsUntil: true } ? loop.Syntax : loop.LoopKind),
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

    private static object? Literal(object? value)
        => value switch {
            double number => BitConverter.DoubleToInt64Bits(number),
            float number => BitConverter.DoubleToInt64Bits(number),
            decimal number => decimal.GetBits(number) is [var a, var b, var c, var flags] ? (a, b, c, flags) : null,
            _ => value,
        };
}
