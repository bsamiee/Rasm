using System.Collections.Immutable;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Microsoft.CodeAnalysis.Text;

namespace Taraz;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class OperationFacts {

    // --- [REPORTS]

    internal static Location NameLocation(IOperation operation)
        => operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    // --- [OPERATIONS]

    internal static T? FirstAncestor<T>(IOperation operation, Func<T, bool> wanted) where T : class, IOperation
        => Iterate(operation.Parent, static held => held.Parent).OfType<T>().FirstOrDefault(wanted);

    internal static bool IsInside<T>(IOperation operation) where T : class, IOperation => FirstAncestor<T>(operation, static _ => true) is not null;

    internal static IOperation? ExplicitParent(IOperation operation)
        => Iterate(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not IConversionOperation { IsImplicit: true, OperatorMethod: null });

    internal static ImmutableArray<IOperation> Usages(IOperation value)
        => ExplicitParent(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                => [.. References(value, local).Where(static read => !IsInside<INameOfOperation>(read))],
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var range } stored, Parent: IAnonymousObjectCreationOperation { IsImplicit: true } row }
                when FirstAncestor<ITranslatedQueryOperation>(row, static _ => true) is { } query
                => [
                    .. query.Descendants().OfType<IPropertyReferenceOperation>()
                        .Where(read => read != stored && SymbolEqualityComparer.Default.Equals(read.Property, range) && !IsInside<INameOfOperation>(read)),
                ],
            _ => [value],
        };

    internal static IPropertyReferenceOperation? AccessedProperty(IOperation value)
        => Iterate(value, static held => held.Parent is IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } ? held.Parent : null).Last() switch {
            { Parent: IPropertyReferenceOperation { Instance: var instance } part } held when instance == held => part,
            { Parent: IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var rest } } held when receiver == held
                => rest.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().FirstOrDefault()?.Parent as IPropertyReferenceOperation,
            _ => null,
        };

    internal static bool IsResultDiscarded(IInvocationOperation call)
        => ExplicitParent(Iterate<IOperation>(call, static held => ExplicitParent(held) is IConditionalAccessOperation access && SkipConversions(access.WhenNotNull) == held ? access : null).Last())
            is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation or IParameterReferenceOperation { Parameter.IsDiscard: true } };

    internal static bool IsPassedOn(IOperation held, Func<IOperation, bool> subject)
        => held is IAnonymousFunctionOperation function ? function.Body.Descendants().Any(subject) : !InPlace(held) && subject(held);

    internal static bool IsConditionallyEvaluated(IOperation held)
        => held.Parent switch {
            IConditionalOperation { Condition: var tested } => tested != held,
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr, RightOperand: var right } => right == held,
            ICoalesceOperation { WhenNull: var otherwise } => otherwise == held,
            ICoalesceAssignmentOperation { Value: var otherwise } => otherwise == held,
            IConditionalAccessOperation { WhenNotNull: var member } => member == held,
            ILoopOperation or ICatchClauseOperation or ISwitchCaseOperation or ISwitchExpressionArmOperation => true,
            _ => false,
        };

    private static bool InPlace(IOperation value)
        => ExplicitParent(value) switch {
            IConditionalAccessOperation access when SkipConversions(access.WhenNotNull) == value => InPlace(access),
            ISimpleAssignmentOperation assignment => assignment.Target is ILocalReferenceOperation or IDiscardOperation,
            IMethodReferenceOperation => false,
            IMemberReferenceOperation or IInvocationOperation or IConditionalAccessOperation or IArrayElementReferenceOperation or IVariableInitializerOperation
                or IExpressionStatementOperation or IUsingOperation or IIsPatternOperation or IIsNullOperation or IBinaryOperation => true,
            _ => false,
        };

    internal static bool IsCallerArgumentExpression(IOperation expression, INamedTypeSymbol? caller)
        => caller is not null && Iterate(expression, static held => held.Parent).Any(held => held.Parent switch {
            IArgumentOperation { Parameter: { } parameter, Parent: var call } => Captured(call, parameter.Name, caller),
            IInvocationOperation { Instance: { } receiver, TargetMethod: var method } call when receiver == held
                => Captured(call, method.ReducedFrom?.Parameters[0].Name ?? method.ContainingType.ExtensionParameter?.Name, caller),
            _ => false,
        });

    private static bool Captured(IOperation? call, string? name, INamedTypeSymbol caller)
        => name is not null && (call switch {
            IInvocationOperation invocation => invocation.Arguments,
            IObjectCreationOperation creation => creation.Arguments,
            IPropertyReferenceOperation indexer => indexer.Arguments,
            _ => [],
        }).Any(argument => argument is { ArgumentKind: ArgumentKind.DefaultValue, Parameter: { } parameter }
            && FindAttribute(parameter, caller)?.ConstructorArguments is [{ Value: string captured }]
            && string.Equals(name, captured, StringComparison.Ordinal));

    internal static bool IsCapturedAsSyntax(IOperation operation, CompilationStart host)
        => (host.Type(typeof(Expression<>)) is { } tree && FirstAncestor<IConversionOperation>(operation, cast => IsSame(cast.Type, tree)) is not null)
        || IsCallerArgumentExpression(operation, host.Type(typeof(CallerArgumentExpressionAttribute)));

    internal static IOperation SkipConversions(IOperation operation)
        => operation switch {
            IConversionOperation { IsImplicit: true, OperatorMethod: null, Operand: var operand } => SkipConversions(operand),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput }
                when FirstAncestor<IRecursivePatternOperation>(operation, static _ => true) is { } pattern && MatchedValue(pattern) is { } tested => SkipConversions(tested),
            _ => operation,
        };

    internal static IOperation? MatchedValue(IPatternOperation pattern)
        => Iterate<IOperation>(pattern, static held => held.Parent is IBinaryPatternOperation or INegatedPatternOperation ? held.Parent : null).Last().Parent switch {
            IIsPatternOperation test => test.Value,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => choice.Value,
            IPatternCaseClauseOperation { Parent: ISwitchCaseOperation { Parent: ISwitchOperation choice } } => choice.Value,
            IPropertySubpatternOperation part => part.Member,
            _ => null,
        };

    internal static bool AlwaysExits(IOperation? branch)
        => branch switch {
            IReturnOperation { IsImplicit: false } or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation } => true,
            IBlockOperation { Operations: [.., var last] } => AlwaysExits(last),
            { Syntax: FixedStatementSyntax pinned } when branch.ChildOperations.LastOrDefault() is { } body && body.Syntax == pinned.Statement => AlwaysExits(body),
            _ => false,
        };

    internal static bool IsNullConstant(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };

    internal static IAnonymousFunctionOperation? Lambda(IOperation value) => SkipConversions(value) is IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } ? function : null;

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
            var held => Variable(held),
        };

    internal static IEnumerable<IOperation> References(IOperation operation, ISymbol variable) => Root(operation).DescendantsAndSelf().Where(held => IsSame(Variable(held), variable));

    internal static IOperation? Argument(IInvocationOperation call, int ordinal) => call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal)?.Value;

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

    internal static IOperation? Receiver(IInvocationOperation call) => call.Instance ?? call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value;

    internal static bool HasNoArguments(IInvocationOperation call) => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static IOperation Root(IOperation operation) => Iterate(operation, static held => held.Parent).Last();

    internal static IOperation ContainingBody(IOperation operation)
        => Iterate(operation, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).LastOrDefault() ?? operation;

    internal static ITypeSymbol? EnclosingReturnType(IOperation site, CancellationToken token)
        => FirstAncestor<IOperation>(site, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => function.Symbol.ReturnType,
            ILocalFunctionOperation function => function.Symbol.ReturnType,
            _ => MemberType(site.SemanticModel?.GetEnclosingSymbol(site.Syntax.SpanStart, token)),
        };

    internal static IEnumerable<ISymbol> AssignedVariables(IOperation operation)
        => operation switch {
            IAssignmentOperation { Target: var target } => Assignees(target),
            IIncrementOrDecrementOperation { Target: var target } => Assignees(target),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out, Value: var target } => Assignees(target),
            IForEachLoopOperation { LoopControlVariable: not IVariableDeclaratorOperation and var target } => Assignees(target),
            IVariableDeclaratorOperation declarator when declarator.Initializer is not null || declarator.Parent is IForEachLoopOperation or ICatchClauseOperation
                => [declarator.Symbol],
            IDeclarationPatternOperation { DeclaredSymbol: { } local } => [local],
            IRecursivePatternOperation { DeclaredSymbol: { } local } => [local],
            IListPatternOperation { DeclaredSymbol: { } local } => [local],
            _ => [],
        };

    private static IEnumerable<ISymbol> Assignees(IOperation target)
        => target switch {
            ITupleOperation tuple => tuple.Elements.SelectMany(static element => Assignees(element)),
            IDeclarationExpressionOperation { Expression: var declared } => Assignees(declared),
            _ => Variable(target) is { } variable ? [variable] : [],
        };

    private static IOperation Assignee(IOperation reference) => Iterate(reference, static held => held.Parent is ITupleOperation or IDeclarationExpressionOperation ? held.Parent : null).Last();

    internal static bool IsWrite(IOperation reference)
        => Assignee(reference) is var target && target.Parent switch {
            IAssignmentOperation assignment => assignment.Target == target,
            IForEachLoopOperation loop => loop.LoopControlVariable == target,
            IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } => true,
            _ => false,
        };

    internal static bool IsWriteOnly(IOperation reference)
        => IsWrite(reference) && Assignee(reference).Parent is ISimpleAssignmentOperation or IDeconstructionAssignmentOperation or IForEachLoopOperation
            or IArgumentOperation { Parameter.RefKind: RefKind.Out };

    internal static bool IsSideEffectFree(IOperation operation)
        => operation switch { { ConstantValue.HasValue: true } or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation
                                  or IInstanceReferenceOperation or IAnonymousFunctionOperation => true,
            ILocalReferenceOperation local => local.Local.RefKind is RefKind.None,
            IParameterReferenceOperation parameter => parameter.Parameter.RefKind is RefKind.None,
            IFieldReferenceOperation { Field: { IsReadOnly: true, IsVolatile: false }, Instance: IInstanceReferenceOperation } => true,
            IDelegateCreationOperation creation => IsSideEffectFree(creation.Target),
            IMethodReferenceOperation reference => reference.Instance is null or IInstanceReferenceOperation,
            IConversionOperation { OperatorMethod: null, IsChecked: false, Conversion: { IsImplicit: true, IsUnion: false } } conversion => IsSideEffectFree(conversion.Operand),
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Operand: var operand } => IsSideEffectFree(operand),
            IBinaryOperation { OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder) } binary
                when binary.Type?.TypeKind is not TypeKind.Dynamic && binary.Type?.SpecialType is not (SpecialType.System_Decimal or SpecialType.System_String)
                => IsSideEffectFree(binary.LeftOperand) && IsSideEffectFree(binary.RightOperand),
            ICoalesceOperation { ValueConversion.IsIdentity: true } or ITupleOperation or IConditionalOperation => operation.ChildOperations.All(IsSideEffectFree),
            _ => false,
        };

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
            IPatternOperation pattern => Open(pattern),
            _ => false,
        };

    private static bool Open(IPatternOperation pattern)
        => pattern switch {
            IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.Or } either => Open(either.LeftPattern) || Open(either.RightPattern),
            IBinaryPatternOperation both => Open(both.LeftPattern) && Open(both.RightPattern),
            IRecursivePatternOperation recursive
                => Whole(recursive.MatchedType, recursive) && recursive.PropertySubpatterns.IsEmpty && recursive.DeconstructionSubpatterns.All(Open),
            IDiscardPatternOperation => true,
            IDeclarationPatternOperation declaration => Whole(declaration.MatchedType, declaration),
            ITypePatternOperation type => Whole(type.MatchedType, type),
            INegatedPatternOperation { Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: null } } } => true,
            _ => false,
        };

    private static bool Whole(ITypeSymbol? matched, IPatternOperation tested)
        => matched is null or { SpecialType: SpecialType.System_Object } || SymbolEqualityComparer.Default.Equals(matched, tested.InputType);

    internal static bool IsDerivedFrom(IOperation result, IOperation subject, ISymbol? bound = null)
        => SkipConversions(result) switch {
            IBlockOperation { Operations: [.., IReturnOperation last] } => IsDerivedFrom(last, subject, bound),
            IReturnOperation { ReturnedValue: { } value } => IsDerivedFrom(value, subject, bound),
            IInvocationOperation call when !call.TargetMethod.ReturnsVoid
                => (call.Instance is { } instance && IsDerivedFrom(instance, subject, bound)) || call.Arguments.Any(argument => IsDerivedFrom(argument.Value, subject, bound)),
            IObjectCreationOperation made => made.Arguments.Any(argument => IsDerivedFrom(argument.Value, subject, bound)),
            IConversionOperation conversion => IsDerivedFrom(conversion.Operand, subject, bound),
            var value => IsSameValue(value, subject) || IsSame(Variable(value), bound),
        };

    internal static bool IsSameValue(IOperation? left, IOperation? right)
        => (left, right) switch {
            (ILocalReferenceOperation { Local: { RefKind: RefKind.None } first }, ILocalReferenceOperation second) => IsSame(first, second.Local),
            (IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } first }, IParameterReferenceOperation second) => IsSame(first, second.Parameter),
            (IFieldReferenceOperation { Field: { IsReadOnly: true } first, Instance: var receiver }, IFieldReferenceOperation second)
                => SymbolEqualityComparer.Default.Equals(first, second.Field) && IsSameValue(receiver, second.Instance),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } first,
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } second)
                => SymbolEqualityComparer.Default.Equals(first.Type, second.Type),
            (null, null) => true,
            _ => false,
        };
}
