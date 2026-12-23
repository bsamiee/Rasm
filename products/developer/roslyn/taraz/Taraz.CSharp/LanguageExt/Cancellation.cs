using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.Semantics;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CancellationRule() : CompilationStartAnalyzer(Descriptors.EarlyRun, Descriptors.RecoveredCancellation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        // --- [ENVIRONMENTS]

        INamedTypeSymbol? tokenType = host.Type(typeof(CancellationToken));
        INamedTypeSymbol? source = host.Type(typeof(CancellationTokenSource));
        ISymbol? noToken = tokenType?.GetMembers(nameof(CancellationToken.None)).SingleOrDefault();
        ImmutableArray<INamedTypeSymbol> envSources = [
            .. new[] { host.Type("T:LanguageExt.Resources"), tokenType, source }.OfType<INamedTypeSymbol>(),
        ];
        bool IsLiveValue(IOperation origin)
            => !IsNullConstant(origin) && !IsSame(TargetSymbol(origin), noToken)
            && origin is not (IDefaultValueOperation or IObjectCreationOperation { Arguments.IsEmpty: true })
            && !(origin is IObjectCreationOperation { Type: var type, Arguments: [{ Value.ConstantValue.Value: false }] } && IsSame(type, tokenType));
        ImmutableArray<IOperation> Environments(IInvocationOperation run, DataFlow flow)
            => [.. run.Arguments.Where(argument => argument is { ArgumentKind: not ArgumentKind.DefaultValue, Parameter.Type: var type }
                && (IsSame(type, package.EnvIO) || IsSame(type, tokenType))).SelectMany(argument => flow.ReachingDefinitions(argument.Value))];
        bool SuppliesEnvironment(IOperation origin, DataFlow flow)
            => IsLiveValue(origin) && (origin is not IInvocationOperation factory || !IsOneOf(factory.TargetMethod, package.EnvIOFactories)
                || factory.Arguments.Any(argument => argument.ArgumentKind is not ArgumentKind.DefaultValue
                    && IsOneOf(argument.Parameter?.Type, envSources) && flow.ReachingDefinitions(argument.Value).Any(IsLiveValue)));
        IInvocationOperation? EnclosingStep(IOperation run)
            => CallGraph.EnclosingFunction(run) is IAnonymousFunctionOperation function && DeclaredOperations.DelegateArgument(function) is { Parent: IInvocationOperation step }
                ? package.IsEffect(step.TargetMethod.ContainingType) || package.IsEffect(Receiver(step)?.Type)
                    || (InAssemblyOf(step.TargetMethod, package.Prelude) && package.IsEffect(step.Type)) ? step
                    : package.IsResult(Receiver(step)?.Type) ? EnclosingStep(step)
                    : null
                : null;

        ISymbol? cancelled = host.Members("F:LanguageExt.Common.Errors.Cancelled").FirstOrDefault();
        return [
            new AnalyzerAction.MemberReference(package.Runs, (operation, analysis) =>
                operation is IInvocationOperation run && EnclosingStep(run) is { } step
                && host.Flow(run, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && !Environments(run, flow).Any(origin => SuppliesEnvironment(origin, flow))
                    ? [Diagnostic.Create(Descriptors.EarlyRun, run.Syntax.GetLocation(), run.Syntax, DisplayName(step.TargetMethod))]
                    : []),
            .. cancelled is null || package.Expected is null ? [] : Recoveries(host, package, cancelled),
        ];
    }

    private static IEnumerable<AnalyzerAction> Recoveries(CompilationStart host, LanguageExtSymbols package, ISymbol cancelled) {
        ISymbol? isExpected = host.Members("P:LanguageExt.Common.Error.IsExpected").FirstOrDefault();
        ISymbol? isExceptional = host.Members("P:LanguageExt.Common.Error.IsExceptional").FirstOrDefault();
        ISymbol? code = host.Members("P:LanguageExt.Common.Error.Code").FirstOrDefault();
        ISymbol? unitIO = host.Members("F:LanguageExt.Prelude.unitIO").FirstOrDefault();
        ImmutableArray<ISymbol> exceptionTests = host.Members("O:LanguageExt.Common.Error.HasException");
        ImmutableArray<ISymbol> typeTests = host.Members("O:LanguageExt.Common.Error.IsType");
        ImmutableArray<ISymbol> errorTests = host.Members("O:LanguageExt.Common.Error.Is", "O:LanguageExt.Common.Error.HasCode");
        ImmutableArray<ISymbol> recoveries = host.Members(
            "O:LanguageExt.Prelude.catch", "O:LanguageExt.Prelude.catchOf", "O:LanguageExt.Prelude.catchOfFold", "O:LanguageExt.Prelude.expected",
            "O:LanguageExt.Prelude.expectedOf", "O:LanguageExt.Prelude.expectedFold", "O:LanguageExt.Prelude.expectedOfFold",
            "O:LanguageExt.FallibleExtensions.Catch", "O:LanguageExt.FallibleExtensions.CatchIO", "O:LanguageExt.FallibleExtensionsE.Catch",
            "O:LanguageExt.IO`1.Catch", "O:LanguageExt.IO`1.IfFail", "O:LanguageExt.Eff`1.IfFail", "O:LanguageExt.Eff`1.IfFailEff",
            "O:LanguageExt.Eff`2.IfFail", "O:LanguageExt.Eff`2.IfFailEff", "O:LanguageExt.Fin`1.IfFail");
        ImmutableArray<ISymbol> failures = host.Members(
            "O:LanguageExt.IO.fail", "O:LanguageExt.Fin.Fail", "O:LanguageExt.Try.Fail", "O:LanguageExt.Eff.Fail", "O:LanguageExt.Eff`1.Fail", "O:LanguageExt.Eff`2.Fail",
            "O:LanguageExt.Prelude.Fail", "O:LanguageExt.Prelude.fail", "O:LanguageExt.Prelude.error", "O:LanguageExt.Prelude.FailEff", "O:LanguageExt.Prelude.FinFail",
            "O:LanguageExt.Prelude.raise", "O:LanguageExt.Traits.Fallible.fail", "O:LanguageExt.Traits.Fallible.error", "O:LanguageExt.Common.Error.Throw",
            "M:LanguageExt.Fin`1.Fail.#ctor(LanguageExt.Common.Error)");
        object? cancelledCode = host.Members("F:LanguageExt.Common.ErrorCodes.Cancelled").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;
        static bool IsMember(ISymbol symbol, ISymbol? member) => OverriddenMembersAndSelf(symbol).Any(declaration => IsSame(declaration, member));
        static bool IsHandledError(IOperation? value, IParameterSymbol? error) => value is not null && IsSame(Variable(SkipConversions(value)), error);

        // --- [CONDITIONS]

        bool? AcceptsExpected(ITypeSymbol? type) => type is INamedTypeSymbol named ? InheritsFrom(package.Expected, named) : null;
        bool? ExpectedFlag(ISymbol property) => IsMember(property, isExpected) ? true : IsMember(property, isExceptional) ? false : null;
        bool? IsCancelled(IOperation value)
            => SkipConversions(value) switch {
                IFieldReferenceOperation { Field: var field } when IsSame(field.ContainingType, cancelled.ContainingType) => IsSame(field, cancelled),
                IPropertyReferenceOperation { Instance: { } error, Property: var property } when IsMember(property, code) => IsCancelled(error),
                { ConstantValue: { HasValue: true, Value: int constant } } => Equals(constant, cancelledCode),
                _ => null,
            };
        bool? MatchesFlag(IPropertySubpatternOperation part)
            => part is {
                Member: IPropertyReferenceOperation { Property: var property }, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool flag } },
            } ? ExpectedFlag(property) ^ !flag : null;
        bool? MatchesCancelled(IPatternOperation pattern)
            => TypePatterns.Matches(pattern, part => part switch {
                IRecursivePatternOperation { DeconstructionSubpatterns.IsEmpty: true } recursive
                    => recursive.PropertySubpatterns.Aggregate(AcceptsExpected(recursive.MatchedType), (matches, item) => matches & MatchesFlag(item)),
                ITypePatternOperation or IDeclarationPatternOperation => AcceptsExpected(TypePatterns.MatchedType(part)),
                _ => null,
            });
        bool? AcceptsCancelled(IOperation test, IParameterSymbol? error) {
            bool IsErrorOrCode(IOperation operand)
                => IsHandledError(operand, error)
                || (SkipConversions(operand) is IPropertyReferenceOperation { Property: var property, Instance: var owner } && IsMember(property, code) && IsHandledError(owner, error));
            return test switch {
                IPropertyReferenceOperation { Property: var property, Instance: var owner } when IsHandledError(owner, error) => ExpectedFlag(property),
                IIsTypeOperation type when IsHandledError(type.ValueOperand, error) => AcceptsExpected(type.TypeOperand),
                IIsPatternOperation match when IsHandledError(match.Value, error) => MatchesCancelled(match.Pattern),
                IInvocationOperation { TargetMethod: var method } call when IsHandledError(call.Instance, error) => (method.TypeArguments, call.Arguments) switch {
                    _ when IsOneOf(method, exceptionTests) => false,
                    ([var type], _) when IsOneOf(method, typeTests) => AcceptsExpected(type),
                    (_, [{ Value: var other }]) when IsOneOf(method, errorTests) => IsCancelled(other),
                    _ => null,
                },
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } equality
                    when IsErrorOrCode(left) || IsErrorOrCode(right) => IsCancelled(IsErrorOrCode(left) ? right : left) ^ equality.OperatorKind is BinaryOperatorKind.NotEquals,
                _ => null,
            };
        }

        bool CanBeCancelled(IOperation condition, bool outcome, IParameterSymbol? error)
            => SkipConversions(condition) switch {
                { ConstantValue: { HasValue: true, Value: bool constant } } => constant == outcome,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => CanBeCancelled(operand, !outcome, error),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var combining, LeftOperand: var left, RightOperand: var right,
                } => outcome == (combining is BinaryOperatorKind.ConditionalAnd)
                    ? CanBeCancelled(left, outcome, error) && CanBeCancelled(right, outcome, error)
                    : CanBeCancelled(left, outcome, error) || CanBeCancelled(right, outcome, error),
                var test => AcceptsCancelled(test, error) is { } accepts ? accepts == outcome : !test.DescendantsAndSelf().Any(operand => IsHandledError(operand, error)),
            };
        bool TestsExpected(IOperation condition, IParameterSymbol error)
            => condition.DescendantsAndSelf(static part => part is not (IAnonymousFunctionOperation or ILocalFunctionOperation or INameOfOperation)).Any(test => test switch {
                IPropertyReferenceOperation { Property: var property, Instance: var owner } => ExpectedFlag(property) is not null && IsHandledError(owner, error),
                IIsTypeOperation type => IsSame(type.TypeOperand, package.Expected) && IsHandledError(type.ValueOperand, error),
                IIsPatternOperation pattern => IsHandledError(pattern.Value, error) && pattern.Pattern.DescendantsAndSelf().Any(part => part switch {
                    IPropertyReferenceOperation { Property: var property } => ExpectedFlag(property) is not null,
                    IPatternOperation { NarrowedType: var type } => IsSame(type, package.Expected),
                    _ => false,
                }),
                IInvocationOperation { TargetMethod: { TypeArguments: [var type] } method, Instance: var owner }
                    => IsOneOf(method, typeTests) && IsSame(type, package.Expected) && IsHandledError(owner, error),
                _ => false,
            });

        // --- [HANDLERS]

        bool Fails(IOperation result)
            => result.DescendantsAndSelf().Any(operation => operation is IThrowOperation
                || (TargetSymbol(operation) is { } member && (IsOneOf(member, failures) || IsSame(member, cancelled)))
                || (operation is IConversionOperation { OperatorMethod: not null, Operand.Type: var source, Type: var target } && package.IsKind(target)
                    && InheritsFrom(source, package.Error)));
        bool ReturnsValue(IOperation result, IParameterSymbol? error)
            => !Fails(result)
            && !result.DescendantsAndSelf().Any(operation => (operation.Type?.SpecialType is SpecialType.System_Boolean ? operation : SwitchArms(operation)?.Subject) is { } tested
                && tested.DescendantsAndSelf().Any(operand => IsHandledError(operand, error)))
            && (result is IBlockOperation block ? SingleOperation(block) : result) is var returned
            && !result.DescendantsAndSelf().OfType<IInvocationOperation>().Any(call => IsInSource(call.TargetMethod) && (call == returned || package.IsKind(call.Type))
                && (IsHandledError(call.Instance, error) || call.Arguments.Any(argument => IsHandledError(argument.Value, error))));
        static IMethodSymbol? DelegateSignature(IArgumentOperation argument)
            => argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol type ? type.DelegateInvokeMethod : null;
        (IParameterSymbol? Error, IBlockOperation Body)? Function(IOperation value, DataFlow flow, CancellationToken token)
            => flow.ReachingDefinitions(value) switch {
                [IAnonymousFunctionOperation function] => (function.Symbol.Parameters.FirstOrDefault(), function.Body),
                [IMethodReferenceOperation { Method.OriginalDefinition: var method }] when IsNonVirtual(method)
                    && DeclaredOperations.Block(host.Declaration(method, token)) is { } body => (method.Parameters.FirstOrDefault(), body),
                _ => null,
            };
        bool HasEffect(ITypeSymbol? type) => package.IsEffect(type) || (type is INamedTypeSymbol named && named.TypeArguments.Any(HasEffect));
        bool Recovers(IArgumentOperation recovery, DataFlow flow, CancellationToken token)
            => DelegateSignature(recovery) is { } handler
                ? !package.IsFailure(handler.ReturnType) && Function(recovery.Value, flow, token) is (var error, var body) && ReturnsValue(body, error)
            : recovery.Parameter?.Type is { } parameterType && !package.IsKind(parameterType) && !package.IsFailure(parameterType)
                ? ReturnsValue(recovery.Value, error: null)
            : flow.ReachingDefinitions(recovery.Value) is { IsEmpty: false } origins && origins.All(origin
                => IsSame(TargetSymbol(origin), unitIO) || (Variable(origin) is null && origin is not IMemberReferenceOperation && ReturnsValue(origin, error: null)));
        bool CanRunCancelled(IInvocationOperation call, DataFlow flow)
            => HasEffect(call.TargetMethod.ContainingType) || call.TargetMethod.TypeArguments.Any(HasEffect)
            || (Receiver(call) is { } source
                && flow.ReachingDefinitions(source, static origin => origin is IAwaitOperation awaited ? awaited.Operation : null)
                    .Any(origin => IsOneOf(TargetSymbol(origin), package.Runs)));
        (SyntaxNode Site, SyntaxNode Test, string Error)? RecoveredTest(IInvocationOperation call, DataFlow flow, CancellationToken token) {
            ImmutableArray<IArgumentOperation> arguments = [
                .. call.Arguments.Where(argument => argument.ArgumentKind is not ArgumentKind.DefaultValue && !(call.TargetMethod.IsExtensionMethod && argument.Parameter?.Ordinal is 0))
                    .OrderBy(static argument => argument.Parameter?.Ordinal),
            ];
            IArgumentOperation? predicate = arguments.FirstOrDefault(static argument => DelegateSignature(argument) is { ReturnType.SpecialType: SpecialType.System_Boolean });
            return (predicate, arguments.RemoveAll(argument => argument == predicate)) switch {
                ( { Value: var test }, [.., var recovery]) when Function(test, flow, token) is ( { Name: var name } error, var body) && SingleOperation(body) is { } condition
                    && TestsExpected(condition, error) && CanBeCancelled(condition, outcome: true, error) && Recovers(recovery, flow, token) => (test.Syntax, condition.Syntax, name),
                (null, [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var accepted }] } } recovery])
                    when IsSame(accepted, package.Expected) && Recovers(recovery, flow, token) => (call.Syntax, call.Syntax, "error"),
                (null, [{ Value: var handler }]) when Function(handler, flow, token) is ( { Name: var name } error, var body)
                    && SingleOperation(body) is IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse } && TestsExpected(condition, error)
                    && ((CanBeCancelled(condition, outcome: true, error) && ReturnsValue(whenTrue, error) && Fails(whenFalse))
                        || (CanBeCancelled(condition, outcome: false, error) && ReturnsValue(whenFalse, error) && Fails(whenTrue))) => (handler.Syntax, condition.Syntax, name),
                _ => null,
            };
        }

        return [
            new AnalyzerAction.MemberReference(recoveries, (operation, analysis) =>
                operation is IInvocationOperation call && !IsCapturedAsSyntax(call, host)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && CanRunCancelled(call, flow)
                && RecoveredTest(call, flow, analysis.CancellationToken) is (var site, var test, var error)
                    ? [Diagnostic.Create(Descriptors.RecoveredCancellation, site.GetLocation(), test, error)]
                    : []),
        ];
    }
}
