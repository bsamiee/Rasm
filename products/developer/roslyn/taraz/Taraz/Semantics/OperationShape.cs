using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct OperationShape(OperationKind Kind, int Children, ITypeSymbol? Type, ISymbol? Member, object? Detail) {
    private readonly record struct NullabilitySymbol(ISymbol? Symbol) {
        public bool Equals(NullabilitySymbol other) => SymbolEqualityComparer.IncludeNullability.Equals(Symbol, other.Symbol);

        public override int GetHashCode() => SymbolEqualityComparer.IncludeNullability.GetHashCode(Symbol);
    }

    public bool Equals(OperationShape other)
        => Kind == other.Kind && Children == other.Children && SymbolEqualityComparer.IncludeNullability.Equals(Type, other.Type)
        && SymbolEqualityComparer.IncludeNullability.Equals(Member, other.Member) && Equals(Detail, other.Detail);

    public override int GetHashCode()
        => (Kind, Children, SymbolEqualityComparer.IncludeNullability.GetHashCode(Type), SymbolEqualityComparer.IncludeNullability.GetHashCode(Member), Detail).GetHashCode();

    internal static OperationShape Of(IOperation operation, Func<ISymbol, int?>? ordinals = null, IMethodSymbol? excluded = null) {
        OperationShape Shape(ISymbol? member = null, object? detail = null)
            => new(operation.Kind, operation.ChildOperations.Count, operation is IPatternOperation pattern ? pattern.NarrowedType : operation.Type, member ?? TargetSymbol(operation), detail);
        OperationShape VariableShape(ISymbol variable, RefKind reference) => ordinals is null ? Shape(variable, reference)
            : ordinals.Invoke(variable) is { } ordinal ? Shape(MemberType(variable), (ordinal, reference)) : default;
        return operation switch {
            { Type: IErrorTypeSymbol } => default,
            IParameterReferenceOperation { Parameter: var parameter } => VariableShape(parameter, parameter.RefKind),
            ILocalReferenceOperation { Local: var local } => VariableShape(local, local.RefKind),
            IVariableDeclaratorOperation { Symbol: var local } => VariableShape(local, local.RefKind),
            IInvocationOperation call when call.ConstrainedToType is null && !IsSame(call.TargetMethod, excluded) => Shape(detail: call.IsVirtual),
            IArgumentOperation { Parameter: { } parameter, InConversion.IsIdentity: true, OutConversion.IsIdentity: true } argument
                => Shape(
                    parameter.Type,
                    (parameter.Ordinal, parameter.RefKind, argument.ArgumentKind, argument.Syntax is ArgumentSyntax syntax ? syntax.RefKindKeyword.RawKind : 0)),
            IMethodReferenceOperation { ConstrainedToType: null } reference => Shape(detail: reference.IsVirtual),
            IMemberReferenceOperation { ConstrainedToType: null } or IObjectCreationOperation { Constructor: not null } => Shape(),
            IWithOperation copy => Shape(copy.CloneMethod),
            IInstanceReferenceOperation instance => Shape(detail: (instance.ReferenceKind, instance.Syntax is BaseExpressionSyntax)),
            IBinaryOperation { ConstrainedToType: null } binary => Shape(detail: (binary.OperatorKind, binary.IsChecked, binary.IsLifted, binary.IsCompareText)),
            IUnaryOperation { ConstrainedToType: null } unary => Shape(detail: (unary.OperatorKind, unary.IsChecked, unary.IsLifted)),
            IConversionOperation { ConstrainedToType: null, Operand: not IAnonymousFunctionOperation } conversion
                => Shape(detail: (conversion.IsChecked, conversion.IsTryCast, Conversion(conversion.Conversion))),
            ICoalesceOperation coalesce when coalesce.ValueConversion.IsIdentity => Shape(),
            IConditionalOperation conditional => Shape(detail: conditional.IsRef),
            ISimpleAssignmentOperation assignment => Shape(detail: assignment.IsRef),
            IAnonymousFunctionOperation { Symbol.IsAsync: false } => Shape(),
            ICompoundAssignmentOperation { ConstrainedToType: null } assignment when !assignment.InConversion.IsUserDefined && !assignment.OutConversion.IsUserDefined
                => Shape(
                    detail: (assignment.OperatorKind, assignment.IsChecked, assignment.IsLifted, Conversion(assignment.InConversion), Conversion(assignment.OutConversion))),
            IIncrementOrDecrementOperation { ConstrainedToType: null } step
                => Shape(detail: (step.IsChecked, step.IsLifted, step.IsPostfix && step.Parent is not IExpressionStatementOperation)),
            IWhileLoopOperation loop => Shape(detail: (loop.LoopKind, loop.ConditionIsTop, loop.ConditionIsUntil)),
            IForLoopOperation loop => Shape(detail: (loop.LoopKind, loop.Before.Length, loop.Condition is not null, loop.AtLoopBottom.Length)),
            IForEachLoopOperation loop => Shape(detail: (loop.LoopKind, loop.IsAsynchronous)),
            ILoopOperation loop => Shape(detail: loop.LoopKind),
            ITypeOfOperation type => Shape(type.TypeOperand),
            IIsTypeOperation type => Shape(type.TypeOperand, type.IsNegated),
            IDeclarationPatternOperation { DeclaredSymbol: ILocalSymbol local } pattern => Shape(pattern.MatchedType, (ordinals?.Invoke(local), pattern.MatchesNull)),
            IRecursivePatternOperation pattern
                => Shape(
                    pattern.DeconstructSymbol,
                    (new NullabilitySymbol(pattern.MatchedType), pattern.DeclaredSymbol is { } symbol ? ordinals?.Invoke(symbol) : -1, pattern.PropertySubpatterns.Length)),
            IListPatternOperation pattern
                => Shape(pattern.LengthSymbol, (new NullabilitySymbol(pattern.IndexerSymbol), pattern.DeclaredSymbol is { } symbol ? ordinals?.Invoke(symbol) : -1)),
            ISlicePatternOperation pattern => Shape(pattern.SliceSymbol),
            IRelationalPatternOperation pattern => Shape(detail: pattern.OperatorKind),
            IBinaryPatternOperation pattern => Shape(detail: pattern.OperatorKind),
            ITypePatternOperation pattern => Shape(pattern.MatchedType),
            IImplicitIndexerReferenceOperation indexer => Shape(indexer.IndexerSymbol, new NullabilitySymbol(indexer.LengthSymbol)),
            IRangeOperation range => Shape(range.Method, (range.LeftOperand is not null, range.RightOperand is not null, range.IsLifted)),
            ISpreadOperation spread => Shape(spread.ElementType, Conversion(spread.ElementConversion)),
            ICollectionExpressionOperation collection => Shape(collection.ConstructMethod),
            IInterpolationOperation interpolation => Shape(detail: (interpolation.Alignment is not null, interpolation.FormatString is not null)),
            ILiteralOperation or INameOfOperation when operation.ConstantValue is { HasValue: true, Value: var constant } => Shape(detail: Literal(constant)),
            IBlockOperation or IReturnOperation or IExpressionStatementOperation
                or IVariableDeclarationGroupOperation or IVariableDeclarationOperation or IVariableInitializerOperation
                or IObjectOrCollectionInitializerOperation or IDefaultValueOperation or IArrayElementReferenceOperation
                or IArrayCreationOperation or IArrayInitializerOperation or IConditionalAccessOperation or IConditionalAccessInstanceOperation
                or IDelegateCreationOperation or ITranslatedQueryOperation or ITupleOperation or IIsPatternOperation or ISwitchExpressionOperation or ISwitchExpressionArmOperation
                or IDiscardPatternOperation or INegatedPatternOperation or IConstantPatternOperation or IPropertySubpatternOperation or IDeclarationExpressionOperation
                or IThrowOperation or IInterpolatedStringOperation or IInterpolatedStringTextOperation or ICoalesceAssignmentOperation or IDeconstructionAssignmentOperation
                => Shape(),
            _ => default,
        };
    }

    internal static bool Equivalent(IOperation left, IOperation right)
        => left.DescendantsAndSelf(static part => part is not INameOfOperation).Zip(right.DescendantsAndSelf(static part => part is not INameOfOperation),
            static (one, other) => (Variable(one) ?? Variable(other)) is not null ? IsSameValue(one, other)
            : Of(one) is { Kind: not OperationKind.None } shape && shape.Equals(Of(other))).All(static equal => equal);

    private static (bool Exists, bool Identity, bool Implicit, bool Numeric, bool Nullable, bool Reference, bool Union, NullabilitySymbol Method, NullabilitySymbol Constraint) Conversion(CommonConversion conversion)
        => (conversion.Exists, conversion.IsIdentity, conversion.IsImplicit, conversion.IsNumeric, conversion.IsNullable, conversion.IsReference, conversion.IsUnion,
            new(conversion.MethodSymbol), new(conversion.ConstrainedToType));

    internal static object? Literal(object? value)
        => value switch {
            double number => (SpecialType.System_Double, BitConverter.DoubleToInt64Bits(number)),
            float number => (SpecialType.System_Single, BitConverter.ToInt32(BitConverter.GetBytes(number), 0)),
            decimal number => decimal.GetBits(number) is [var a, var b, var c, var flags] ? (a, b, c, flags) : null,
            _ => value,
        };
}
