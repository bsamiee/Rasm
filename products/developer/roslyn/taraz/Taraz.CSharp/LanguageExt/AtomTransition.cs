using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp.Resources;
using Taraz.CSharp.Semantics;
using Taraz.CSharp.State;

namespace Taraz.CSharp.LanguageExt;

// --- [ENTRY_POINTS] --------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class UnsharedGateRule() : CompilationStartAnalyzer(Descriptors.UnsharedGate) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? lockType = host.Type("T:System.Threading.Lock");
        string monitor = $"O:{typeof(Monitor).FullName}";
        ImmutableArray<ISymbol> acquires = host.Members(
            "O:System.Threading.Lock.Enter", "O:System.Threading.Lock.TryEnter", "O:System.Threading.Lock.EnterScope",
            $"{monitor}.{nameof(Monitor.Enter)}", $"{monitor}.{nameof(Monitor.TryEnter)}");
        ImmutableArray<ISymbol> lockCalls = [.. acquires, .. host.Members("O:System.Threading.Lock.Exit", $"{monitor}.{nameof(Monitor.Exit)}")];
        bool IsNewGate(IOperation value)
            => SkipConversions(value) is IObjectCreationOperation { Arguments.IsEmpty: true, Initializer: null, Type: { } type }
            && (type.SpecialType is SpecialType.System_Object || IsSame(type, lockType));
        bool IsLocked(IOperation read)
            => ExplicitParent(read) switch {
                ILockOperation => true,
                IInvocationOperation call => IsOneOf(call.TargetMethod, lockCalls),
                IArgumentOperation { Parameter.Ordinal: 0, Parent: IInvocationOperation call } => IsOneOf(call.TargetMethod, lockCalls),
                _ => false,
            };
        bool IsUnsharedLocal(IOperation gate, CancellationToken cancellation)
            => SkipConversions(gate) is ILocalReferenceOperation { Local: { RefKind: RefKind.None } local }
            && host.Declaration(local, cancellation, gate.SemanticModel) is IVariableDeclaratorOperation declaration
            && References(gate, local).Where(static read => !IsInside<INameOfOperation>(read)).ToImmutableArray() is var reads
            && (declaration.Initializer is { Value: var initial }
                ? IsNewGate(initial) && reads.All(read => IsLocked(read) && ContainingBody(read) == ContainingBody(declaration))
                : reads.Where(IsWrite).ToImmutableArray() is [var write]
                    && write.Parent is ISimpleAssignmentOperation { Target: var target, Value: var assigned } && target == write
                    && IsNewGate(assigned) && ContainingBody(write) == ContainingBody(declaration)
                    && reads.Where(read => read != write).All(read => IsLocked(read) && ContainingBody(read) == ContainingBody(declaration)));
        IEnumerable<Diagnostic> Find(IOperation? gate, CancellationToken cancellation)
            => gate is not null && (IsNewGate(gate) || IsUnsharedLocal(gate, cancellation))
                ? [Diagnostic.Create(Descriptors.UnsharedGate, gate.Syntax.GetLocation(), gate.Syntax)]
                : [];
        return [
            new AnalyzerAction.Operation([OperationKind.Lock], (operation, analysis) => Find(((ILockOperation)operation).LockedValue, analysis.CancellationToken)),
            new AnalyzerAction.MemberReference(acquires, (operation, analysis) => Find(operation is IInvocationOperation call ? Receiver(call) : null, analysis.CancellationToken)),
        ];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class ReadThenSwapRule() : CompilationStartAnalyzer(Descriptors.ReadThenSwap) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        LanguageExtSymbols package = host.Table(static start => new LanguageExtSymbols(start));
        if (package.Prelude is null) return [];

        INamedTypeSymbol? reference = host.Type("T:LanguageExt.Ref`1");
        Mutations mutations = host.Table(static start => new Mutations(start));
        Disposal runtime = host.Table(static start => new Disposal(start));
        ImmutableArray<ISymbol> referenceEquals = host.Members($"M:{typeof(object).FullName}.{nameof(ReferenceEquals)}(System.Object,System.Object)");
        ImmutableArray<IMethodSymbol> optionEquals = GetMethods(package.Option, WellKnownMemberNames.EqualityOperatorName);
        ImmutableArray<IMethodSymbol> optionMatches = GetMethods(package.Option, "Match");
        ImmutableArray<IMethodSymbol> sequenceFilters = GetMethods(package.Seq, "Filter");
        ImmutableArray<ISymbol> folds = host.Members("O:LanguageExt.FoldableExtensions.Fold");
        ImmutableArray<ISymbol> mapLookups = host.Members("M:LanguageExt.HashMap`2.Find(`0)");
        ImmutableArray<ISymbol> mapUpdates = host.Members(
            "M:LanguageExt.HashMap`2.AddOrUpdate(`0,`1)", "M:LanguageExt.HashMap`2.SetItem(`0,`1)", "M:LanguageExt.HashMap`2.Remove(`0)");
        ImmutableArray<ISymbol> optionalSwaps = [.. mutations.CellWrites.OfType<IMethodSymbol>().Where(static method => method.Name is "SwapMaybe" or "SwapMaybeIO")];
        ImmutableArray<ISymbol> optionalWhen = host.Members(MemberRole.OptionalWhen);
        static bool IsStable(IPropertySymbol property) => property is { IsReadOnly: true, GetMethod: { } getter } && IsNonVirtual(getter) && HasBackingField(property);
        bool IsValueEquality(IMethodSymbol? method)
            => method is null || IsOneOf(method, optionEquals)
                || (method is { IsImplicitlyDeclared: true, ContainingType: { IsRecord: true, IsSealed: true } record }
                    && (record.IsValueType || record.BaseType?.SpecialType is SpecialType.System_Object)
                    && GetMethods(record, nameof(Equals)).Any(equals => equals is { IsImplicitlyDeclared: true, Parameters: [{ Type: var input }] }
                        && IsSame(input, record)));
        static IEnumerable<IOperation> AssignedValues(IOperation write)
            => write switch {
                IVariableDeclaratorOperation { Initializer.Value: var value } => [value],
                ICompoundAssignmentOperation assignment => [assignment.Target, assignment.Value],
                IAssignmentOperation { Value: var value } => [value],
                _ => [],
            };
        bool IsSameAttempt(IInvocationOperation call, IOperation receiver, IOperation read)
            => IsSame(receiver.Type, reference) && package.EvaluatesHere(call) && package.EvaluatesHere(read)
            && CallGraph.EnclosingFunction(call) is IAnonymousFunctionOperation function && !function.Symbol.IsAsync
            && CallGraph.EnclosingFunction(read)?.Syntax == function.Syntax
            && DeclaredOperations.DelegateArgument(function) is { } argument && package.IsTransactionCallback(argument);

        IOperation? EarlierRead(IInvocationOperation call, IOperation receiver, DataFlow flow, CancellationToken token) {
            ImmutableArray<IAnonymousFunctionOperation> transitions = [.. call.Arguments.Select(static argument => Lambda(argument.Value)).OfType<IAnonymousFunctionOperation>()];
            IParameterSymbol? current = transitions is [{ Symbol.Parameters: [.., var parameter] }] ? parameter : null;
            bool IsParameter(IOperation value, IParameterSymbol? parameter)
                => IsSame(Variable(SkipConversions(value)), parameter) && flow.Definitions(SkipConversions(value)).IsEmpty;
            bool IsCurrent(IOperation value) => IsParameter(value, current);
            bool replacesValue = call.TargetMethod.Name is "Clear" or "writeIO"
                || (current is not null && !transitions[0].Body.Descendants().Any(IsCurrent));
            bool ReadsReceiver(IOperation value)
                => mutations.CellRead(value) is { } cell && flow.SameOrigin(cell, receiver, IsStable) && !IsSameAttempt(call, receiver, value);
            bool IsOutsideCall(IOperation operation) => !call.Syntax.Span.Contains(operation.Syntax.Span);
            bool PreservesCurrent(IOperation mismatch) => IsCurrent(mismatch) || (IsOneOf(call.TargetMethod, optionalSwaps) && package.IsNone(mismatch));
            (IOperation? Observed, bool Matched) Compared(IOperation left, IOperation right)
                => IsCurrent(left) != IsCurrent(right) ? (IsCurrent(left) ? right : left, true)
                    : (null, SkipConversions(left) is IMemberReferenceOperation { Instance: { } earlier, Member: var projection }
                        && SkipConversions(right) is IMemberReferenceOperation { Instance: { } later, Member: var sameProjection }
                        && IsSame(projection, sameProjection) && IsCurrent(earlier) != IsCurrent(later));
            (IOperation? Observed, bool Matched) ExpectedComparison(IOperation condition, bool equals)
                => SkipConversions(condition) switch {
                    IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var tested } => ExpectedComparison(tested, !equals),
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd, OperatorMethod: null, LeftOperand: var left, RightOperand: var right } when equals
                        => ExpectedComparison(left, equals) is { Matched: true } found ? found : ExpectedComparison(right, equals),
                    IInvocationOperation { TargetMethod: var method, Arguments: [{ Value: var left }, { Value: var right }] }
                        when equals && IsOneOf(method, referenceEquals) => Compared(left, right),
                    IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals, OperatorMethod: var method, LeftOperand: var left, RightOperand: var right } binary
                        when equals == (binary.OperatorKind is BinaryOperatorKind.Equals) && IsValueEquality(method)
                        => Compared(left, right),
                    _ => default,
                };
            IOperation? Origin(IOperation observed)
                => package.BoundSource(SkipConversions(observed), token)
                    ?? (flow.ReachingDefinitions(observed) is [var origin] ? origin : null);
            SyntaxNode? Snapshot(IOperation? observed) => observed is null ? null : Origin(observed)?.Syntax;
            IOperation? LookupMap(IOperation value, IParameterSymbol key)
                => SkipConversions(value) is IInvocationOperation { TargetMethod: var method, Instance: { } map, Arguments: [{ Value: var index }] }
                    && IsOneOf(method, mapLookups) && IsParameter(index, key) ? map : null;
            bool KeepsOtherKeys(IOperation value, IParameterSymbol map, IParameterSymbol key)
                => SkipConversions(value) switch {
                    IParameterReferenceOperation parameter => IsParameter(parameter, map),
                    IInvocationOperation { TargetMethod: var update, Instance: { } owner } edit
                        when IsOneOf(update, mapUpdates) && Argument(edit, 0) is { } index => IsParameter(owner, map) && IsParameter(index, key),
                    IInvocationOperation { TargetMethod: var match, Arguments: [_, _] } choice when IsOneOf(match, optionMatches)
                        => choice.Arguments.All(arm => Lambda(arm.Value) is { } branch && SingleOperation(branch.Body) is { } result && KeepsOtherKeys(result, map, key)),
                    _ => false,
                };
            ImmutableArray<IOperation> GuardedFold(IInvocationOperation fold)
                => IsOneOf(fold.TargetMethod, folds) && CallGraph.Inputs(fold) is [var source, var seed, var reduce]
                    && SkipConversions(source) is IInvocationOperation { TargetMethod: var filterMethod, Instance: { } entries, Arguments: [{ Value: var predicate }] }
                    && IsOneOf(filterMethod, sequenceFilters) && Lambda(predicate) is { Symbol.Parameters: [var testKey] } filter
                    && SingleOperation(filter.Body) is IBinaryOperation { OperatorKind: BinaryOperatorKind.Equals, OperatorMethod: { } equals, LeftOperand: var left, RightOperand: var right }
                    && IsOneOf(equals, optionEquals) && LookupMap(left, testKey) is { } first && LookupMap(right, testKey) is { } second
                    && IsCurrent(first) != IsCurrent(second) && Origin(IsCurrent(first) ? second : first) is { } observed
                    && IsOutsideCall(observed) && ReadsReceiver(observed) && IsCurrent(seed)
                    && Lambda(reduce) is { Symbol.Parameters: [var held, var key] } reducer
                    && SingleOperation(reducer.Body) is { } next && KeepsOtherKeys(next, held, key)
                    ? [entries, seed, reduce] : [];
            IEnumerable<(IOperation Value, bool IsEarlier, SyntaxNode? Snapshot)> Sources((IOperation Value, bool IsEarlier, SyntaxNode? Snapshot) result)
                => result.Value switch {
                    { } read when package.BoundSource(read, token) is { } source && IsOutsideCall(source)
                        && (mutations.CellRead(source) is not null || !package.IsEffect(source.Type)) => [(source, true, result.Snapshot)],
                    ILocalFunctionOperation or INameOfOperation => [],
                    IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                        when PreservesCurrent(whenFalse) && ExpectedComparison(condition, equals: true) is (var expected, true)
                        => [(whenTrue, result.IsEarlier, Snapshot(expected) ?? result.Snapshot), (whenFalse, result.IsEarlier, result.Snapshot)],
                    IConditionalOperation { Condition: var condition, WhenTrue: var whenTrue, WhenFalse: { } whenFalse }
                        when PreservesCurrent(whenTrue) && ExpectedComparison(condition, equals: false) is (var expected, true)
                        => [(whenTrue, result.IsEarlier, result.Snapshot), (whenFalse, result.IsEarlier, Snapshot(expected) ?? result.Snapshot)],
                    IInvocationOperation selection when IsOneOf(call.TargetMethod, optionalSwaps) && IsOneOf(selection.TargetMethod, optionalWhen)
                        && Argument(selection, 0) is { } condition && Argument(selection, 1) is { } accepted && ExpectedComparison(condition, equals: true) is (var expected, true)
                        => [(accepted, result.IsEarlier, Snapshot(expected) ?? result.Snapshot)],
                    IInvocationOperation fold when GuardedFold(fold) is { IsEmpty: false } updates
                        => updates.Select(value => (value, result.IsEarlier, result.Snapshot)),
                    IAnonymousFunctionOperation function => [(function.Body, false, result.Snapshot)],
                    ILocalReferenceOperation or IParameterReferenceOperation
                        => from write in flow.Definitions(result.Value)
                           from value in AssignedValues(write)
                           select (value, result.IsEarlier || IsOutsideCall(write), result.Snapshot),
                    var operation => operation.ChildOperations.Select(child => (child, result.IsEarlier, result.Snapshot)),
                };
            IOperation? DisposedRead()
                => Root(call).Descendants()
                    .Where(step => step.Syntax.SpanStart >= call.Syntax.Span.End
                        && ((step is IInvocationOperation { TargetMethod: var invoked } && runtime.IsDispose(invoked))
                            || (step is IMethodReferenceOperation { Method: var referenced } && runtime.IsDispose(referenced))))
                    .Select(CallGraph.Instance).OfType<IOperation>()
                    .SelectMany(instance => flow.ReachingDefinitions(instance, value => value switch {
                        _ when mutations.CellRead(value) is not null => null,
                        _ when package.BoundSource(value, token) is { } source => source,
                        IInvocationOperation inner => Receiver(inner),
                        IMemberReferenceOperation { Instance: var owner } => owner,
                        IVariableDeclaratorOperation { Parent: IForEachLoopOperation { Collection: var collection } } => collection,
                        IForEachLoopOperation { Collection: var collection } => collection,
                        _ => null,
                    }))
                    .FirstOrDefault(origin => origin.Syntax.Span.End <= call.Syntax.SpanStart && ReadsReceiver(origin));
            return TraverseBreadthFirst(call.Arguments.Where(argument => argument.Value != receiver)
                    .Select(static argument => (argument.Value, IsEarlier: true, Snapshot: (SyntaxNode?)null)), Sources)
                .Where(static result => result.IsEarlier && result.Value.Syntax != result.Snapshot).Select(static result => result.Value).FirstOrDefault(ReadsReceiver)
                ?? (replacesValue ? DisposedRead() : null);
        }

        return [
            new AnalyzerAction.MemberReference([.. mutations.CellWrites], (operation, analysis) =>
                operation is IInvocationOperation call && mutations.CellWritten(call) is { } receiver
                && EarlierRead(call, receiver, host.Flow(call, analysis.GetControlFlowGraph(), analysis.CancellationToken), analysis.CancellationToken) is { } read
                    ? [Diagnostic.Create(Descriptors.ReadThenSwap, call.Syntax.GetLocation(), [read.Syntax.GetLocation()], receiver.Syntax, read.Syntax, call.TargetMethod.Name)]
                    : []),
        ];
    }
}
