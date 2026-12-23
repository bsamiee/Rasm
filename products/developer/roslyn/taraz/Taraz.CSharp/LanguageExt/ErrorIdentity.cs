using System.Collections.Concurrent;
using System.Collections.Immutable;
using System.Text.RegularExpressions;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.ControlFlow;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.State;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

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
        ImmutableArray<IMethodSymbol> catchMethods = GetMethods(package.IO, "Catch")
            .RemoveAll(method => method.Parameters is not [{ Type: var condition }, { Type: INamedTypeSymbol { DelegateInvokeMethod.ReturnType: var recovered } }]
                || !IsPredicate(condition) || !IsSame(recovered, package.Kind));
        ImmutableArray<IMethodSymbol> propagates = GetMethods(package.IO, "Map", "Bind", "BindAsync", "Select", "SelectMany", "Fold", "FoldWhile", "FoldUntil",
            "Finally", "Fork", "Post", "RepeatUntil", "RetryUntil");
        ImmutableArray<IMethodSymbol> failures = GetMethods(package.IOModule, "fail");
        ImmutableArray<IMethodSymbol> recovering = GetMethods(package.IO, "Catch", "IfFail", "Combine");
        ImmutableArray<ISymbol> choices = host.Members($"O:LanguageExt.IOExtensions.{WellKnownMemberNames.BitwiseOrOperatorName}");
        bool ReturnsEffect(IParameterSymbol? parameter)
            => parameter?.OriginalDefinition.Type is INamedTypeSymbol type
            && (IsSame(type, package.IO) || (type.DelegateInvokeMethod?.ReturnType is INamedTypeSymbol returned && (IsSame(returned, package.IO) || IsSame(returned, package.Kind))));
        IOperation? EffectSource(IOperation effect)
            => effect switch {
                IAnonymousFunctionOperation function => SingleOperation(function.Body),
                IInvocationOperation { Instance: { } receiver, TargetMethod: var member } when IsOneOf(member, propagates) => receiver,
                IBinaryOperation { OperatorMethod: { } op } when IsOneOf(op, choices) => null,
                _ => package.NarrowedOperand(effect),
            };
        bool MayContainFailure(IOperation outcome)
            => SkipConversions(outcome) switch {
                IInvocationOperation { TargetMethod: var member } => !IsOneOf(member, package.Pures),
                IConversionOperation { OperatorMethod: { ContainingType: var owner } member } when IsSame(owner, package.Fin) || IsSame(owner, package.Either)
                    => package.IsFailureConversion(member),
                IObjectCreationOperation { Type.ContainingType: { } owner } created when IsSame(owner, package.Fin) || IsSame(owner, package.Either)
                    => package.IsRefusal(created),
                _ => true,
            };
        bool CanFailImmediately(IOperation value, DataFlow flow, ImmutableHashSet<IOperation> seen)
            => flow.ReachingDefinitions(value, EffectSource).Any(origin => !seen.Contains(origin) && origin switch {
                IConversionOperation { OperatorMethod.ContainingType: var owner } when IsSame(owner, package.IO) => false,
                IInvocationOperation { TargetMethod: var member } when IsOneOf(member, failures) => true,
                IInvocationOperation { TargetMethod: var member, Arguments: [{ Value: var outcome }] }
                    when IsOneOf(member, package.Lifts) && !Mutations.TakesDelegate(member) => flow.ReachingDefinitions(outcome).Any(MayContainFailure),
                IInvocationOperation { Instance: { } inner, TargetMethod: var member } call when IsOneOf(member, recovering)
                    => seen.Add(origin) is var next && CanFailImmediately(inner, flow, next)
                        && call.Arguments.Any(argument => ReturnsEffect(argument.Parameter) && CanFailImmediately(argument.Value, flow, next)),
                IBinaryOperation { OperatorMethod: { Parameters: [_, { Type: var rhs }] } op, LeftOperand: var left, RightOperand: var right } when IsOneOf(op, choices)
                    => seen.Add(origin) is var next && CanFailImmediately(left, flow, next)
                        && !IsSame(rhs, pureValue) && (!IsSame(rhs, package.Kind) || CanFailImmediately(right, flow, next)),
                _ => !InAssemblyOf(TargetSymbol(origin), package.Prelude),
            });
        return [
            new AnalyzerAction.MemberReference([.. catchMethods], (operation, analysis) =>
                operation is IInvocationOperation {
                    Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, Instance: { } source, SemanticModel: { } model,
                } call
                && !IsCapturedAsSyntax(call, host) && Argument(call, 0) is { } predicate
                && !(Lambda(predicate) is { } function && SingleOperation(function.Body)?.ConstantValue is { HasValue: true, Value: true })
                && CanFailImmediately(source, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), [])
                && call.Arguments.Join(catchFunction.Parameters, static argument => argument.Parameter?.Ordinal, static parameter => parameter.Ordinal,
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

        ImmutableArray<IMethodSymbol> fold = GetMethods(package.Error, "FoldM");
        ImmutableArray<IMethodSymbol> traversals = [.. fold, .. GetMethods(package.Error, "ForAllM")];
        if (traversals.IsEmpty) return [];

        INamedTypeSymbol? sequenceKind = host.Type("T:LanguageExt.Seq");
        INamedTypeSymbol? sequenceExtensions = host.Type("T:LanguageExt.SeqExtensions");
        ImmutableArray<IMethodSymbol> sequenceCasts = GetMethods(sequenceExtensions, "As");
        ImmutableArray<IMethodSymbol> consumers = [.. GetMethods(package.Seq, "ForAll", "Exists"), .. GetMethods(sequenceExtensions, "Choose")];
        ImmutableArray<ISymbol> reducers = host.Members("O:LanguageExt.FoldableExtensions.Fold");
        ImmutableArray<IMethodSymbol> singletons = GetMethods(package.Prelude, "Seq").RemoveAll(static method
            => method is not { TypeParameters: [var element], Parameters: [{ Type: ITypeParameterSymbol input }] }
                || !SymbolEqualityComparer.Default.Equals(element, input));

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
                ? CallGraph.Instance(read)
                : null;
        IOperation? WholeError(IOperation part) => MemberOwner(part, parts) is { } whole ? SkipConversions(whole) : null;
        bool BoundTraversal(IInvocationOperation call, ImmutableArray<IMethodSymbol> methods)
            => (call is { IsVirtual: true, Instance: { } receiver } && SkipConversions(receiver) is { Type: INamedTypeSymbol type } value
                && (type.IsSealed || value is IObjectCreationOperation) ? MemberDispatch.Implementation(type, call.TargetMethod) : call.TargetMethod) is { } target
            && InAssemblyOf(target, package.Error) && OverriddenMembersAndSelf(target).Any(declaration => IsOneOf(declaration, methods));

        IOperation? NarrowSequence(IOperation value)
            => value is IInvocationOperation call && InAssemblyOf(call.TargetMethod, package.Error) && IsOneOf(call.TargetMethod, sequenceCasts) ? Receiver(call) : null;

        bool ReceivesLeaf(IArgumentOperation argument, IInvocationOperation call, IParameterSymbol parameter, DataFlow flow, CancellationToken cancellation)
            => InAssemblyOf(call.TargetMethod, package.Error)
                && argument.Parameter?.OriginalDefinition.Type is INamedTypeSymbol { DelegateInvokeMethod.Parameters: var inputs }
                && (IsOneOf(call.TargetMethod, consumers) ? inputs.Length is 1 && parameter.Ordinal is 0
                    : IsOneOf(call.TargetMethod, reducers) && parameter.Ordinal == inputs.Length - 1)
                && Receiver(call) is { } source
                && OnlyOrigins(source, flow, value => MaterializedFold(value, flow) || MaterializedHelper(value, cancellation), NarrowSequence);

        static ImmutableArray<IOperation> Returns(IBlockOperation body)
            => [.. body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
                .OfType<IReturnOperation>().Select(static exit => exit.ReturnedValue).OfType<IOperation>()];

        static bool OnlyOrigins(IOperation value, DataFlow flow, Func<IOperation, bool> accepts, Func<IOperation, IOperation?>? step = null)
            => flow.ReachingDefinitions(value, step) is { IsEmpty: false } origins && origins.All(accepts);

        bool MaterializedFold(IOperation origin, DataFlow flow, IMethodSymbol? helper = null)
            => origin is IInvocationOperation { TargetMethod.TypeArguments: [var container, var element], Arguments: [{ Value: var folder }] } call
            && IsSame(container, sequenceKind) && InAssemblyOf(container, package.Error) && IsSame(element, package.Error) && BoundTraversal(call, fold)
            && Lambda(folder) is { Symbol.Parameters: [var leaf] } callback && Returns(callback.Body) is { IsEmpty: false } returned
            && returned.All(value => OnlyOrigins(value, flow, result => result is IInvocationOperation emitted
                && (IsSame(emitted.TargetMethod, helper)
                    || (IsOneOf(emitted.TargetMethod, singletons) && Argument(emitted, 0) is { } input
                        && OnlyOrigins(input, flow, item => SymbolEqualityComparer.Default.Equals(Variable(item), leaf)))), NarrowSequence));

        bool MaterializedHelper(IOperation origin, CancellationToken cancellation)
            => origin is IInvocationOperation { IsVirtual: false, TargetMethod: { IsAsync: false, ReturnsByRef: false, ReturnsByRefReadonly: false } method }
            && IsSame(method.ReturnType, package.Seq)
            && host.Declaration(method, cancellation) is { } declaration && DeclaredOperations.Block(declaration) is { } body
            && ControlFlowGraph.Create(Root(body).Syntax, host.Model(body.Syntax.SyntaxTree), cancellation) is { } graph
            && host.Flow(body, graph, cancellation) is var flow && Returns(body) is { IsEmpty: false } returned
            && returned.All(value => OnlyOrigins(value, flow, source => MaterializedFold(source, flow, method), NarrowSequence));

        bool IsSingleError(IOperation origin, DataFlow flow, CancellationToken cancellation)
            => origin is IParameterReferenceOperation { Parameter.ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction } callback } read
                ? FirstAncestor<IAnonymousFunctionOperation>(origin, ancestor => IsSame(ancestor.Symbol, callback)) is { } function
                    && DeclaredOperations.DelegateArgument(function) is { Parent: IInvocationOperation call } argument
                    && ((callback.Parameters.Length is 1 && BoundTraversal(call, traversals)) || ReceivesLeaf(argument, call, read.Parameter, flow, cancellation))
                : IsSingleErrorType(origin.Type) || (TargetSymbol(origin) is IMethodSymbol { Parameters: var parameters } factory
                    && (IsOneOf(factory, package.ErrorFactories) || (factory.MethodKind is MethodKind.Conversion && IsSame(factory.ContainingType, package.Error)))
                    && !(parameters is [{ Type: var input }] && InheritsFrom(input, exception)));

        // --- [COUNTS]

        bool ExcludesAggregate(IPatternOperation pattern, bool outcome)
            => pattern switch {
                INegatedPatternOperation negated => ExcludesAggregate(negated.Pattern, !outcome),
                IBinaryPatternOperation { OperatorKind: var combining, LeftPattern: var left, RightPattern: var right } => outcome == (combining is BinaryOperatorKind.And)
                    ? ExcludesAggregate(left, outcome) || ExcludesAggregate(right, outcome)
                    : ExcludesAggregate(left, outcome) && ExcludesAggregate(right, outcome),
                ITypePatternOperation or IDeclarationPatternOperation => !outcome && IsManyErrors(TypePatterns.MatchedType(pattern)),
                IRecursivePatternOperation { PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true, MatchedType: var type }
                    => !outcome && IsManyErrors(type),
                _ => false,
            };

        bool IsGuardedSingle(IOperation site, ImmutableArray<IOperation> origins, DataFlow flow) {
            bool IsTested(IOperation value)
                => origins is [var origin] && flow.ReachingDefinitions(value, WholeError) is [var other]
                && flow.SameOrigin(origin, other, static property => property.SetMethod is null or { IsInitOnly: true });
            return flow.Guarded(site, (condition, outcome) => SkipConversions(condition) switch {
                IIsTypeOperation { ValueOperand: var value, TypeOperand: var type, IsNegated: var negated } => outcome == negated && IsManyErrors(type) && IsTested(value),
                IIsPatternOperation { Value: var value, Pattern: var pattern } => ExcludesAggregate(pattern, outcome) && IsTested(value),
                _ => false,
            });
        }

        // --- [TYPE_TESTS]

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
        bool CoversManyErrors(IOperation subject, IOperation test) => IsError(subject) && test is IPatternOperation pattern ? ExcludesAggregate(pattern, outcome: false) : TestsManyErrors(test);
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
                .Prepend(pattern).Any(outer => outer switch {
                    IPatternOperation enclosing => IsSame(enclosing.InputType, package.Error) && ExcludesAggregate(enclosing, outcome: true),
                    IPropertySubpatternOperation {
                        Member: IPropertyReferenceOperation head, Parent: IRecursivePatternOperation holder,
                    } => IsSame(holder.InputType, package.Error) && MemberOwner(head, parts) is not null
                        && holder.PropertySubpatterns.Any(count => MemberOwner(count.Member, counts) is not null
                            && count.Pattern is IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: 1 } }),
                    _ => false,
                });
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
               where !origins.All(origin => IsSingleError(origin, flow, analysis.CancellationToken)) && !IsGuardedSingle(test.Site, origins, flow)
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
            => CallGraph.Inputs(call) is var inputs && !inputs.Any(IsEmptyText) ? inputs : [];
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
            => parameter.ContainingSymbol.DeclaringSyntaxReferences.SelectMany(reference => reference.GetSyntax(token) switch {
                ConstructorDeclarationSyntax { Initializer: { } initializer } => initializer.ArgumentList.Arguments.AsEnumerable(),
                TypeDeclarationSyntax { BaseList: { } bases } => bases.Types.OfType<PrimaryConstructorBaseTypeSyntax>().SelectMany(static type => type.ArgumentList.Arguments),
                _ => [],
            }).Select(argument => host.Operation(argument, token)).OfType<IArgumentOperation>()
                .Where(argument => IsSame(Variable(SkipConversions(argument.Value)), parameter)).Select(static argument => argument.Parameter).OfType<IParameterSymbol>();
        bool IsMessage(IParameterSymbol parameter, CancellationToken token)
            => isMessage.GetOrAdd(parameter.OriginalDefinition, key
                => TraverseBreadthFirst<IParameterSymbol>([key], input => BaseParameters(input, token), SymbolEqualityComparer.Default)
                    .Any(target => IsOneOf(target.ContainingType, errorTypes) || IsOneOf(target.ContainingSymbol, package.ErrorFactories)));
        IEnumerable<Diagnostic> Find(IOperation operation, OperationAnalysisContext analysis)
            => from argument in CallGraph.Arguments(operation)
               let literal = SkipConversions(argument.Value)
               where argument.Parameter is { Type.SpecialType: SpecialType.System_String } parameter && literal is { ConstantValue: { HasValue: true, Value: string text } }
                   && literal.DescendantsAndSelf().All(static part => part is ILiteralOperation or IBinaryOperation { OperatorKind: BinaryOperatorKind.Add })
                   && s_placeholder.Matches(text).Cast<Match>().Any(static match => SyntaxFacts.IsValidIdentifier(match.Value.Split([':', ','], count: 2)[0]))
                   && IsMessage(parameter, analysis.CancellationToken)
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
