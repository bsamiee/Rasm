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

    internal static Location Named(IOperation operation)
        => operation.Syntax is InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access } syntax
            ? Location.Create(syntax.SyntaxTree, TextSpan.FromBounds(access.Name.SpanStart, syntax.Span.End))
            : operation.Syntax.GetLocation();

    // --- [OPERATIONS]

    internal static T? Ancestor<T>(IOperation operation, Func<T, bool> wanted) where T : class, IOperation
        => Chain(operation.Parent, static held => held.Parent).OfType<T>().FirstOrDefault(wanted);

    internal static bool Inside<T>(IOperation operation) where T : class, IOperation => Ancestor<T>(operation, static _ => true) is not null;

    internal static IOperation? Consumer(IOperation operation)
        => Chain(operation.Parent, static held => held.Parent).FirstOrDefault(static held => held is not IConversionOperation { IsImplicit: true, OperatorMethod: null });

    internal static ImmutableArray<IOperation> Used(IOperation value)
        => Consumer(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation { Symbol: { RefKind: RefKind.None } local } }
                => [.. References(value, local).Where(static read => !Inside<INameOfOperation>(read))],
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation { Property: var range } stored, Parent: IAnonymousObjectCreationOperation { IsImplicit: true } row }
                when Ancestor<ITranslatedQueryOperation>(row, static _ => true) is { } query
                => [
                    .. query.Descendants().OfType<IPropertyReferenceOperation>()
                        .Where(read => read != stored && SymbolEqualityComparer.Default.Equals(read.Property, range) && !Inside<INameOfOperation>(read)),
                ],
            _ => [value],
        };

    internal static IPropertyReferenceOperation? Part(IOperation value)
        => Chain(value, static held => held.Parent is IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } ? held.Parent : null).Last() switch {
            { Parent: IPropertyReferenceOperation { Instance: var instance } part } held when instance == held => part,
            { Parent: IConditionalAccessOperation { Operation: var receiver, WhenNotNull: var rest } } held when receiver == held
                => rest.DescendantsAndSelf().OfType<IConditionalAccessInstanceOperation>().FirstOrDefault()?.Parent as IPropertyReferenceOperation,
            _ => null,
        };

    internal static bool Discarded(IInvocationOperation call)
        => Consumer(Chain<IOperation>(call, static held => Consumer(held) is IConditionalAccessOperation access && Stripped(access.WhenNotNull) == held ? access : null).Last())
            is IExpressionStatementOperation or ISimpleAssignmentOperation { Target: IDiscardOperation or IParameterReferenceOperation { Parameter.IsDiscard: true } };

    internal static bool Handed(IOperation held, Func<IOperation, bool> subject)
        => held is IAnonymousFunctionOperation function ? function.Body.Descendants().Any(subject) : !InPlace(held) && subject(held);

    internal static bool Conditional(IOperation held)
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
        => Consumer(value) switch {
            IConditionalAccessOperation access when Stripped(access.WhenNotNull) == value => InPlace(access),
            ISimpleAssignmentOperation assignment => assignment.Target is ILocalReferenceOperation or IDiscardOperation,
            IMethodReferenceOperation => false,
            IMemberReferenceOperation or IInvocationOperation or IConditionalAccessOperation or IArrayElementReferenceOperation or IVariableInitializerOperation
                or IExpressionStatementOperation or IUsingOperation or IIsPatternOperation or IIsNullOperation or IBinaryOperation => true,
            _ => false,
        };

    internal static bool CapturesText(IOperation expression, INamedTypeSymbol? caller)
        => caller is not null && Chain(expression, static held => held.Parent).Any(held => held.Parent switch {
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
            && Marked(parameter, caller)?.ConstructorArguments is [{ Value: string captured }]
            && string.Equals(name, captured, StringComparison.Ordinal));

    internal static bool Quoted(IOperation operation, CompilationStart host)
        => (host.Type(typeof(Expression<>)) is { } tree && Ancestor<IConversionOperation>(operation, cast => Same(cast.Type, tree)) is not null)
        || CapturesText(operation, host.Type(typeof(CallerArgumentExpressionAttribute)));

    internal static IOperation Stripped(IOperation operation)
        => operation switch {
            IConversionOperation { IsImplicit: true, OperatorMethod: null, Operand: var operand } => Stripped(operand),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput }
                when Ancestor<IRecursivePatternOperation>(operation, static _ => true) is { } pattern && Examined(pattern) is { } tested => Stripped(tested),
            _ => operation,
        };

    internal static IOperation? Examined(IPatternOperation pattern)
        => Chain<IOperation>(pattern, static held => held.Parent is IBinaryPatternOperation or INegatedPatternOperation ? held.Parent : null).Last().Parent switch {
            IIsPatternOperation test => test.Value,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice } => choice.Value,
            IPatternCaseClauseOperation { Parent: ISwitchCaseOperation { Parent: ISwitchOperation choice } } => choice.Value,
            IPropertySubpatternOperation part => part.Member,
            _ => null,
        };

    internal static bool Exits(IOperation? branch)
        => branch switch {
            IReturnOperation { IsImplicit: false } or IThrowOperation or IBranchOperation or IExpressionStatementOperation { Operation: IThrowOperation } => true,
            IBlockOperation { Operations: [.., var last] } => Exits(last),
            { Syntax: FixedStatementSyntax pinned } when branch.ChildOperations.LastOrDefault() is { } body && body.Syntax == pinned.Statement => Exits(body),
            _ => false,
        };

    internal static bool Null(IOperation value) => value.ConstantValue is { HasValue: true, Value: null };

    internal static IAnonymousFunctionOperation? Lambda(IOperation value)
        => Stripped(value) is IDelegateCreationOperation { Target: IAnonymousFunctionOperation function } ? function : null;

    internal static ISymbol? Variable(IOperation reference)
        => reference switch {
            IParameterReferenceOperation parameter => parameter.Parameter,
            ILocalReferenceOperation local => local.Local,
            _ => null,
        };

    internal static ISymbol? Holder(IOperation value)
        => Stripped(value) switch {
            IFieldReferenceOperation reference => reference.Field,
            IPropertyReferenceOperation reference => reference.Property,
            var held => Variable(held),
        };

    internal static IEnumerable<IOperation> References(IOperation operation, ISymbol variable)
        => Root(operation).DescendantsAndSelf().Where(held => Same(Variable(held), variable));

    internal static IOperation? Argument(IInvocationOperation call, int ordinal) => call.Arguments.FirstOrDefault(argument => argument.Parameter?.Ordinal == ordinal)?.Value;

    internal static IOperation? Sole(IBlockOperation body)
        => body.Operations switch {
            [var step, ..] steps when steps.Length is 1 || steps is [_, IReturnOperation { ReturnedValue: null, IsImplicit: true }] => step switch {
                IReturnOperation { ReturnedValue: { } returned } => Stripped(returned),
                IExpressionStatementOperation statement => Stripped(statement.Operation),
                IReturnOperation { IsImplicit: true } => null,
                _ => step,
            },
            _ => null,
        };

    internal static IOperation? Receiver(IInvocationOperation call)
        => call.Instance ?? call.Arguments.FirstOrDefault(static argument => argument.Parameter?.Ordinal is 0)?.Value;

    internal static bool Parameterless(IInvocationOperation call)
        => (call.Instance is not null || call.TargetMethod.IsExtensionMethod) && call.Arguments.Length == (call.Instance is null ? 1 : 0);

    internal static IOperation Root(IOperation operation) => Chain(operation, static held => held.Parent).Last();

    internal static IOperation Extent(IOperation operation)
        => Chain(operation, static held => held.Parent).TakeWhile(static held => held is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).LastOrDefault() ?? operation;

    internal static ITypeSymbol? Returning(IOperation site, CancellationToken token)
        => Ancestor<IOperation>(site, static held => held is IAnonymousFunctionOperation or ILocalFunctionOperation) switch {
            IAnonymousFunctionOperation function => function.Symbol.ReturnType,
            ILocalFunctionOperation function => function.Symbol.ReturnType,
            _ => Typed(site.SemanticModel?.GetEnclosingSymbol(site.Syntax.SpanStart, token)),
        };

    internal static IEnumerable<ISymbol> Assigned(IOperation operation)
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

    private static IOperation Assignee(IOperation reference)
        => Chain(reference, static held => held.Parent is ITupleOperation or IDeclarationExpressionOperation ? held.Parent : null).Last();

    internal static bool Written(IOperation reference)
        => Assignee(reference) is var target && target.Parent switch {
            IAssignmentOperation assignment => assignment.Target == target,
            IForEachLoopOperation loop => loop.LoopControlVariable == target,
            IIncrementOrDecrementOperation or IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out } => true,
            _ => false,
        };

    internal static bool Overwritten(IOperation reference)
        => Written(reference) && Assignee(reference).Parent is ISimpleAssignmentOperation or IDeconstructionAssignmentOperation or IForEachLoopOperation
            or IArgumentOperation { Parameter.RefKind: RefKind.Out };

    internal static bool Pure(IOperation operation)
        => operation switch { { ConstantValue.HasValue: true } or IDefaultValueOperation or ITypeOfOperation or ISizeOfOperation or INameOfOperation
                                  or IInstanceReferenceOperation or IAnonymousFunctionOperation => true,
            ILocalReferenceOperation local => local.Local.RefKind is RefKind.None,
            IParameterReferenceOperation parameter => parameter.Parameter.RefKind is RefKind.None,
            IFieldReferenceOperation { Field: { IsReadOnly: true, IsVolatile: false }, Instance: IInstanceReferenceOperation } => true,
            IDelegateCreationOperation creation => Pure(creation.Target),
            IMethodReferenceOperation reference => reference.Instance is null or IInstanceReferenceOperation,
            IConversionOperation { OperatorMethod: null, IsChecked: false, Conversion: { IsImplicit: true, IsUnion: false } } conversion => Pure(conversion.Operand),
            IUnaryOperation { OperatorMethod: null, IsChecked: false, Operand: var operand } => Pure(operand),
            IBinaryOperation { OperatorMethod: null, IsChecked: false, OperatorKind: not (BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder) } binary
                when binary.Type?.TypeKind is not TypeKind.Dynamic && binary.Type?.SpecialType is not (SpecialType.System_Decimal or SpecialType.System_String)
                => Pure(binary.LeftOperand) && Pure(binary.RightOperand),
            ICoalesceOperation { ValueConversion.IsIdentity: true } or ITupleOperation or IConditionalOperation => operation.ChildOperations.All(Pure),
            _ => false,
        };

    internal static ISymbol? Target(IOperation operation)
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

    internal static (IOperation Subject, ImmutableArray<(IOperation Arm, IOperation? Test, IOperation? Guard)> Arms)? Dispatch(IOperation operation)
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

    internal static bool CatchesAll(IOperation? test, IOperation? guard)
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

    internal static bool Projects(IOperation result, IOperation subject, ISymbol? bound = null)
        => Stripped(result) switch {
            IBlockOperation { Operations: [.., IReturnOperation last] } => Projects(last, subject, bound),
            IReturnOperation { ReturnedValue: { } value } => Projects(value, subject, bound),
            IInvocationOperation call when !call.TargetMethod.ReturnsVoid
                => (call.Instance is { } instance && Projects(instance, subject, bound)) || call.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IObjectCreationOperation made => made.Arguments.Any(argument => Projects(argument.Value, subject, bound)),
            IConversionOperation conversion => Projects(conversion.Operand, subject, bound),
            var value => SameValue(value, subject) || Same(Variable(value), bound),
        };

    internal static bool SameValue(IOperation? left, IOperation? right)
        => (left, right) switch {
            (ILocalReferenceOperation { Local: { RefKind: RefKind.None } first }, ILocalReferenceOperation second) => Same(first, second.Local),
            (IParameterReferenceOperation { Parameter: { RefKind: RefKind.None } first }, IParameterReferenceOperation second) => Same(first, second.Parameter),
            (IFieldReferenceOperation { Field: { IsReadOnly: true } first, Instance: var receiver }, IFieldReferenceOperation second)
                => SymbolEqualityComparer.Default.Equals(first, second.Field) && SameValue(receiver, second.Instance),
            (IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } first,
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance } second)
                => SymbolEqualityComparer.Default.Equals(first.Type, second.Type),
            (null, null) => true,
            _ => false,
        };
}
