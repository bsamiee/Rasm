using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.CSharp.LanguageExt;

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CatchPredicateRule() : CompilationStartAnalyzer(Descriptors.CatchPredicate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        static bool Testing(ITypeSymbol? type) => type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean };
        IMethodSymbol? recovery = package.Handlers.OfType<IMethodSymbol>().FirstOrDefault(method
            => method is { Arity: 2, Parameters: [{ Type: var tested }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var handled } }] }
            && Testing(tested) && Same(handled, package.Kind));
        ImmutableArray<IMethodSymbol> caught = [.. package.Catches.OfType<IMethodSymbol>()
            .Where(static method => method.Parameters.Any(static parameter => Testing(parameter.Type)))];
        ImmutableArray<ISymbol> suspended = [
            .. package.Suspensions,
            .. package.Lifts.OfType<IMethodSymbol>().Where(static method => method.Parameters.Any(static parameter => parameter.Type.TypeKind is TypeKind.Delegate)),
        ];
        ImmutableArray<ISymbol> recoveries = package.Alternatives;
        bool Recovering(IParameterSymbol? parameter)
            => parameter?.OriginalDefinition.Type is INamedTypeSymbol type
            && (Same(type, package.IO) || (type.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned && (Same(returned, package.IO) || Same(returned, package.Kind))));
        IEnumerable<IOperation> Handlers(IOperation end)
            => end is IInvocationOperation call && Among(call.TargetMethod, recoveries)
                ? call.Arguments.Where(argument => Recovering(argument.Parameter)).Select(static argument => argument.Value)
                : [];
        IOperation? Moved(IOperation held)
            => held switch {
                IAnonymousFunctionOperation function => Sole(function.Body),
                IInvocationOperation call when Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries) => null,
                IInvocationOperation { Instance: { } receiver } call when Same(call.TargetMethod.ContainingType, package.IO) => receiver,
                _ => package.Narrowed(held),
            };
        bool Deferred(IOperation end)
            => end switch {
                IConversionOperation { OperatorMethod.ContainingType: { } owner } => Same(owner, package.IO),
                IInvocationOperation call => Among(call.TargetMethod, suspended) || Among(call.TargetMethod, recoveries),
                _ => false,
            };
        return recovery is null || caught.IsEmpty ? [] : [new AnalyzerAction.MemberReference([.. caught], (found, analysis) => {
            if (found is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access },
                    Instance: { } source,
                    SemanticModel: { } model,
                } call
                && !Quoted(call, host) && call.Arguments.Length == recovery.Parameters.Length
                && call.Arguments.All(argument => argument.Parameter is { Ordinal: var ordinal } && ordinal < recovery.Parameters.Length)
                && call.Arguments.FirstOrDefault(static argument => Testing(argument.Parameter?.Type)) is { Value: var predicate }
                && !(Lambda(predicate) is { } function && Sole(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && Reached(flow.ReachingDefinitions(source, Moved), end => Handlers(end).SelectMany(handler => flow.ReachingDefinitions(handler, Moved))).Any(end => !Deferred(end))
                && call.Arguments.Where(static argument => argument.ArgumentKind is not ArgumentKind.DefaultValue)
                    .OrderBy(static argument => argument.Syntax.SpanStart)
                    .Join(recovery.Parameters, static argument => argument.Parameter?.Ordinal, static parameter => parameter.Ordinal,
                        static (argument, parameter) => (argument, parameter)) is var passed)
                analysis.ReportDiagnostic(Descriptors.CatchPredicate.With(
                    call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{access.Expression} | {recovery}({passed:,})")], analysis.CancellationToken));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorTypeTestRule() : CompilationStartAnalyzer(Descriptors.ErrorTypeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ISymbol? runtime = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        ISymbol? display = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<ISymbol> names = host.Members("P:System.Reflection.MemberInfo.Name", "P:System.Type.FullName");
        ImmutableArray<ISymbol> counts = host.Members("P:LanguageExt.Common.Error.Count");
        ImmutableArray<ISymbol> codes = host.Members("P:LanguageExt.Common.Error.Code");
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        object? aggregate = host.Members("F:LanguageExt.Common.ErrorCodes.ManyErrors").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;
        bool Shown(IInvocationOperation call)
            => Consumer(call) switch {
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method } => Stripped(receiver) == call && Overridden(method).Any(held => Same(held, display)),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    => Stripped(receiver) == call && Overridden(property).Any(held => Among(held, names)),
                IInterpolationOperation or IArgumentOperation { Parent: IInvocationOperation { Parent: IInterpolatedStringAppendOperation } } => true,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                _ => false,
            };
        bool IsError(IOperation value) => Same(value.Type, package.Error);
        bool Many(ITypeSymbol? type) => Bases(type).Any(held => Same(held, package.ManyErrors));
        bool Case(ITypeSymbol? type) => !Many(type) && Bases(type).Skip(1).Any(held => Same(held, package.Error));
        static IOperation? Owner(IOperation read, ImmutableArray<ISymbol> members)
            => Target(read) is { } member && Overridden(member).Any(held => Among(held, members))
                ? (read as IInvocationOperation)?.Instance ?? (read as IMemberReferenceOperation)?.Instance
                : null;
        IOperation? Whole(IOperation part) => Owner(part, package.Parts);
        bool Leaf(IOperation origin)
            => origin is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback }
                ? Ancestor<IAnonymousFunctionOperation>(origin, held => Same(held.Symbol, callback))
                        is { Parent: IDelegateCreationOperation { Parent: IArgumentOperation { Parent: IInvocationOperation { TargetMethod: var visitor } } } }
                    && Overridden(visitor).Any(held => Among(held, package.Leaves))
                : Case(origin.Type) || (Target(origin) is IMethodSymbol { Parameters: var given } made
                    && (Among(made, package.Errors) || (made.MethodKind is MethodKind.Conversion && Same(made.ContainingType, package.Error)))
                    && !(given is [{ Type: var only }] && Bases(only).Any(held => Same(held, exception))));
        static bool Bounded(BinaryOperatorKind kind, object? bound, bool outcome)
            => bound is int limit && outcome == (kind is BinaryOperatorKind.Equals or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual)
                && limit < (kind is BinaryOperatorKind.LessThan or BinaryOperatorKind.GreaterThanOrEqual ? 3 : 2);
        bool Single(IPatternOperation pattern, bool outcome)
            => pattern switch {
                INegatedPatternOperation negated => Single(negated.Pattern, !outcome),
                IBinaryPatternOperation { OperatorKind: var joined, LeftPattern: var left, RightPattern: var right } => outcome == (joined is BinaryOperatorKind.And)
                    ? Single(left, outcome) || Single(right, outcome)
                    : Single(left, outcome) && Single(right, outcome),
                IConstantPatternOperation constant => Bounded(BinaryOperatorKind.Equals, constant.Value.ConstantValue.Value, outcome),
                IRelationalPatternOperation relation => Bounded(relation.OperatorKind, relation.Value.ConstantValue.Value, outcome),
                ITypePatternOperation { MatchedType: var type } => !outcome && Many(type),
                IDeclarationPatternOperation { MatchedType: var type } => !outcome && Many(type),
                IRecursivePatternOperation { MatchedType: var type, PropertySubpatterns: var parts, DeconstructionSubpatterns: var positions } => outcome
                    ? parts.Any(part => Owner(part.Member, counts) is not null && Single(part.Pattern, outcome))
                    : Many(type) && parts.IsEmpty && positions.IsEmpty,
                _ => false,
            };
        bool Excluded(IOperation site, ImmutableArray<IOperation> origins, DataFlow flow) {
            bool Shared(IOperation held)
                => origins is [var origin] && flow.ReachingDefinitions(held, Whole) is [var other]
                && flow.SameOrigin(origin, other, static property => property.SetMethod is null or { IsInitOnly: true });
            bool Counted(IOperation held) => Owner(Stripped(held), counts) is { } owner && Shared(owner);
            return flow.Guarded(site, (condition, outcome) => Stripped(condition) switch {
                IIsTypeOperation { ValueOperand: var held, TypeOperand: var type } => !outcome && Many(type) && Shared(held),
                IIsPatternOperation { Value: var held, Pattern: var pattern } => Single(pattern, outcome) && (Counted(held) || Shared(held)),
                IBinaryOperation { OperatorKind: var kind, LeftOperand: var left, RightOperand: var right } =>
                    (Bounded(kind, right.ConstantValue.Value, outcome) && Counted(left))
                    || (kind is BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals && Bounded(kind, left.ConstantValue.Value, outcome) && Counted(right)),
                _ => false,
            });
        }

        bool Known(IOperation compared)
            => compared.ConstantValue is { HasValue: true, Value: int stated } ? stated is not 0 && !Equals(stated, aggregate)
                : Owner(Stripped(compared), codes) is IFieldReferenceOperation { Field.IsStatic: true };
        IOperation? Coded(IOperation read) => Owner(Stripped(read), codes) is { } owner && IsError(owner) ? owner : null;
        bool Accumulated(IOperation test)
            => test.DescendantsAndSelf().Any(nested => nested switch {
                IPatternOperation { InputType: var input, NarrowedType: var type } when Same(input, package.Error) && Many(type) => true,
                { ConstantValue: { HasValue: true, Value: int stated } } => Equals(stated, aggregate),
                _ => false,
            });
        bool Covers(IOperation subject, IOperation test) => IsError(subject) && test is IPatternOperation pattern ? Single(pattern, outcome: false) : Accumulated(test);
        IOperation? Narrowing(IPatternOperation nested)
            => nested is IConstantPatternOperation { Value: var value }
                ? Known(value) && Examined(nested) is { } read ? Coded(read) : null
                : Same(nested.InputType, package.Error) && Case(nested.NarrowedType) ? Examined(nested) : null;
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Cases(IOperation site, IOperation test, IOperation subject)
            => (test is IPatternOperation
                    ? from nested in test.DescendantsAndSelf().OfType<IPatternOperation>()
                      where !Chain<IOperation>(nested, static held => held.Parent is IPatternOperation or IPropertySubpatternOperation ? held.Parent : null)
                          .OfType<IPatternOperation>().Any(held => Same(held.InputType, package.Error) && Single(held, outcome: true))
                      select (Tested: Narrowing(nested), Type: nested is IConstantPatternOperation ? null : nested.NarrowedType)
                    : [(Known(test) ? Coded(subject) : null, null)])
                .Where(static found => found.Tested is not null).Take(1).Select(found => (site, found.Tested, (ITypeSymbol?)found.Type));
        IEnumerable<(IOperation Site, IOperation Tested, ITypeSymbol? Type)> Tests(IOperation operation)
            => operation switch {
                IIsTypeOperation test when IsError(test.ValueOperand) && Case(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IConversionOperation { IsImplicit: false } cast when IsError(cast.Operand) && Case(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when IsError(instance)
                    && Same(call.TargetMethod, runtime) && !Inside<INameOfOperation>(call) && !Shown(call) => [(call, instance, package.Error)],
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when (Known(right) ? Coded(left) : Known(left) ? Coded(right) : null) is { } owner => [(operation, owner, null)],
                IIsPatternOperation test when !Accumulated(test.Pattern) => Cases(test, test.Pattern, test.Value),
                _ when Dispatch(operation) is ( { } subject, var arms) =>
                    arms.TakeWhile(arm => arm.Test is not { } test || !Covers(subject, test) || arm.Guard is not (null or { ConstantValue.Value: true }))
                        .Select(static arm => arm.Test).OfType<IOperation>().SelectMany(test => Cases(test, test, subject)),
                _ => [],
            };
        bool Searched(IOperation site)
            => Chain(site, static held => held.Parent is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr } either ? either : null).Last()
                .DescendantsAndSelf().Any(held => Owner(held, package.Searches) is not null);
        return package.Error is null || package.Leaves.IsEmpty ? [] : [new AnalyzerAction.Operation(
            [
                OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Invocation, OperationKind.Binary, OperationKind.SwitchExpression,
                OperationKind.Switch,
            ],
            (operation, analysis) => {
                foreach ((IOperation site, IOperation tested, ITypeSymbol? type) in
                    from test in Tests(operation)
                    where !Searched(test.Site)
                    let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
                    let origins = flow.ReachingDefinitions(test.Tested, Whole)
                    where !origins.All(Leaf) && !Excluded(test.Site, origins, flow)
                    select test) {
                    SyntaxNode searched = Chain(Stripped(tested), part => Whole(part) is { } whole ? Stripped(whole) : null).Last().Syntax;
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ErrorTypeTest, site.Syntax.GetLocation(), site.Syntax, searched, type is null
                        ? "Is(<error>)"
                        : $"IsType<{(Same(type, package.Error) ? "E" : type.ToDisplayString(s_shown))}>()"));
                }
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RecoveredCancellationRule() : CompilationStartAnalyzer(Descriptors.RecoveredCancellation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ISymbol? expected = host.Members("P:LanguageExt.Common.Error.IsExpected").FirstOrDefault();
        ISymbol? exceptional = host.Members("P:LanguageExt.Common.Error.IsExceptional").FirstOrDefault();
        ISymbol? code = host.Members("P:LanguageExt.Common.Error.Code").FirstOrDefault();
        ImmutableArray<ISymbol> thrown = host.Members("O:LanguageExt.Common.Error.HasException");
        ImmutableArray<ISymbol> typed = host.Members("O:LanguageExt.Common.Error.IsType");
        ImmutableArray<ISymbol> identified = host.Members("O:LanguageExt.Common.Error.Is", "O:LanguageExt.Common.Error.HasCode");
        ISymbol? cancelled = host.Members("F:LanguageExt.Common.Errors.Cancelled").FirstOrDefault();
        object? stated = host.Members("F:LanguageExt.Common.ErrorCodes.Cancelled").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;
        static bool Reads(ISymbol read, ISymbol? member) => Overridden(read).Any(held => Same(held, member));
        static bool Given(IOperation? value, IParameterSymbol? error) => value is not null && Same(Variable(Stripped(value)), error);
        bool? Covers(ITypeSymbol? type) => type is INamedTypeSymbol named ? Derives(package.Expected, named) : null;
        bool? Flag(ISymbol read) => Reads(read, expected) ? true : Reads(read, exceptional) ? false : null;
        bool? Cancels(IOperation compared)
            => Stripped(compared) switch {
                IFieldReferenceOperation { Field: var field } when Same(field.ContainingType, cancelled?.ContainingType) => Same(field, cancelled),
                IPropertyReferenceOperation { Instance: { } owner, Property: var read } when Reads(read, code) => Cancels(owner),
                { ConstantValue: { HasValue: true, Value: int value } } => Equals(value, stated),
                _ => null,
            };
        bool? Matches(IPatternOperation pattern)
            => pattern switch {
                INegatedPatternOperation negated => !Matches(negated.Pattern),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => Matches(both.LeftPattern) & Matches(both.RightPattern),
                IBinaryPatternOperation either => Matches(either.LeftPattern) | Matches(either.RightPattern),
                ITypePatternOperation type => Covers(type.MatchedType),
                IDeclarationPatternOperation declaration => Covers(declaration.MatchedType),
                IRecursivePatternOperation { DeconstructionSubpatterns.IsEmpty: true } recursive => recursive.PropertySubpatterns.Aggregate(
                    Covers(recursive.MatchedType), (held, part) => held & (part is {
                        Member: IPropertyReferenceOperation { Property: var read },
                        Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool said } },
                    } ? Flag(read) ^ !said : null)),
                _ => null,
            };
        bool? Answer(IOperation test, IParameterSymbol? error) {
            bool Compared(IOperation operand)
                => Given(operand, error) || (Stripped(operand) is IPropertyReferenceOperation { Property: var read } property && Reads(read, code) && Given(property.Instance, error));
            return test switch {
                IPropertyReferenceOperation { Property: var read } property when Given(property.Instance, error) => Flag(read),
                IIsTypeOperation type when Given(type.ValueOperand, error) => Covers(type.TypeOperand),
                IIsPatternOperation match when Given(match.Value, error) => Matches(match.Pattern),
                IInvocationOperation { TargetMethod: var method } call when Given(call.Instance, error) => (method.TypeArguments, call.Arguments) switch {
                    _ when Among(method, thrown) => false,
                    ([var type], _) when Among(method, typed) => Covers(type),
                    (_, [{ Value: var compared }]) when Among(method, identified) => Cancels(compared),
                    _ => null,
                },
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } equality
                    when Compared(left) || Compared(right) => Cancels(Compared(left) ? right : left) ^ equality.OperatorKind is BinaryOperatorKind.NotEquals,
                _ => null,
            };
        }

        bool Takes(IOperation condition, bool outcome, IParameterSymbol? error)
            => Stripped(condition) switch {
                { ConstantValue: { HasValue: true, Value: bool said } } => said == outcome,
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => Takes(operand, !outcome, error),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var joined, LeftOperand: var left, RightOperand: var right,
                } => outcome == (joined is BinaryOperatorKind.ConditionalAnd)
                    ? Takes(left, outcome, error) && Takes(right, outcome, error)
                    : Takes(left, outcome, error) || Takes(right, outcome, error),
                var test => Answer(test, error) is { } answer ? answer == outcome : !test.DescendantsAndSelf().Any(part => Given(part, error)),
            };
        bool Sorts(IOperation condition)
            => condition.DescendantsAndSelf().Any(held => held switch {
                IPropertyReferenceOperation { Property: var read } => Flag(read) is not null,
                IIsTypeOperation { TypeOperand: var type } => Same(type, package.Expected),
                IPatternOperation { NarrowedType: var type } => Same(type, package.Expected),
                IInvocationOperation { TargetMethod: { TypeArguments: [var type] } method } => Among(method, typed) && Same(type, package.Expected),
                _ => false,
            });

        bool Fails(IOperation result)
            => result.DescendantsAndSelf().Any(held => held is IThrowOperation
                || (Target(held) is { } member && (Among(member, package.Refusals) || Same(member, cancelled)))
                || (held is IConversionOperation { OperatorMethod: not null, Operand.Type: var source, Type: var made } && package.Wrapper(made)
                    && Bases(source).Any(type => Same(type, package.Error))));
        bool Recovers(IOperation result, IParameterSymbol? error)
            => !Fails(result)
            && !result.DescendantsAndSelf().Any(held => (held.Type?.SpecialType is SpecialType.System_Boolean ? held : Dispatch(held)?.Subject) is { } examined
                && examined.DescendantsAndSelf().Any(part => Given(part, error)))
            && (result is IBlockOperation block ? Sole(block) : result) is var returned
            && !result.DescendantsAndSelf().OfType<IInvocationOperation>().Any(call => IsInSource(call.TargetMethod) && (call == returned || package.Wrapper(call.Type))
                && (Given(call.Instance, error) || call.Arguments.Any(argument => Given(argument.Value, error))));
        static IMethodSymbol? Taken(IArgumentOperation argument) => (argument.Parameter?.OriginalDefinition.Type as INamedTypeSymbol)?.DelegateInvokeMethod;
        (IParameterSymbol? Error, IBlockOperation Body)? Function(IOperation value, DataFlow flow, CancellationToken cancellation)
            => flow.ReachingDefinitions(value) is [var origin]
                ? origin switch {
                    IAnonymousFunctionOperation { Symbol: var function, Body: var body } => (function.Parameters.FirstOrDefault(), body),
                    IMethodReferenceOperation { Method.OriginalDefinition: { DeclaringSyntaxReferences: [var declared] } function }
                        when host.Operation(declared.GetSyntax(cancellation), cancellation) switch {
                            IMethodBodyOperation method => method.BlockBody ?? method.ExpressionBody,
                            ILocalFunctionOperation local => local.Body,
                            _ => null,
                        } is { } body => (function.Parameters.FirstOrDefault(), body),
                    _ => null,
                }
                : null;
        bool Handled(IArgumentOperation recovery, DataFlow flow, CancellationToken cancellation)
            => Taken(recovery) is { } handler
                ? !package.Failure(handler.ReturnType) && Function(recovery.Value, flow, cancellation) is (var error, var body) && Recovers(body, error)
                : flow.ReachingDefinitions(recovery.Value).All(origin => Variable(origin) is null && origin is not IMemberReferenceOperation && Recovers(origin, error: null));
        bool Cancellable(IInvocationOperation call, DataFlow flow)
            => package.Effect(call.TargetMethod.ContainingType) || call.TargetMethod.TypeArguments.Any(package.Effect)
            || (Receiver(call) is { } source && flow.ReachingDefinitions(source).Any(origin => Among(Target(origin), package.Runs)));
        (SyntaxNode Site, SyntaxNode Shown, string Error)? Found(IInvocationOperation call, DataFlow flow, CancellationToken cancellation) {
            ImmutableArray<IArgumentOperation> supplied = call.Arguments.RemoveAll(argument => call.TargetMethod.IsExtensionMethod && argument.Parameter?.Ordinal is 0);
            IArgumentOperation? predicate = supplied.FirstOrDefault(static argument => Taken(argument) is { ReturnType.SpecialType: SpecialType.System_Boolean });
            return (predicate, supplied.RemoveAll(argument => argument == predicate)) switch {
                ( { } tested, [.., var recovery]) when Function(tested.Value, flow, cancellation) is ( { Name: var error } input, var body) && Sole(body) is { } condition
                    && Sorts(condition) && Takes(condition, outcome: true, input) && Handled(recovery, flow, cancellation) => (tested.Value.Syntax, condition.Syntax, error),
                (null, [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var accepted }] } } recovery])
                    when Same(accepted, package.Expected) && Handled(recovery, flow, cancellation) => (call.Syntax, call.Syntax, "error"),
                (null, [var recovery]) when Function(recovery.Value, flow, cancellation) is ( { Name: var error } input, var body)
                    && Sole(body) is IConditionalOperation { Condition: var condition, WhenTrue: var present, WhenFalse: { } absent } && Sorts(condition)
                    && ((Takes(condition, outcome: true, input) && Recovers(present, input) && Fails(absent))
                        || (Takes(condition, outcome: false, input) && Recovers(absent, input) && Fails(present))) => (recovery.Value.Syntax, condition.Syntax, error),
                _ => null,
            };
        }

        return package.Expected is null || cancelled is null ? [] : [new AnalyzerAction.MemberReference(package.Recoveries, (operation, analysis) => {
            if (operation is IInvocationOperation call && !Quoted(call, host)
                && host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow && Cancellable(call, flow)
                && Found(call, flow, analysis.CancellationToken) is (var site, var shown, var error))
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.RecoveredCancellation, site.GetLocation(), shown, error));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageMatchRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageMatch) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        INamedTypeSymbol text = host.Compilation.GetSpecialType(SpecialType.System_String);
        ImmutableArray<ISymbol> messages = host.Members("P:System.Exception.Message", "P:LanguageExt.Common.Error.Message");
        ISymbol? rendered = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<IMethodSymbol> transforms = Members(text,
            nameof(string.Trim), nameof(string.TrimStart), nameof(string.TrimEnd), nameof(string.ToLower), nameof(string.ToLowerInvariant), nameof(string.ToUpper),
            nameof(string.ToUpperInvariant), nameof(string.Normalize), nameof(string.Substring));
        ImmutableArray<IMethodSymbol> orders = Members(text, nameof(string.CompareTo), nameof(string.Compare), nameof(string.CompareOrdinal));
        ImmutableArray<IMethodSymbol> searches = [
            .. Members(text,
                nameof(string.Contains), nameof(string.StartsWith), nameof(string.EndsWith), nameof(string.Equals), nameof(string.IndexOf), nameof(string.LastIndexOf),
                nameof(string.IndexOfAny)),
            .. Members(host.Type(typeof(Regex)), nameof(Regex.IsMatch), nameof(Regex.Match), nameof(Regex.Matches)),
            .. Members(host.Type("T:System.MemoryExtensions"), "Contains", "StartsWith", "EndsWith", "Equals", "SequenceEqual", "IndexOf"),
        ];
        IOperation? Transformed(IOperation held)
            => held is IInvocationOperation { Instance: { } inner } call && Among(call.TargetMethod, transforms) ? inner : null;
        IOperation? Message(IEnumerable<IOperation> values, DataFlow flow)
            => Reached(values.SelectMany(value => flow.ReachingDefinitions(value, Transformed)), origin => origin is IInterpolatedStringOperation interpolated
                ? interpolated.Parts.OfType<IInterpolationOperation>().SelectMany(part => flow.ReachingDefinitions(part.Expression, Transformed))
                : [])
                .Select(origin => origin switch {
                    IPropertyReferenceOperation { Instance: { } failure } reference when Overridden(reference.Property).Any(held => Among(held, messages)) => failure,
                    IInvocationOperation { Arguments.IsEmpty: true, Instance: { } failure } call
                        when package.Failure(failure.Type) && Overridden(call.TargetMethod).Any(held => Same(held, rendered)) => failure,
                    _ => null,
                })
                .FirstOrDefault(static found => found is not null);
        static bool Equated(IInvocationOperation order)
            => Consumer(order) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right } =>
                    left.ConstantValue.Value is 0 || right.ConstantValue.Value is 0,
                IIsPatternOperation { Pattern: var pattern } => (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern)
                    is IConstantPatternOperation { Value.ConstantValue.Value: 0 },
                _ => false,
            };
        static bool Literal(IOperation value) => Stripped(value).ConstantValue.Value is string;
        static bool Textual(IOperation pattern)
            => Literal(pattern) || pattern.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => Literal(constant.Value));
        return [new AnalyzerAction.Operation(
            [OperationKind.Binary, OperationKind.Invocation, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis) => {
                IEnumerable<IOperation>? values = operation switch {
                    IBinaryOperation {
                        OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                        LeftOperand.Type.SpecialType: SpecialType.System_String, RightOperand.Type.SpecialType: SpecialType.System_String,
                    } binary when !Null(Stripped(binary.LeftOperand)) && !Null(Stripped(binary.RightOperand)) =>
                        [binary.LeftOperand, binary.RightOperand],
                    IInvocationOperation call when Among(call.TargetMethod, searches) || (Among(call.TargetMethod, orders) && Equated(call)) =>
                        (call.Instance is { } instance ? [instance] : Enumerable.Empty<IOperation>()).Concat(call.Arguments.Select(static argument => argument.Value)),
                    IIsPatternOperation { Pattern: var pattern, Value: var tested } when Textual(pattern) => [tested],
                    _ when Dispatch(operation) is ({ } tested, var arms) && arms.Any(static arm => arm.Test is { } test && Textual(test)) => [tested],
                    _ => null,
                };
                if (values is not null && Message(values, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } failure)
                    analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ErrorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax,
                        Bases(failure.Type).Any(type => Same(type, package.Error))
                            ? "`IsType<E>()`, `HasException<E>()`, or `HasCode(ErrorCodes.<code>)`"
                            : "an `is` pattern on the exception type or the code its type declares"));
            })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageTemplateRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"(?<=(?<!\{)\{)[^{}]+(?=\}(?!\}))", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static held => new LanguageExtSymbols(held));
        ImmutableArray<INamedTypeSymbol> roots = [.. new[] { package.Expected, package.Exceptional }.OfType<INamedTypeSymbol>()];
        ConcurrentDictionary<IParameterSymbol, bool> messages = new(SymbolEqualityComparer.Default);
        IEnumerable<IParameterSymbol> Forwarded(IParameterSymbol parameter, CancellationToken cancellation)
            => from reference in parameter.ContainingSymbol.DeclaringSyntaxReferences
               from argument in reference.GetSyntax(cancellation) switch {
                   ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer.ArgumentList.Arguments.AsEnumerable(),
                   TypeDeclarationSyntax { BaseList: { } bases } => bases.Types.OfType<PrimaryConstructorBaseTypeSyntax>().SelectMany(static type => type.ArgumentList.Arguments),
                   _ => [],
               }
               let passed = host.Operation(argument, cancellation) as IArgumentOperation
               where passed?.Parameter is not null && Same(Variable(Stripped(passed.Value)), parameter)
               select passed!.Parameter!;
        bool Message(IParameterSymbol parameter, CancellationToken cancellation)
            => messages.GetOrAdd(parameter, input => Reached<IParameterSymbol>([input], held => Forwarded(held, cancellation), SymbolEqualityComparer.Default)
                .Any(held => Among(held.ContainingType, roots) || Among(held.ContainingSymbol, package.Errors)));
        void Report(IOperation operation, OperationAnalysisContext analysis) {
            foreach (IOperation literal in
                from argument in operation switch {
                    IInvocationOperation call => call.Arguments,
                    IObjectCreationOperation creation => creation.Arguments,
                    _ => [],
                }
                where argument.Parameter is { Type.SpecialType: SpecialType.System_String }
                select (Argument: argument, Value: Stripped(argument.Value)) into supplied
                where supplied.Value is ILiteralOperation { ConstantValue: { HasValue: true, Value: string written } }
                    && s_placeholder.Matches(written).Cast<Match>().Any(static match => SyntaxFacts.IsValidIdentifier(match.Value.Split([':', ','], count: 2)[0]))
                    && Message(supplied.Argument.Parameter!, analysis.CancellationToken)
                select supplied.Value)
                analysis.ReportDiagnostic(Diagnostic.Create(Descriptors.ErrorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax));
        }

        return package.Errors.IsEmpty ? [] : [
            new AnalyzerAction.MemberReference([.. package.Errors, .. roots.SelectMany(static root => root.InstanceConstructors)], Report),
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, analysis) => {
                if (operation is IObjectCreationOperation { Constructor.ContainingType: var made }
                    && !Among(made, roots) && roots.Any(root => Derives(made, root)))
                    Report(operation, analysis);
            }),
        ];
    }
}
