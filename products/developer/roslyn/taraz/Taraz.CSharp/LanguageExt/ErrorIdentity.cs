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
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        static bool IsPredicate(ITypeSymbol? type) => type is INamedTypeSymbol { DelegateInvokeMethod.ReturnType.SpecialType: SpecialType.System_Boolean };
        IMethodSymbol? catchFunction = host.Members("O:LanguageExt.Prelude.catch").OfType<IMethodSymbol>().FirstOrDefault(method
            => method is { Arity: 2, Parameters: [{ Type: var condition }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var recovered } }] }
            && IsPredicate(condition) && IsSame(recovered, package.Kind));
        if (catchFunction is null) return [];

        INamedTypeSymbol? pureValue = host.Type("T:LanguageExt.Pure`1");
        ImmutableArray<ISymbol> catchMethods = host.Members("O:LanguageExt.IO`1.Catch")
            .RemoveAll(static member => member is not IMethodSymbol method || !method.Parameters.Any(static parameter => IsPredicate(parameter.Type)));
        ImmutableArray<ISymbol> deferring = [
            .. host.Members(
                "O:LanguageExt.IO.pure", "O:LanguageExt.IO.uninterruptible", "O:LanguageExt.IO.yieldFor",
                "O:LanguageExt.IO`1.Uninterruptible", "O:LanguageExt.IO`1.Timeout", "O:LanguageExt.IO`1.ApplyBack", "O:LanguageExt.IO`1.Match"),
            .. package.Acquisitions,
            .. package.Lifts.OfType<IMethodSymbol>().Where(Mutations.TakesDelegate),
        ];
        ImmutableArray<ISymbol> recovering = host.Members("O:LanguageExt.IO`1.Catch", "O:LanguageExt.IO`1.IfFail", "O:LanguageExt.IO`1.Combine");
        ImmutableArray<ISymbol> deferredFields = host.Members(
            "F:LanguageExt.IO.env", "F:LanguageExt.IO.token", "F:LanguageExt.IO.source", "F:LanguageExt.IO.syncContext", "F:LanguageExt.Prelude.unitIO");
        ImmutableArray<IMethodSymbol> choices = [
            .. package.Methods(WellKnownMemberNames.BitwiseOrOperatorName).Where(method
                => method.Parameters is [{ Type: INamedTypeSymbol { TypeArguments: [var carrier, _] } lhs }, _]
                && IsSame(lhs, package.Kind) && IsSame(carrier, package.IOModule)),
        ];
        bool ReturnsEffect(IParameterSymbol? parameter)
            => parameter?.OriginalDefinition.Type is INamedTypeSymbol type
            && (IsSame(type, package.IO) || (type.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned && (IsSame(returned, package.IO) || IsSame(returned, package.Kind))));
        IOperation? EffectSource(IOperation effect)
            => effect switch {
                IAnonymousFunctionOperation function => SingleOperation(function.Body),
                IInvocationOperation call when IsOneOf(call.TargetMethod, deferring) || IsOneOf(call.TargetMethod, recovering) => null,
                IInvocationOperation { Instance: { } receiver } call when IsSame(call.TargetMethod.ContainingType, package.IO) => receiver,
                IBinaryOperation { OperatorMethod: { } op } when IsOneOf(op, choices) => null,
                _ => package.NarrowedOperand(effect),
            };
        bool CanFailImmediately(IOperation value, DataFlow flow, ImmutableHashSet<IOperation> seen)
            => flow.ReachingDefinitions(value, EffectSource).Any(origin => !seen.Contains(origin) && origin switch {
                IConversionOperation { OperatorMethod.ContainingType: var owner } when IsSame(owner, package.IO) => false,
                IFieldReferenceOperation { Field: var field } when IsOneOf(field, deferredFields) => false,
                IInvocationOperation call when IsOneOf(call.TargetMethod, deferring) => false,
                IInvocationOperation { Instance: { } inner } call when IsOneOf(call.TargetMethod, recovering)
                    => seen.Add(origin) is var next && CanFailImmediately(inner, flow, next)
                        && call.Arguments.Any(argument => ReturnsEffect(argument.Parameter) && CanFailImmediately(argument.Value, flow, next)),
                IBinaryOperation { OperatorMethod: { Parameters: [_, { Type: var rhs }] } op, LeftOperand: var left, RightOperand: var right } when IsOneOf(op, choices)
                    => seen.Add(origin) is var next && CanFailImmediately(left, flow, next)
                        && !IsSame(rhs, pureValue) && (!IsSame(rhs, package.Kind) || CanFailImmediately(right, flow, next)),
                _ => true,
            });
        return [
            new AnalyzerAction.MemberReference(catchMethods, (operation, analysis) =>
                operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, Instance: { } source, SemanticModel: { } model,
                } call
                && !IsCapturedAsSyntax(call, host) && call.Arguments.Length == catchFunction.Parameters.Length
                && call.Arguments.All(argument => argument.Parameter is { Ordinal: var ordinal } && ordinal < catchFunction.Parameters.Length)
                && call.Arguments.FirstOrDefault(static argument => IsPredicate(argument.Parameter?.Type)) is { Value: var predicate }
                && !(Lambda(predicate) is { } function && SingleOperation(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && CanFailImmediately(source, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), [])
                && call.Arguments.Where(static argument => argument.ArgumentKind is not ArgumentKind.DefaultValue)
                    .OrderBy(static argument => argument.Syntax.SpanStart)
                    .Join(catchFunction.Parameters, static argument => argument.Parameter?.Ordinal, static parameter => parameter.Ordinal,
                        static (argument, parameter) => (argument, parameter)) is var arguments
                    ? [
                        Descriptors.CatchPredicate.With(
                            call.Syntax.GetLocation(), model, [Edits.Replace(call.Syntax, $"{access.Expression} | {catchFunction}({arguments:,})")], analysis.CancellationToken),
                    ]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorTypeTestRule() : CompilationStartAnalyzer(Descriptors.ErrorTypeTest) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Error is null) return [];

        ImmutableArray<ISymbol> folds = host.Members("O:LanguageExt.Common.Error.FoldM", "O:LanguageExt.Common.Error.ForAllM");
        if (folds.IsEmpty) return [];

        ISymbol? getType = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(GetType)).FirstOrDefault();
        ISymbol? toString = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableArray<ISymbol> typeNames = host.Members("P:System.Reflection.MemberInfo.Name", "P:System.Type.FullName");
        ImmutableArray<ISymbol> counts = host.Members("P:LanguageExt.Common.Error.Count");
        ImmutableArray<ISymbol> codes = host.Members("P:LanguageExt.Common.Error.Code");
        ImmutableArray<ISymbol> parts = host.Members("P:LanguageExt.Common.Error.Head", "O:LanguageExt.Common.Error.Filter");
        ImmutableArray<ISymbol> searches = host.Members("O:LanguageExt.Common.Error.IsType", "O:LanguageExt.Common.Error.HasCode", "O:LanguageExt.Common.Error.Is");
        INamedTypeSymbol? exception = host.Type(typeof(Exception));
        INamedTypeSymbol? manyErrors = host.Type("T:LanguageExt.Common.ManyErrors");
        object? manyErrorsCode = host.Members("F:LanguageExt.Common.ErrorCodes.ManyErrors").OfType<IFieldSymbol>().FirstOrDefault()?.ConstantValue;

        // --- [ERRORS]

        bool IsError(IOperation value) => IsSame(value.Type, package.Error);
        bool IsManyErrors(ITypeSymbol? type) => InheritsFrom(type, manyErrors);
        bool IsSingleErrorType(ITypeSymbol? type) => !IsManyErrors(type) && BaseTypesAndSelf(type).Skip(1).Any(ancestor => IsSame(ancestor, package.Error));
        static IOperation? MemberOwner(IOperation read, ImmutableArray<ISymbol> members)
            => TargetSymbol(read) is { } member && OverriddenMembersAndSelf(member).Any(declaration => IsOneOf(declaration, members))
                ? (read as IInvocationOperation)?.Instance ?? (read as IMemberReferenceOperation)?.Instance
                : null;
        IOperation? WholeError(IOperation part) => MemberOwner(part, parts) is { } whole ? SkipConversions(whole) : null;
        bool IsSingleError(IOperation origin)
            => origin is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback }
                ? FirstAncestor<IAnonymousFunctionOperation>(origin, ancestor => IsSame(ancestor.Symbol, callback)) is { } function
                    && LanguageExtSymbols.DelegateArgument(function) is { Parent: IInvocationOperation { TargetMethod: var fold } }
                    && OverriddenMembersAndSelf(fold).Any(declaration => IsOneOf(declaration, folds))
                : IsSingleErrorType(origin.Type) || (TargetSymbol(origin) is IMethodSymbol { Parameters: var parameters } factory
                    && (IsOneOf(factory, package.ErrorFactories) || (factory.MethodKind is MethodKind.Conversion && IsSame(factory.ContainingType, package.Error)))
                    && !(parameters is [{ Type: var input }] && InheritsFrom(input, exception)));

        // --- [COUNTS]

        static bool LimitsToOne(BinaryOperatorKind comparison, object? constant, bool outcome)
            => constant is int limit && outcome == (comparison is BinaryOperatorKind.Equals or BinaryOperatorKind.LessThan or BinaryOperatorKind.LessThanOrEqual)
                && limit < (comparison is BinaryOperatorKind.LessThan or BinaryOperatorKind.GreaterThanOrEqual ? 3 : 2);
        bool ProvesSingle(IPatternOperation pattern, bool outcome)
            => pattern switch {
                INegatedPatternOperation negated => ProvesSingle(negated.Pattern, !outcome),
                IBinaryPatternOperation { OperatorKind: var combining, LeftPattern: var left, RightPattern: var right } => outcome == (combining is BinaryOperatorKind.And)
                    ? ProvesSingle(left, outcome) || ProvesSingle(right, outcome)
                    : ProvesSingle(left, outcome) && ProvesSingle(right, outcome),
                IConstantPatternOperation constant => LimitsToOne(BinaryOperatorKind.Equals, constant.Value.ConstantValue.Value, outcome),
                IRelationalPatternOperation relation => LimitsToOne(relation.OperatorKind, relation.Value.ConstantValue.Value, outcome),
                ITypePatternOperation { MatchedType: var type } => !outcome && IsManyErrors(type),
                IDeclarationPatternOperation { MatchedType: var type } => !outcome && IsManyErrors(type),
                IRecursivePatternOperation { MatchedType: var type, PropertySubpatterns: var properties, DeconstructionSubpatterns: var positions } => outcome
                    ? properties.Any(part => MemberOwner(part.Member, counts) is not null && ProvesSingle(part.Pattern, outcome))
                    : IsManyErrors(type) && properties.IsEmpty && positions.IsEmpty,
                _ => false,
            };
        bool IsGuardedSingle(IOperation site, ImmutableArray<IOperation> origins, DataFlow flow) {
            bool IsTested(IOperation value)
                => origins is [var origin] && flow.ReachingDefinitions(value, WholeError) is [var other]
                && flow.SameOrigin(origin, other, static property => property.SetMethod is null or { IsInitOnly: true });
            bool IsTestedCount(IOperation value) => MemberOwner(SkipConversions(value), counts) is { } error && IsTested(error);
            return flow.Guarded(site, (condition, outcome) => SkipConversions(condition) switch {
                IIsTypeOperation { ValueOperand: var value, TypeOperand: var type, IsNegated: var negated } => outcome == negated && IsManyErrors(type) && IsTested(value),
                IIsPatternOperation { Value: var value, Pattern: var pattern } => ProvesSingle(pattern, outcome) && (IsTestedCount(value) || IsTested(value)),
                IBinaryOperation { OperatorKind: var comparison, LeftOperand: var left, RightOperand: var right }
                    => (LimitsToOne(comparison, right.ConstantValue.Value, outcome) && IsTestedCount(left))
                    || (LimitsToOne(ReversedComparison(comparison), left.ConstantValue.Value, outcome) && IsTestedCount(right)),
                _ => false,
            });
        }

        // --- [TESTS]

        bool IsSingleErrorCode(IOperation value)
            => value.ConstantValue is { HasValue: true, Value: int code } ? code is not 0 && !Equals(code, manyErrorsCode)
                : MemberOwner(SkipConversions(value), codes) is IFieldReferenceOperation { Field.IsStatic: true };
        IOperation? CodeOwner(IOperation read) => MemberOwner(SkipConversions(read), codes) is { } error && IsError(error) ? error : null;
        bool TestsManyErrors(IOperation test)
            => test.DescendantsAndSelf().Any(nested => nested switch {
                IPatternOperation { InputType: var input, NarrowedType: var type } when IsSame(input, package.Error) && IsManyErrors(type) => true,
                { ConstantValue: { HasValue: true, Value: int code } } => Equals(code, manyErrorsCode),
                _ => false,
            });
        bool CoversManyErrors(IOperation subject, IOperation test) => IsError(subject) && test is IPatternOperation pattern ? ProvesSingle(pattern, outcome: false) : TestsManyErrors(test);
        bool IsTextOnly(IInvocationOperation call)
            => ExplicitParent(call) switch {
                IInvocationOperation { Instance: { } receiver, TargetMethod: var method }
                    => SkipConversions(receiver) == call && OverriddenMembersAndSelf(method).Any(declaration => IsSame(declaration, toString)),
                IPropertyReferenceOperation { Instance: { } receiver, Property: var property }
                    => SkipConversions(receiver) == call && OverriddenMembersAndSelf(property).Any(declaration => IsOneOf(declaration, typeNames)),
                IInterpolationOperation or IArgumentOperation { Parent: IInvocationOperation { Parent: IInterpolatedStringAppendOperation } } => true,
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null, Type.SpecialType: SpecialType.System_String } => true,
                _ => false,
            };
        bool IsInSingleErrorPattern(IPatternOperation pattern)
            => Iterate(pattern.Parent, static nested => nested.Parent).TakeWhile(static nested => nested is IPatternOperation or IPropertySubpatternOperation)
                .Prepend(pattern).OfType<IPatternOperation>().Any(outer => IsSame(outer.InputType, package.Error) && ProvesSingle(outer, outcome: true));
        IEnumerable<(IOperation Site, IOperation Error, ITypeSymbol? Type)> PatternTests(IOperation site, IPatternOperation pattern)
            => pattern switch {
                IConstantPatternOperation { Value: var value }
                    => IsSingleErrorCode(value) && MatchedValue(pattern) is { } read && CodeOwner(read) is { } error ? [(site, error, null)] : [],
                _ when IsSame(pattern.InputType, package.Error) && IsSingleErrorType(pattern.NarrowedType) && MatchedValue(pattern) is { } error
                    => [(site, error, pattern.NarrowedType)],
                _ => [],
            };
        IEnumerable<(IOperation Site, IOperation Error, ITypeSymbol? Type)> MatchTests(IOperation site, IOperation test, IOperation subject)
            => test is IPatternOperation
                ? test.DescendantsAndSelf().OfType<IPatternOperation>().Where(pattern => !IsInSingleErrorPattern(pattern)).SelectMany(pattern => PatternTests(site, pattern)).Take(1)
                : IsSingleErrorCode(test) && CodeOwner(subject) is { } error ? [(site, error, null)] : [];
        IEnumerable<(IOperation Site, IOperation Error, ITypeSymbol? Type)> ErrorTests(IOperation operation)
            => operation switch {
                IIsTypeOperation test when IsError(test.ValueOperand) && IsSingleErrorType(test.TypeOperand) => [(test, test.ValueOperand, test.TypeOperand)],
                IConversionOperation { IsImplicit: false } cast when IsError(cast.Operand) && IsSingleErrorType(cast.Type) => [(cast, cast.Operand, cast.Type)],
                IInvocationOperation { Instance: { } instance } call when IsError(instance) && IsSame(call.TargetMethod, getType) && !IsTextOnly(call) => [(call, instance, package.Error)],
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    when (IsSingleErrorCode(right) ? CodeOwner(left) : IsSingleErrorCode(left) ? CodeOwner(right) : null) is { } error => [(operation, error, null)],
                IIsPatternOperation test when !TestsManyErrors(test.Pattern) => MatchTests(test, test.Pattern, test.Value),
                _ when SwitchArms(operation) is ( { } subject, var arms)
                    => arms.TakeWhile(arm => arm.Test is not { } test || !CoversManyErrors(subject, test) || arm.Guard is not (null or { ConstantValue.Value: true }))
                        .Select(static arm => arm.Test).OfType<IOperation>().SelectMany(test => MatchTests(test, test, subject)),
                _ => [],
            };
        bool IsJoinedToSearch(IOperation site)
            => Iterate(site, static operand => operand.Parent is IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalOr } either ? either : null).Last()
                .DescendantsAndSelf().Any(operand => MemberOwner(operand, searches) is not null);
        IEnumerable<Diagnostic> Report(IOperation operation, OperationAnalysisContext analysis)
            => from test in ErrorTests(operation)
               where !IsJoinedToSearch(test.Site)
               let flow = host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)
               let origins = flow.ReachingDefinitions(test.Error, WholeError)
               where !origins.All(IsSingleError) && !IsGuardedSingle(test.Site, origins, flow)
               select Diagnostic.Create(
                   Descriptors.ErrorTypeTest, test.Site.Syntax.GetLocation(), test.Site.Syntax, Iterate(SkipConversions(test.Error), WholeError).Last().Syntax,
                   test.Type is null ? "Is(<error>)" : IsSame(test.Type, package.Error) ? "IsType<E>()" : $"IsType<{test.Type.ToDisplayString(s_displayFormat)}>()");
        return [
            new AnalyzerAction.Operation(
                [OperationKind.IsType, OperationKind.IsPattern, OperationKind.Conversion, OperationKind.Binary, OperationKind.SwitchExpression, OperationKind.Switch], Report),
            new AnalyzerAction.MemberReference(getType is null ? [] : [getType], Report),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class CancelledRunRule() : CompilationStartAnalyzer(Descriptors.CancelledRun) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        ImmutableArray<ISymbol> assertions = host.Members("O:Xunit.Assert.True");
        ISymbol? cancelled = host.Members("F:LanguageExt.Common.Errors.Cancelled").FirstOrDefault();
        if (assertions.IsEmpty || cancelled is null) return [];

        ImmutableArray<ISymbol> runs = host.Members("O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");
        INamedTypeSymbol? source = host.Type(typeof(CancellationTokenSource));
        ImmutableArray<IMethodSymbol> cancel = GetMethods(source, nameof(CancellationTokenSource.Cancel), "CancelAsync", nameof(CancellationTokenSource.CancelAfter));
        ImmutableArray<IMethodSymbol> link = GetMethods(source, nameof(CancellationTokenSource.CreateLinkedTokenSource));
        ImmutableArray<IMethodSymbol> delayed = GetMethods(source, nameof(CancellationTokenSource.CancelAfter));
        ImmutableArray<ISymbol> infinite = host.Members("F:System.Threading.Timeout.Infinite", "F:System.Threading.Timeout.InfiniteTimeSpan");
        bool DisablesTimer(IInvocationOperation call)
            => IsOneOf(call.TargetMethod, delayed) && call.Arguments is [{ Value: var delay }]
                && SkipConversions(delay) is IFieldReferenceOperation { Field: var field } && IsOneOf(field, infinite);
        bool Asserted(IOperation value) => ExplicitParent(value) is IArgumentOperation { Parent: IInvocationOperation assertion } && IsOneOf(assertion.TargetMethod, assertions);
        bool Signalled(IOperation read) => ExplicitParent(read) switch {
            IInvocationOperation call => IsOneOf(call.TargetMethod, cancel) && !DisablesTimer(call),
            IMethodReferenceOperation reference => IsOneOf(reference.Method, cancel),
            IPropertyReferenceOperation { Property.Name: nameof(CancellationTokenSource.IsCancellationRequested) } check => Asserted(check),
            IArgumentOperation { Parent: IInvocationOperation selection } when FirstAncestor<IInvocationOperation>(selection, static _ => true) is { } apply
                && Receiver(apply) == selection => apply.Arguments.Any(argument => Lambda(argument.Value) is { Symbol.Parameters: [var item] } callback
                    && SingleOperation(callback.Body) is IInvocationOperation { Instance: { } target } action
                    && IsOneOf(action.TargetMethod, cancel) && IsSame(Variable(target), item)),
            _ => false,
        };
        ILocalReferenceOperation? TokenSource(IOperation value, DataFlow flow)
            => SkipConversions(value) is ILocalReferenceOperation direct && IsSame(direct.Type, source) ? direct
            : flow.ReachingDefinitions(value) is [IPropertyReferenceOperation {
                Property: { Name: nameof(CancellationTokenSource.Token), ContainingType: var owner }, Instance: ILocalReferenceOperation local,
            }] && IsSame(owner, source) ? local : null;
        bool CancelsToken(IOperation value, DataFlow flow)
            => TokenSource(value, flow) is { } local && TraverseBreadthFirst([local], current =>
                    flow.ReachingDefinitions(current) is [IInvocationOperation factory] && IsOneOf(factory.TargetMethod, link)
                        ? factory.Arguments.Select(argument => TokenSource(argument.Value, flow)).OfType<ILocalReferenceOperation>()
                        : [])
                .Any(read => References(read, read.Local).Any(Signalled));
        IOperation? Result(IOperation origin) => origin switch {
            IAwaitOperation awaited => awaited.Operation,
            IInvocationOperation call when IsSame(call.Type, package.Error) && Receiver(call) is { } result && InheritsFrom(result.Type, package.Fin) => result,
            IPropertyReferenceOperation { Instance: { } result } reference when IsSame(reference.Type, package.Error) && InheritsFrom(result.Type, package.Fin) => result,
            _ => null,
        };
        return [
            new AnalyzerAction.MemberReference(host.Members("O:LanguageExt.Common.Error.Is"), (operation, analysis) =>
                operation is IInvocationOperation { Instance: { } error, Arguments: [{ Value: var expected }] } test && Asserted(test)
                && IsSame(TargetSymbol(SkipConversions(expected)), cancelled)
                && host.Flow(test, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                && flow.ReachingDefinitions(error, Result) is [IInvocationOperation run] && IsOneOf(run.TargetMethod, runs)
                && run.Arguments.Any(argument => IsSame(argument.Parameter?.Type, package.EnvIO)
                    && flow.ReachingDefinitions(argument.Value) is [IInvocationOperation factory] && IsOneOf(factory.TargetMethod, package.EnvIOFactories)
                    && factory.Arguments.Any(input => CancelsToken(input.Value, flow)))
                    ? [Diagnostic.Create(Descriptors.CancelledRun, NameLocation(run), run.Syntax)]
                    : []),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class RecoveredCancellationRule() : CompilationStartAnalyzer(Descriptors.RecoveredCancellation) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Expected is null) return [];

        ISymbol? cancelled = host.Members("F:LanguageExt.Common.Errors.Cancelled").FirstOrDefault();
        if (cancelled is null) return [];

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
                IFieldReferenceOperation { Field: var field } when IsSame(field.ContainingType, cancelled?.ContainingType) => IsSame(field, cancelled),
                IPropertyReferenceOperation { Instance: { } error, Property: var property } when IsMember(property, code) => IsCancelled(error),
                { ConstantValue: { HasValue: true, Value: int constant } } => Equals(constant, cancelledCode),
                _ => null,
            };
        bool? MatchesFlag(IPropertySubpatternOperation part)
            => part is {
                Member: IPropertyReferenceOperation { Property: var property }, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool flag } },
            } ? ExpectedFlag(property) ^ !flag : null;
        bool? MatchesCancelled(IPatternOperation pattern)
            => pattern switch {
                INegatedPatternOperation negated => !MatchesCancelled(negated.Pattern),
                IBinaryPatternOperation { OperatorKind: BinaryOperatorKind.And } both => MatchesCancelled(both.LeftPattern) & MatchesCancelled(both.RightPattern),
                IBinaryPatternOperation either => MatchesCancelled(either.LeftPattern) | MatchesCancelled(either.RightPattern),
                ITypePatternOperation type => AcceptsExpected(type.MatchedType),
                IDeclarationPatternOperation declaration => AcceptsExpected(declaration.MatchedType),
                IRecursivePatternOperation { DeconstructionSubpatterns.IsEmpty: true } recursive
                    => recursive.PropertySubpatterns.Aggregate(AcceptsExpected(recursive.MatchedType), (matches, part) => matches & MatchesFlag(part)),
                _ => null,
            };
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
        bool TestsExpected(IOperation condition)
            => condition.DescendantsAndSelf().Any(test => test switch {
                IPropertyReferenceOperation { Property: var property } => ExpectedFlag(property) is not null,
                IIsTypeOperation { TypeOperand: var type } => IsSame(type, package.Expected),
                IPatternOperation { NarrowedType: var type } => IsSame(type, package.Expected),
                IInvocationOperation { TargetMethod: { TypeArguments: [var type] } method } => IsOneOf(method, typeTests) && IsSame(type, package.Expected),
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
        static IMethodSymbol? DelegateSignature(IArgumentOperation argument) => (argument.Parameter?.OriginalDefinition.Type as INamedTypeSymbol)?.DelegateInvokeMethod;
        (IParameterSymbol? Error, IBlockOperation Body)? Function(IOperation value, DataFlow flow, CancellationToken token)
            => flow.ReachingDefinitions(value) is [var origin]
                ? origin switch {
                    IAnonymousFunctionOperation { Symbol: var function, Body: var body } => (function.Parameters.FirstOrDefault(), body),
                    IMethodReferenceOperation { Method.OriginalDefinition: { DeclaringSyntaxReferences: [var declaration] } function }
                        when host.Operation(declaration.GetSyntax(token), token) switch {
                            IMethodBodyOperation method => method.BlockBody ?? method.ExpressionBody,
                            ILocalFunctionOperation local => local.Body,
                            _ => null,
                        } is { } body => (function.Parameters.FirstOrDefault(), body),
                    _ => null,
                }
                : null;
        bool HasEffect(ITypeSymbol? type) => package.IsEffect(type) || (type is INamedTypeSymbol named && named.TypeArguments.Any(HasEffect));
        bool Recovers(IArgumentOperation recovery, DataFlow flow, CancellationToken token)
            => DelegateSignature(recovery) is { } handler
                ? !package.IsFailure(handler.ReturnType) && Function(recovery.Value, flow, token) is (var error, var body) && ReturnsValue(body, error)
            : recovery.Parameter?.Type is { } parameterType && !package.IsKind(parameterType) && !package.IsFailure(parameterType)
                ? ReturnsValue(recovery.Value, error: null)
            : flow.ReachingDefinitions(recovery.Value).All(origin
                => IsSame(TargetSymbol(origin), unitIO) || (Variable(origin) is null && origin is not IMemberReferenceOperation && ReturnsValue(origin, error: null)));
        bool CanRunCancelled(IInvocationOperation call, DataFlow flow)
            => HasEffect(call.TargetMethod.ContainingType) || call.TargetMethod.TypeArguments.Any(HasEffect)
            || (Receiver(call) is { } source
                && flow.ReachingDefinitions(source, static origin => origin is IAwaitOperation awaited ? awaited.Operation : null)
                    .Any(origin => IsOneOf(TargetSymbol(origin), package.Runs)));
        (SyntaxNode Site, SyntaxNode Test, string Error)? RecoveredTest(IInvocationOperation call, DataFlow flow, CancellationToken token) {
            ImmutableArray<IArgumentOperation> arguments = call.Arguments.RemoveAll(argument => call.TargetMethod.IsExtensionMethod && argument.Parameter?.Ordinal is 0);
            IArgumentOperation? predicate = arguments.FirstOrDefault(static argument => DelegateSignature(argument) is { ReturnType.SpecialType: SpecialType.System_Boolean });
            return (predicate, arguments.RemoveAll(argument => argument == predicate)) switch {
                ( { Value: var test }, [.., var recovery]) when Function(test, flow, token) is ( { Name: var name } error, var body) && SingleOperation(body) is { } condition
                    && TestsExpected(condition) && CanBeCancelled(condition, outcome: true, error) && Recovers(recovery, flow, token) => (test.Syntax, condition.Syntax, name),
                (null, [{ Parameter.Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var accepted }] } } recovery])
                    when IsSame(accepted, package.Expected) && Recovers(recovery, flow, token) => (call.Syntax, call.Syntax, "error"),
                (null, [{ Value: var handler }]) when Function(handler, flow, token) is ( { Name: var name } error, var body)
                    && SingleOperation(body) is IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse } && TestsExpected(condition)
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

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageMatchRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageMatch) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        INamedTypeSymbol text = host.Compilation.GetSpecialType(SpecialType.System_String);
        ISymbol? empty = host.Members("F:System.String.Empty").FirstOrDefault();
        ImmutableArray<ISymbol> messages = package.Error is null
            ? host.Members("P:System.Exception.Message")
            : host.Members("P:System.Exception.Message", "P:LanguageExt.Common.Error.Message");
        ISymbol? toString = host.Compilation.GetSpecialType(SpecialType.System_Object).GetMembers(nameof(ToString)).FirstOrDefault();
        ImmutableHashSet<ISymbol> transforms = [
            with(DeclarationComparer.s_shared),
            .. GetMethods(text,
                nameof(string.Trim), nameof(string.TrimStart), nameof(string.TrimEnd), nameof(string.ToLower), nameof(string.ToLowerInvariant), nameof(string.ToUpper),
                nameof(string.ToUpperInvariant), nameof(string.Normalize), nameof(string.Substring)),
        ];
        ImmutableArray<IMethodSymbol> orderings = GetMethods(text, nameof(string.CompareTo), nameof(string.Compare), nameof(string.CompareOrdinal));
        ImmutableArray<IMethodSymbol> searches = [
            .. GetMethods(text,
                nameof(string.Contains), nameof(string.StartsWith), nameof(string.EndsWith), nameof(string.Equals), nameof(string.IndexOf), nameof(string.LastIndexOf),
                nameof(string.IndexOfAny)),
            .. GetMethods(host.Type(typeof(Regex)), nameof(Regex.IsMatch), nameof(Regex.Match), nameof(Regex.Matches)),
            .. GetMethods(host.Type(typeof(MemoryExtensions)),
                nameof(MemoryExtensions.Contains), nameof(MemoryExtensions.StartsWith), nameof(MemoryExtensions.EndsWith), nameof(MemoryExtensions.Equals),
                nameof(MemoryExtensions.SequenceEqual), nameof(MemoryExtensions.IndexOf)),
        ];
        IOperation? TransformedText(IOperation value) => value is IInvocationOperation { Instance: { } source } call && transforms.Contains(call.TargetMethod) ? source : null;
        IOperation? FailureOfMessage(ImmutableArray<IOperation> values, DataFlow flow)
            => TraverseBreadthFirst(values.SelectMany(value => flow.ReachingDefinitions(value, TransformedText)), origin => origin is IInterpolatedStringOperation interpolated
                ? interpolated.Parts.OfType<IInterpolationOperation>().SelectMany(part => flow.ReachingDefinitions(part.Expression, TransformedText))
                : [])
                .Select(origin => origin switch {
                    IPropertyReferenceOperation { Instance: { } failure, Property: var property }
                        when OverriddenMembersAndSelf(property).Any(declaration => IsOneOf(declaration, messages)) => failure,
                    IInvocationOperation { Arguments.IsEmpty: true, Instance: { } failure, TargetMethod: var method }
                        when package.IsFailure(failure.Type) && OverriddenMembersAndSelf(method).Any(declaration => IsSame(declaration, toString)) => failure,
                    _ => null,
                })
                .FirstOrDefault(static failure => failure is not null);
        static bool IsEqualityTest(IInvocationOperation ordering)
            => ExplicitParent(ordering) switch {
                IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, LeftOperand: var left, RightOperand: var right }
                    => left.ConstantValue.Value is 0 || right.ConstantValue.Value is 0,
                IIsPatternOperation { Pattern: var pattern }
                    => (pattern is INegatedPatternOperation negated ? negated.Pattern : pattern) is IConstantPatternOperation { Value.ConstantValue.Value: 0 },
                _ => false,
            };
        bool IsEmptyText(IOperation value) => SkipConversions(value) is var operand && (operand.ConstantValue is { HasValue: true, Value: null or "" } || IsSame(TargetSymbol(operand), empty));
        static bool IsTextConstant(IOperation value) => SkipConversions(value).ConstantValue.Value is string { Length: > 0 };
        static bool MatchesText(IOperation test) => IsTextConstant(test) || test.DescendantsAndSelf().OfType<IConstantPatternOperation>().Any(static constant => IsTextConstant(constant.Value));
        ImmutableArray<IOperation> CallTexts(IInvocationOperation call)
            => call.Arguments.Any(argument => IsEmptyText(argument.Value)) ? []
            : call.Instance is { } receiver ? [receiver, .. call.Arguments.Select(static argument => argument.Value)]
            : [.. call.Arguments.Select(static argument => argument.Value)];
        ImmutableArray<IOperation> ComparedTexts(IOperation operation)
            => operation switch {
                IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals,
                    LeftOperand: { Type.SpecialType: SpecialType.System_String } left, RightOperand: { Type.SpecialType: SpecialType.System_String } right,
                } when !IsEmptyText(left) && !IsEmptyText(right) => [left, right],
                IIsPatternOperation { Pattern: var pattern, Value: { Type.SpecialType: SpecialType.System_String or SpecialType.System_Object } subject }
                    when MatchesText(pattern) => [subject],
                _ when SwitchArms(operation) is ( { Type.SpecialType: SpecialType.System_String or SpecialType.System_Object } subject, var arms)
                    && arms.Any(static arm => arm.Test is { } test && MatchesText(test)) => [subject],
                _ => [],
            };
        IEnumerable<Diagnostic> Report(IOperation operation, ImmutableArray<IOperation> texts, OperationAnalysisContext analysis)
            => !texts.IsEmpty && FailureOfMessage(texts, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken)) is { } failure
                ? [
                    Diagnostic.Create(Descriptors.ErrorMessageMatch, operation.Syntax.GetLocation(), failure.Syntax,
                        InheritsFrom(failure.Type, package.Error)
                            ? "`IsType<E>()`, `HasException<E>()`, or `HasCode(ErrorCodes.<code>)`"
                            : "an `is` pattern on the exception type or the code its type declares"),
                ]
                : [];

        return [
            new AnalyzerAction.MemberReference([.. searches], (operation, analysis) => operation is IInvocationOperation call ? Report(call, CallTexts(call), analysis) : []),
            new AnalyzerAction.MemberReference([.. orderings], (operation, analysis)
                => operation is IInvocationOperation call && IsEqualityTest(call) ? Report(call, CallTexts(call), analysis) : []),
            new AnalyzerAction.Operation([OperationKind.Binary, OperationKind.IsPattern, OperationKind.SwitchExpression, OperationKind.Switch], (operation, analysis)
                => Report(operation, ComparedTexts(operation), analysis)),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ErrorMessageTemplateRule() : CompilationStartAnalyzer(Descriptors.ErrorMessageTemplate) {
    private static readonly Regex s_placeholder = new(@"(?<=(?<!\{)\{)[^{}]+(?=\}(?!\}))", RegexOptions.CultureInvariant, TimeSpan.FromSeconds(1));

    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.ErrorFactories.IsEmpty) return [];

        ImmutableArray<INamedTypeSymbol> errorTypes = [.. new[] { package.Expected, host.Type("T:LanguageExt.Common.Exceptional") }.OfType<INamedTypeSymbol>()];
        ConcurrentDictionary<IParameterSymbol, bool> isMessage = new(SymbolEqualityComparer.Default);
        IEnumerable<IParameterSymbol> BaseParameters(IParameterSymbol parameter, CancellationToken token)
            => from reference in parameter.ContainingSymbol.DeclaringSyntaxReferences
               from argument in reference.GetSyntax(token) switch {
                   ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer.ArgumentList.Arguments.AsEnumerable(),
                   TypeDeclarationSyntax { BaseList: { } bases } => bases.Types.OfType<PrimaryConstructorBaseTypeSyntax>().SelectMany(static type => type.ArgumentList.Arguments),
                   _ => [],
               }
               let operand = host.Operation(argument, token) as IArgumentOperation
               where operand?.Parameter is not null && IsSame(Variable(SkipConversions(operand.Value)), parameter)
               select operand!.Parameter!;
        bool IsMessage(IParameterSymbol parameter, CancellationToken token)
            => isMessage.GetOrAdd(parameter.OriginalDefinition, key
                => TraverseBreadthFirst<IParameterSymbol>([key], input => BaseParameters(input, token), SymbolEqualityComparer.Default)
                    .Any(target => IsOneOf(target.ContainingType, errorTypes) || IsOneOf(target.ContainingSymbol, package.ErrorFactories)));
        IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => from argument in operation switch {
                IInvocationOperation call => call.Arguments,
                IObjectCreationOperation creation => creation.Arguments,
                _ => [],
            }
               where argument.Parameter is { Type.SpecialType: SpecialType.System_String }
               let literal = SkipConversions(argument.Value)
               where literal is { ConstantValue: { HasValue: true, Value: string text } }
                   && literal.DescendantsAndSelf().All(static part => part is ILiteralOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add })
                   && s_placeholder.Matches(text).Cast<Match>().Any(static match => SyntaxFacts.IsValidIdentifier(match.Value.Split([':', ','], count: 2)[0]))
                   && IsMessage(argument.Parameter!, analysis.CancellationToken)
               select Diagnostic.Create(Descriptors.ErrorMessageTemplate, literal.Syntax.GetLocation(), literal.Syntax);
        return [
            new AnalyzerAction.MemberReference([.. package.ErrorFactories, .. errorTypes.SelectMany(static type => type.InstanceConstructors)], Find),
            new AnalyzerAction.Operation([OperationKind.ObjectCreation], (operation, analysis) =>
                operation is IObjectCreationOperation { Constructor.ContainingType: var type } && !IsOneOf(type, errorTypes) && errorTypes.Any(errorType => InheritsFrom(type, errorType))
                    ? Find(operation, analysis)
                    : []),
        ];
    }
}
