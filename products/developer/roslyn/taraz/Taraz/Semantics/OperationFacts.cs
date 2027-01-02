using System.Collections.Immutable;
using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class OperationFacts {

    // --- [ANCESTORS]

    internal static T? FirstAncestor<T>(IOperation operation, Func<T, bool>? predicate = null) where T : class, IOperation
        => Iterate(operation.Parent, static child => child.Parent).OfType<T>().FirstOrDefault(predicate ?? (static _ => true));

    internal static bool IsInside<T>(IOperation operation) where T : class, IOperation => FirstAncestor<T>(operation) is not null;

    internal static IOperation? ExplicitParent(IOperation operation)
        => FirstAncestor<IOperation>(operation, static ancestor => ancestor is not IConversionOperation { IsImplicit: true, OperatorMethod: null });

    internal static IOperation Root(IOperation operation) => Iterate(operation, static child => child.Parent).Last();

    internal static bool InSameFunction(IOperation operation) => operation is not (IAnonymousFunctionOperation or ILocalFunctionOperation);

    internal static IOperation ContainingBody(IOperation operation)
        => Iterate(operation, static child => child.Parent).TakeWhile(InSameFunction).LastOrDefault() ?? operation;

    internal static ITypeSymbol? EnclosingReturnType(IOperation site, CancellationToken token)
        => CallGraph.EnclosingFunction(site) switch {
            IAnonymousFunctionOperation function => function.Symbol.ReturnType,
            ILocalFunctionOperation function => function.Symbol.ReturnType,
            _ => MemberType(site.SemanticModel?.GetEnclosingSymbol(site.Syntax.SpanStart, token)),
        };

    internal static IOperation? ConditionalReceiver(IConditionalAccessInstanceOperation instance)
        => Iterate<IOperation>(instance, static child => child.Parent)
            .FirstOrDefault(static child => child.Parent is IConditionalAccessOperation access && access.WhenNotNull == child)
            ?.Parent is IConditionalAccessOperation conditional ? conditional.Operation : null;

    internal static IEnumerable<ICatchClauseOperation> Catching(IOperation value)
        => Iterate(value.Parent, static parent => parent.Parent).TakeWhile(InSameFunction)
            .OfType<ITryOperation>().Where(attempt => attempt.Body.Syntax.Span.Contains(value.Syntax.Span)).SelectMany(static attempt => attempt.Catches);

    internal static bool HandlesException(IOperation value, INamedTypeSymbol? exception)
        => Catching(value).Any(clause =>
            (clause.ExceptionType is null || (clause.ExceptionType is INamedTypeSymbol type && InheritsFrom(exception, type)))
            && clause.Filter is null or { ConstantValue.Value: true }
            && !clause.Handler.Descendants(InSameFunction).Any(static step => step is IThrowOperation));

    // --- [OPERANDS]

    internal static IOperation SkipConversions(IOperation operation)
        => Iterate(operation, static value => value switch {
            IConversionOperation { IsImplicit: true, OperatorMethod: null, Conversion.IsUnion: false, Operand: var operand } => operand,
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput } when FirstAncestor<IRecursivePatternOperation>(value) is { } pattern
                => MatchedValue(pattern),
            _ => null,
        }).Last();

    internal static ISymbol? TargetSymbol(IOperation operation)
        => operation switch {
            IInvocationOperation call => call.TargetMethod,
            IMemberReferenceOperation reference => reference.Member,
            IObjectCreationOperation creation => creation.Constructor,
            IConversionOperation conversion => conversion.OperatorMethod,
            IBinaryOperation binary => binary.OperatorMethod,
            IUnaryOperation unary => unary.OperatorMethod,
            ICompoundAssignmentOperation assignment => assignment.OperatorMethod,
            IIncrementOrDecrementOperation step => step.OperatorMethod,
            IImplicitIndexerReferenceOperation indexer => indexer.IndexerSymbol,
            _ => null,
        };

    internal static ISymbol? Variable(IOperation reference)
        => reference switch {
            IParameterReferenceOperation parameter => parameter.Parameter,
            ILocalReferenceOperation local => local.Local,
            _ => null,
        };

    internal static ISymbol? ReferencedSymbol(IOperation value)
        => SkipConversions(value) switch {
            IFieldReferenceOperation reference => reference.Field,
            IPropertyReferenceOperation reference => reference.Property,
            var operand => Variable(operand),
        };

    internal static IOperation? Receiver(IInvocationOperation call) => call.Instance ?? Argument(call, 0);
    internal static IOperation? Argument(IOperation call, int ordinal) => CallGraph.Arguments(call).FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal)?.Value;

    internal static bool HasNoArguments(IInvocationOperation call) => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static Location NameLocation(IOperation operation)
        => operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    internal static ImmutableArray<IOperation> InitializedElements(IOperation collection, bool includeScalar = false)
        => collection switch {
            ICollectionExpressionOperation { Elements: var elements } => elements,
            IArrayCreationOperation { Initializer.ElementValues: var elements } => elements,
            _ => includeScalar ? [collection] : [],
        };

    internal static IAnonymousFunctionOperation? Lambda(IOperation value)
        => SkipConversions(value) switch {
            IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } => function,
            IAnonymousFunctionOperation function => function,
            _ => null,
        };

    internal static IOperation? SingleOperation(IBlockOperation body)
        => body.Operations switch {
            [var step, ..] steps when steps.Length is 1 || steps is [_, IReturnOperation { ReturnedValue: null, IsImplicit: true }] => step switch {
                IReturnOperation { ReturnedValue: { } returned } => SkipConversions(returned),
                IExpressionStatementOperation statement => SkipConversions(statement.Operation),
                IReturnOperation { IsImplicit: true } => null,
                _ => step,
            },
            _ => null,
        };

    internal static bool IsNullConstant(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };

    internal static double? ConstantNumber(IOperation operation)
        => operation.ConstantValue switch {
            { HasValue: true, Value: char letter } => letter,
            { HasValue: true, Value: long number and >= -(1L << 53) and <= 1L << 53 } => number,
            { HasValue: true, Value: ulong number and <= 1UL << 53 } => number,
            { HasValue: true, Value: IConvertible number and (byte or sbyte or short or ushort or int or uint or float or double) } => number.ToDouble(CultureInfo.InvariantCulture),
            _ => null,
        };

    internal static bool? CompareNumbers(BinaryOperatorKind kind, double? left, double? right)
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

    internal static (IOperation Operand, BinaryOperatorKind Kind, T Limit)? Bound<T>(IOperation condition, Func<IOperation, T?> constant) where T : struct
        => SkipConversions(condition) switch {
            IBinaryOperation { OperatorMethod: null, IsLifted: false, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => constant(right) is { } upper ? (left, kind, upper)
                    : constant(left) is { } lower ? (right, ReversedComparison(kind), lower) : null,
            IConstantPatternOperation pattern when MatchedValue(pattern) is { } value && constant(pattern.Value) is { } limit
                => (value, BinaryOperatorKind.Equals, limit),
            IRelationalPatternOperation pattern when MatchedValue(pattern) is { } value && constant(pattern.Value) is { } limit
                => (value, pattern.OperatorKind, limit),
            _ => null,
        };

    internal static BinaryOperatorKind ReversedComparison(BinaryOperatorKind comparison)
        => comparison switch {
            BinaryOperatorKind.LessThan => BinaryOperatorKind.GreaterThan,
            BinaryOperatorKind.LessThanOrEqual => BinaryOperatorKind.GreaterThanOrEqual,
            BinaryOperatorKind.GreaterThan => BinaryOperatorKind.LessThan,
            BinaryOperatorKind.GreaterThanOrEqual => BinaryOperatorKind.LessThanOrEqual,
            _ => comparison,
        };

    // --- [USES]

    internal static IEnumerable<IOperation> References(IOperation operation, ISymbol variable) => Root(operation).DescendantsAndSelf().Where(reference => IsSame(Variable(reference), variable));

    internal static ImmutableArray<IOperation> Usages(IOperation value)
        => ExplicitParent(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                => [.. References(value, local).Where(static reference => !IsInside<INameOfOperation>(reference))],
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var range } target, Parent: IAnonymousObjectCreationOperation { IsImplicit: true } row }
                when FirstAncestor<ITranslatedQueryOperation>(row) is { } query
                => [
                    .. query.Descendants().OfType<IPropertyReferenceOperation>()
                        .Where(reference => reference != target && SymbolEqualityComparer.Default.Equals(reference.Property, range) && !IsInside<INameOfOperation>(reference)),
                ],
            _ => [value],
        };

    internal static IPropertyReferenceOperation? AccessedProperty(IOperation value)
        => Iterate(value, static operand => operand.Parent is IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion ? conversion : null)
            .Last() switch {
            { Parent: IPropertyReferenceOperation { Instance: var instance } property } converted when instance == converted => property,
            { Parent: IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var rest } } converted when receiver == converted
                => rest.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().FirstOrDefault()?.Parent as IPropertyReferenceOperation,
                _ => null,
            };

    internal static bool IsResultDiscarded(IInvocationOperation call)
        => ExplicitParent(
                Iterate<IOperation>(call, static result => ExplicitParent(result) is IConditionalAccessOperation access && SkipConversions(access.WhenNotNull) == result ? access : null).Last())
            is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation or IParameterReferenceOperation { Parameter.IsDiscard: true } };

    internal static bool IsPassedOn(IOperation operation, Func<IOperation, bool> subject)
        => operation is IAnonymousFunctionOperation function ? function.Body.Descendants().Any(subject) : !IsUsedLocally(operation) && subject(operation);

    internal static bool IsRelativePath(string path)
        => path is not (['/' or '\\', ..] or [(>= 'A' and <= 'Z') or (>= 'a' and <= 'z'), ':', '/' or '\\', ..]);

    internal static bool IsQuoted(IOperation operation, CompilationStart host)
        => host.Type(typeof(Expression<>)) is { } tree && FirstAncestor<IConversionOperation>(operation, cast => IsSame(cast.Type, tree)) is not null;

    internal static bool IsCapturedAsSyntax(IOperation operation, CompilationStart host)
        => IsQuoted(operation, host) || IsCallerArgumentExpression(operation, host.Type(typeof(CallerArgumentExpressionAttribute)));

    private static bool IsUsedLocally(IOperation value)
        => ExplicitParent(value) switch {
            IConditionalAccessOperation access when SkipConversions(access.WhenNotNull) == value => IsUsedLocally(access),
            ISimpleAssignmentOperation assignment => assignment.Target is ILocalReferenceOperation or IDiscardOperation,
            IMethodReferenceOperation => false,
            IMemberReferenceOperation or IInvocationOperation or IConditionalAccessOperation or IArrayElementReferenceOperation or IVariableInitializerOperation
                or IExpressionStatementOperation or IUsingOperation or IIsPatternOperation or IIsNullOperation or IBinaryOperation => true,
            _ => false,
        };

    private static bool IsCallerArgumentExpression(IOperation expression, INamedTypeSymbol? caller) {
        bool Captured(IOperation? call, string? name)
            => name is not null && CallGraph.Arguments(call).Any(argument => argument is { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
                && FindAttribute(parameter, caller)?.ConstructorArguments is [{ Value: string captured }] && string.Equals(captured, name, StringComparison.Ordinal));
        return caller is not null && Iterate(expression, static child => child.Parent).Any(operand => operand.Parent switch {
            IArgumentOperation { Parameter: { } parameter, Parent: var call } => Captured(call, parameter.Name),
            IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call when receiver == operand
                => Captured(call, method.ReducedFrom?.Parameters[0].Name ?? method.ContainingType.ExtensionParameter?.Name),
            _ => false,
        });
    }

    // --- [WRITES]

    internal static IEnumerable<ISymbol> AssignedVariables(IOperation operation)
        => operation switch {
            IAssignmentOperation { Target: var target } => Assignees(target),
            IIncrementOrDecrementOperation { Target: var target } => Assignees(target),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Value: var target } => Assignees(target),
            IArgumentOperation { Parameter: null, Syntax: ArgumentSyntax { RefKindKeyword.RawKind: (int)SyntaxKind.RefKeyword or (int)SyntaxKind.OutKeyword }, Value: var target }
                => Assignees(target),
            IForEachLoopOperation { LoopControlVariable: not IVariableDeclaratorOperation and var target } => Assignees(target),
            IVariableDeclaratorOperation declarator when declarator.Initializer is not null || declarator.Parent is IForEachLoopOperation or ICatchClauseOperation
                => [declarator.Symbol],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        };

    internal static bool IsWrite(IOperation reference) => Writer(reference) is not null;

    internal static ISymbol? OriginVariable(IOperation reference)
        => Variable(reference) is { } variable && Writer(reference) is not (IDeconstructionAssignmentOperation or IForEachLoopOperation) ? variable : null;

    internal static bool IsWriteOnly(IOperation reference)
        => Writer(reference) is ISimpleAssignmentOperation or IDeconstructionAssignmentOperation or IForEachLoopOperation or IArgumentOperation { Parameter.RefKind: RefKind.Out };

    private static IEnumerable<ISymbol> Assignees(IOperation target)
        => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(static element => Assignees(element)),
            IDeclarationExpressionOperation { Expression: var declared } => Assignees(declared),
            _ => Variable(target) is { } variable ? [variable] : [],
        };

    private static IOperation? Writer(IOperation reference)
        => reference.Parent switch {
            (ITupleOperation or IDeclarationExpressionOperation) and var parent => Writer(parent),
            IAssignmentOperation assignment when assignment.Target == reference => assignment,
            IForEachLoopOperation loop when loop.LoopControlVariable == reference => loop,
            IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } => reference.Parent,
            _ => null,
        };

    // --- [EVALUATION]

    internal static bool IsConditionallyEvaluated(IOperation operation)
        => operation.Parent switch {
            IConditionalOperation { Condition: var condition } => condition != operation,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr, RightOperand: var right } => right == operation,
            ICoalesceOperation { WhenNull: var fallback } => fallback == operation,
            ICoalesceAssignmentOperation { Value: var fallback } => fallback == operation,
            IConditionalAccessOperation { WhenNotNull: var access } => access == operation,
            IForEachLoopOperation { Collection: var collection } => collection != operation,
            IWhileLoopOperation { ConditionIsTop: true, Condition: var condition } => condition != operation,
            IWhileLoopOperation { ConditionIsTop: false, Body: var body } => body != operation,
            IForLoopOperation loop => loop.Body == operation || loop.AtLoopBottom.Contains(operation),
            ILoopOperation or ICatchClauseOperation or ISwitchCaseOperation or ISwitchExpressionArmOperation => true,
            _ => false,
        };

    internal static bool AlwaysExits(IOperation? branch)
        => branch switch {
            IReturnOperation { IsImplicit: false } or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation } => true,
            { Syntax: StatementSyntax statement, SemanticModel: { } model } when model.AnalyzeControlFlow(statement) is { Succeeded: true } flow => !flow.EndPointIsReachable,
            IBlockOperation { Operations: [.., var last] } => AlwaysExits(last),
            { Syntax: FixedStatementSyntax pinned } when branch.ChildOperations.LastOrDefault() is { } body && body.Syntax == pinned.Statement => AlwaysExits(body),
            _ => false,
        };

    internal static bool IsSideEffectFree(IOperation operation)
        => operation.DescendantsAndSelf(HasExecutedChildren).All(static part => part is { ConstantValue.HasValue: true }
            or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation or IAnonymousFunctionOperation
            or IInstanceReferenceOperation { ReferenceKind: not InstanceReferenceKind.PatternInput }
            or ILocalReferenceOperation { Local.RefKind: RefKind.None }
            or IParameterReferenceOperation { Parameter.RefKind: RefKind.None }
            or IFieldReferenceOperation { Field: { IsReadOnly: true, IsVolatile: false }, Instance: IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } }
            or IMethodReferenceOperation { Instance: null or IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } } || HasExecutedChildren(part));

    private static bool HasExecutedChildren(IOperation operation)
        => operation is not { ConstantValue.HasValue: true } and (IDelegateCreationOperation or IIsTypeOperation or IConditionalOperation or ITupleOperation
            or ICoalesceOperation { ValueConversion.IsIdentity: true }
            or IConversionOperation { OperatorMethod: null, IsChecked: false, Conversion: { IsImplicit: true, IsUnion: false }, Operand.Type.TypeKind: not TypeKind.Dynamic }
            or IUnaryOperation { OperatorMethod: null, IsChecked: false, Operand.Type.TypeKind: not TypeKind.Dynamic }
            or IBinaryOperation {
                OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder),
                Type: { TypeKind: not TypeKind.Dynamic, SpecialType: not (SpecialType.System_Decimal or SpecialType.System_String) },
            });

    // --- [PATTERNS]

    internal static IOperation? MatchedValue(IPatternOperation pattern)
        => Iterate<IOperation>(pattern, static nested => nested.Parent is IBinaryPatternOperation or INegatedPatternOperation ? nested.Parent : null).Last().Parent switch {
            IIsPatternOperation test => test.Value,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => choice.Value,
            IPatternCaseClauseOperation { Parent: ISwitchCaseOperation { Parent: ISwitchOperation choice } } => choice.Value,
            IPropertySubpatternOperation part => part.Member,
            _ => null,
        };

    internal static (IOperation Subject, ImmutableArray<(IOperation Arm, IOperation? Test, IOperation? Guard)> Arms)? SwitchArms(IOperation operation)
        => operation switch {
            ISwitchExpressionOperation expression => (expression.Value, [.. expression.Arms.Select(static arm => ((IOperation)arm, (IOperation?)arm.Pattern, arm.Guard))]),
            ISwitchOperation statement => (statement.Value, [
                .. statement.Cases.SelectMany(static section => section.Clauses).Select(static clause => clause switch {
                    IPatternCaseClauseOperation patterned => ((IOperation)patterned, (IOperation?)patterned.Pattern, patterned.Guard),
                    ISingleValueCaseClauseOperation valued => (valued, valued.Value, null),
                    IDefaultCaseClauseOperation => (clause, null, null),
                    _ => (clause, clause, null),
                }),
            ]),
            _ => null,
        };

    internal static bool MatchesEverything(IOperation? test, IOperation? guard)
        => guard is null && test switch {
            null => true,
            IPatternOperation pattern => MatchesNonNull(pattern),
            _ => false,
        };

    internal static bool CoversInputType(ITypeSymbol? matched, IPatternOperation pattern)
        => matched is null or { SpecialType: SpecialType.System_Object }
        || (pattern.InputType is { } input && (BaseTypesAndSelf(input).Any(ancestor => SymbolEqualityComparer.Default.Equals(ancestor, matched))
            || input.AllInterfaces.Any(contract => SymbolEqualityComparer.Default.Equals(contract, matched))));

    private static bool MatchesNonNull(IPatternOperation pattern)
        => pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => MatchesNonNull(either.LeftPattern) || MatchesNonNull(either.RightPattern),
            IBinaryPatternOperation both => MatchesNonNull(both.LeftPattern) && MatchesNonNull(both.RightPattern),
            IRecursivePatternOperation recursive
                => CoversInputType(recursive.MatchedType, recursive) && recursive.PropertySubpatterns.IsEmpty && recursive.DeconstructionSubpatterns.All(MatchesNonNull),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation declaration => CoversInputType(declaration.MatchedType, declaration),
            ITypePatternOperation type => CoversInputType(type.MatchedType, type),
            INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } } => true,
            _ => false,
        };

    // --- [EQUALITY]

    internal static bool IsSameValue(IOperation? left, IOperation? right)
        => (left, right) switch {
            (ILocalReferenceOperation { Local: { RefKind: RefKind.None } first }, ILocalReferenceOperation second) => SymbolEqualityComparer.Default.Equals(first, second.Local),
            (IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } first }, IParameterReferenceOperation second) => SymbolEqualityComparer.Default.Equals(first, second.Parameter),
            (IFieldReferenceOperation { Field: { IsReadOnly: true } first, Instance: var receiver }, IFieldReferenceOperation second)
                => SymbolEqualityComparer.Default.Equals(first, second.Field) && IsSameValue(receiver, second.Instance),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } first,
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } second)
                => SymbolEqualityComparer.Default.Equals(first.Type, second.Type),
            (null, null) => true,
            _ => false,
        };

    internal static bool IsDerivedFrom(IOperation result, IOperation subject, ISymbol? bound = null)
        => SkipConversions(result) switch {
            IBlockOperation { Operations: [.., IReturnOperation last] } => IsDerivedFrom(last, subject, bound),
            IReturnOperation { ReturnedValue: { } value } => IsDerivedFrom(value, subject, bound),
            IInvocationOperation call when !call.TargetMethod.ReturnsVoid
                => (call.Instance is { } instance && IsDerivedFrom(instance, subject, bound)) || call.Arguments.Any(argument => IsDerivedFrom(argument.Value, subject, bound)),
            IObjectCreationOperation creation => creation.Arguments.Any(argument => IsDerivedFrom(argument.Value, subject, bound)),
            IConversionOperation conversion => IsDerivedFrom(conversion.Operand, subject, bound),
            var value => IsSameValue(value, subject) || IsSame(Variable(value), bound),
        };
}
