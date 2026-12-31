using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using static Taraz.DataFlow;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ControlFlow(ControlFlowGraph graph, ControlFlow? outer = null) {
    internal closed record Continuation {
        internal sealed record Resume(Step Target) : Continuation;
        internal sealed record Filter(ControlFlowRegion Handler, ITypeSymbol? Exception, bool Implicit, ImmutableStack<ControlFlowRegion> Pending) : Continuation;

        internal Continuation? Parent { get; init; }
    }

    internal sealed record Branch(Step From, Step To, int End, IOperation? Condition = null, bool Outcome = false);

    private sealed record Routes(ILookup<BasicBlock, Step> Blocks, ILookup<Step, Branch> Incoming);

    private readonly ConcurrentDictionary<IMethodSymbol, ControlFlow> _nested = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<Step, ImmutableArray<Branch>> _successors = new();
    private readonly ConcurrentDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> _definitions = new();
    private readonly ConcurrentDictionary<ISymbol, ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)>> _effects = new(SymbolEqualityComparer.Default);
    private readonly ConcurrentDictionary<IInvocationOperation, ImmutableArray<IMethodSymbol?>> _targets = new();

    private ImmutableArray<IOperation> _callSites;
    private Routes? _routes;

    internal SourceOperations Source => outer?.Source ?? (field ??= new([.. graph.OriginalOperation.DescendantsAndSelf(static operation => operation is not INameOfOperation)]));

    internal IMethodSymbol? Function => graph.OriginalOperation switch {
        ILocalFunctionOperation local => local.Symbol,
        IAnonymousFunctionOperation lambda => lambda.Symbol,
        _ => null,
    };

    private ControlFlow Root => outer?.Root ?? this;
    private INamedTypeSymbol? ExceptionType => field ??= graph.OriginalOperation.SemanticModel?.Compilation.GetTypeByMetadataName(typeof(Exception).FullName);

    // --- [SCOPES]

    internal ImmutableArray<IOperation> CallSites(CancellationToken token) {
        if (_callSites.IsDefault)
            ImmutableInterlocked.InterlockedInitialize(ref _callSites, graph.OriginalOperation switch {
                ILocalFunctionOperation local => [.. Source.Calls[local.Symbol].SelectMany(site => Invocations(site, token)).Distinct()],
                IAnonymousFunctionOperation lambda => [.. Invocations(lambda, token).Distinct()],
                _ => [],
            });
        return _callSites;
    }

    internal ControlFlow Containing(IOperation operation, CancellationToken token)
        => operation.SemanticModel is null || (outer is null && operation == graph.OriginalOperation) ? this
            : Iterate(operation.Parent, static ancestor => ancestor.Parent)
                .Where(static ancestor => ancestor is ILocalFunctionOperation or IAnonymousFunctionOperation).Reverse()
                .Aggregate(Root, (scope, function) => scope.Nested(function, token));

    internal ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> Effects(ISymbol variable, CancellationToken token)
        => Source.HasNestedFunctions ? Root._effects.GetOrAdd(variable, target => Root.Summarize(target, token)) : [];

    private ILookup<ISymbol, IFlowAnonymousFunctionOperation> Lambdas
        => field ??= graph.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue)).SelectMany(static root => root.DescendantsAndSelf())
            .OfType<IFlowAnonymousFunctionOperation>().ToLookup(static ISymbol (lambda) => lambda.Symbol, SymbolEqualityComparer.Default);

    private IEnumerable<IOperation> Invocations(IOperation function, CancellationToken token) {
        IEnumerable<IOperation> CopiesOf(IOperation write)
            => from variable in AssignedVariables(write)
               let home = Containing(write, token)
               from read in Source.Reads[variable]
               let scope = Containing(read, token)
               where scope != home || scope.Before(read, operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default), token).Nearest.Contains(write)
               select read;
        return function is IInvocationOperation ? [function]
            : from use in Copies(function, CopiesOf, terminal: true)
              select ExplicitParent(use) switch {
                  IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } receiver } call
                      when SkipConversions(receiver) == SkipConversions(use) => call,
                  IConditionalAccessOperation { WhenNotNull: var rest } => rest.DescendantsAndSelf().OfType<IInvocationOperation>().FirstOrDefault(call => call is {
                      TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: IConditionalAccessInstanceOperation receiver,
                  } && ConditionalReceiver(receiver) is { } source && SkipConversions(source) == SkipConversions(use)) ?? use,
                  _ => use,
              };
    }

    private ControlFlow Nested(IOperation operation, CancellationToken token)
        => operation switch {
            ILocalFunctionOperation { Symbol: var symbol } when graph.LocalFunctions.Contains(symbol, SymbolEqualityComparer.Default)
                => _nested.GetOrAdd(symbol, local => new(graph.GetLocalFunctionControlFlowGraph(local, token), this)),
            IAnonymousFunctionOperation { Symbol: var symbol } when Lambdas[symbol].FirstOrDefault() is { } lambda
                => _nested.GetOrAdd(symbol, _ => new(graph.GetAnonymousFunctionControlFlowGraph(lambda, token), this)),
            _ => this,
        };

    private ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> Summarize(ISymbol variable, CancellationToken token) {
        bool Writes(IOperation operation) => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default);
        bool SharesVariable(ControlFlow scope) => scope.Function is { IsAsync: false, IsIterator: false } method && !IsSame(method, variable.ContainingSymbol);
        IEnumerable<ControlFlow> Callers(ControlFlow scope)
            => scope.CallSites(token).OfType<IInvocationOperation>().Select(site => Containing(site, token)).Where(SharesVariable);

        ImmutableArray<ControlFlow> scopes = [.. TraverseBreadthFirst(Source.Writes[variable].Select(write => Containing(write, token)).Where(SharesVariable), Callers)];
        ILookup<IOperation, ControlFlow> targets = scopes.SelectMany(scope => scope.CallSites(token).OfType<IInvocationOperation>().Select(call => (Call: call, Scope: scope)))
            .ToLookup(static row => (IOperation)row.Call, static row => row.Scope);
        ImmutableArray<(IOperation Call, ImmutableArray<ControlFlow> Scopes)> definitive = [
            .. from call in targets
               let possible = Root._targets.GetOrAdd((IInvocationOperation)call.Key, invocation => invocation is { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } receiver }
                   ? [.. new DataFlow(Containing(invocation, token), token).LocalOrigins(receiver).Select(CallGraph.DelegateMethod)] : [invocation.TargetMethod])
               where !possible.IsEmpty && possible.All(method => call.Any(scope => IsSame(scope.Function, method)))
               select (call.Key, call.ToImmutableArray()),
        ];
        ImmutableHashSet<IOperation>? RequireWrites(ImmutableHashSet<IOperation> required) {
            ImmutableHashSet<ControlFlow> overwrites = [.. scopes.Where(scope => scope.ExitWrites(operation => Writes(operation) || required.Contains(operation), token) is ( { IsEmpty: false }, false))];
            ImmutableHashSet<IOperation> next = required.Union(definitive.Where(call => call.Scopes.All(overwrites.Contains)).Select(static call => call.Call));
            return next.Count > required.Count ? next : null;
        }

        ImmutableHashSet<IOperation> alwaysWrites = Iterate(ImmutableHashSet<IOperation>.Empty, RequireWrites).Last();
        Dictionary<ControlFlow, ImmutableArray<IOperation>> exits = scopes.ToDictionary(static scope => scope,
            scope => scope.ExitWrites(operation => Writes(operation) || targets.Contains(operation), token, operation => targets.Contains(operation) && !alwaysWrites.Contains(operation)).Nearest);
        return targets.ToImmutableDictionary(static call => call.Key, call => (
            TraverseBreadthFirst(call.SelectMany(scope => exits[scope]), operation => targets[operation].SelectMany(scope => exits[scope]))
                .Where(Writes).ToImmutableArray(),
            !alwaysWrites.Contains(call.Key)));
    }

    private (ImmutableArray<IOperation> Nearest, bool FromEntry) ExitWrites(Func<IOperation, bool> writes, CancellationToken token, Func<IOperation, bool>? through = null)
        => Before(graph.OriginalOperation, writes, token, through: through, normalExit: true);

    // --- [EVALUATION]

    internal ImmutableArray<ImmutableArray<IOperation>> Operations
        => field.IsDefault ? field = [
            .. graph.Blocks.Select(block => block.Operations.Append(block.BranchValue).OfType<IOperation>().SelectMany(InEvaluationOrder).Select(Source.Original).ToImmutableArray()),
        ] : field;

    internal static ImmutableArray<IOperation> Alternatives(IOperation value)
        => value switch {
            IConditionalOperation { Condition.ConstantValue: { HasValue: true, Value: bool test }, WhenTrue: var yes, WhenFalse: { } no } => [test ? yes : no],
            IConditionalOperation { WhenTrue: var yes, WhenFalse: { } no } => [yes, no],
            ISwitchExpressionOperation choice => [.. choice.Arms.Where(static arm => arm.Guard?.ConstantValue is not { HasValue: true, Value: false }).Select(static arm => arm.Value)],
            ICoalesceOperation { Value: { ConstantValue.HasValue: true } first, WhenNull: var fallback } => [IsNullConstant(first) ? fallback : first],
            ICoalesceOperation { Value: var first, WhenNull: var fallback } => [first, fallback],
            ICoalesceAssignmentOperation { Target: var target, Value: var fallback } => [target, fallback],
            _ => default,
        };

    internal IEnumerable<(Step Step, int Index, int Next)> Points(IOperation operation, CancellationToken token, bool normalExit = false)
        => from point in Locate(operation)
           from step in Paths(token).Blocks[point.Block]
           where !step.IsImplicitExit && (!normalExit || !step.IsExplicitThrow)
           select (step, point.Index, point.Next);

    internal bool IsReachable(IOperation operation, CancellationToken token)
        => Locate(operation).ToImmutableArray() is var points && (points.IsEmpty || points.Any(point => Paths(token).Blocks.Contains(point.Block)));

    private ILookup<IOperation, (BasicBlock Block, int Index, int Next)> Locations
        => field ??= graph.Blocks.SelectMany(block => Operations[block.Ordinal].Select((operation, index) => (operation, block, index)))
            .ToLookup(static item => item.operation, static item => (item.block, item.index, item.index + 1));

    private ILookup<SyntaxNode, IFlowCaptureReferenceOperation> Captures
        => field ??= Locations.Select(static group => group.Key).OfType<IFlowCaptureReferenceOperation>().ToLookup(static read => read.Syntax);

    private static IEnumerable<IOperation> InEvaluationOrder(IOperation root)
        => Iterate(ImmutableStack.Create((Operation: root, Expanded: false)), static stack => stack.IsEmpty ? null
                : stack.Peek() is (var operation, false)
                    ? operation.ChildOperations.Reverse().Aggregate(stack.Pop().Push((operation, true)), static (pending, child) => pending.Push((child, false)))
                    : stack.Pop())
            .Where(static stack => !stack.IsEmpty && stack.Peek().Expanded).Select(static stack => stack.Peek().Operation)
            .SelectMany(static IEnumerable<IOperation> (operation) => operation is IArgumentOperation argument && WritesOnReturn(argument)
                && argument.Parent is IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation or IFunctionPointerInvocationOperation
                    ? [] : CallGraph.Arguments(operation).Where(WritesOnReturn).Cast<IOperation>().Prepend(operation));

    private static bool WritesOnReturn(IArgumentOperation argument) => argument.Parameter?.RefKind is RefKind.Out or RefKind.Ref;

    private IEnumerable<(BasicBlock Block, int Index, int Next)> Locate(IOperation operation) {
        if (Locations.Contains(operation)) return Locations[operation];
        if (operation == graph.OriginalOperation) return [(graph.Blocks[^1], 0, 0)];
        if (Captures.Contains(operation.Syntax)) return Captures[operation.Syntax].SelectMany(read => Locations[read]);

        ImmutableArray<IOperation> results = operation switch {
            IConditionalAccessOperation access => [access.Operation, access.WhenNotNull],
            IConditionalOperation { WhenFalse: null } branch => [branch.Condition, branch.WhenTrue],
            IBinaryOperation { OperatorKind: BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr } binary => [binary.LeftOperand, binary.RightOperand],
            _ => Alternatives(operation),
        };
        return (results.IsDefault
            ? operation.ChildOperations.Reverse().Select(Locate).FirstOrDefault(static points => points.Any()) ?? []
            : results.Where(static result => SkipConversions(result) is not IThrowOperation).SelectMany(Locate))
            .Select(static point => (point.Block, point.Next, point.Next));
    }

    private Routes Paths(CancellationToken token) => Volatile.Read(ref _routes) ?? BuildPaths(token);

    private Routes BuildPaths(CancellationToken token) {
        ILookup<BasicBlock, Step> blocks = TraverseBreadthFirst([new Step(graph.Blocks[0])], step => {
            token.ThrowIfCancellationRequested();
            return Successors(step).Select(static edge => edge.To);
        }).ToLookup(static step => step.Block);
        Routes completed = new(blocks, blocks.SelectMany(static group => group).SelectMany(step => Successors(step)).ToLookup(static edge => edge.To));
        return Interlocked.CompareExchange(ref _routes, completed, comparand: null) ?? completed;
    }

    // --- [PREDECESSORS]

    internal (ImmutableArray<IOperation> Writes, bool FromEntry) Definitions(IOperation site, Func<IOperation, bool> writes, CancellationToken token, Func<IOperation, bool>? through = null)
        => _definitions.GetOrAdd(site, use => Before(use, writes, token, through: through));

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(
        IOperation use, Func<IOperation, bool>? matches, CancellationToken token, Func<IOperation, bool, bool>? proves = null,
        Func<IOperation, bool>? through = null, bool normalExit = false) {
        (Step Step, int Index, IOperation? Match) Scan(Step step, int end) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> operations = Operations[step.Block.Ordinal];
            for (int index = end - 1; matches is not null && index >= 0; index--)
                if (matches(operations[index])) return (step, index, operations[index]);
            return (step, 0, null);
        }

        ImmutableArray<(Step Step, int Index, IOperation? Match)> starts = [.. Points(use, token, normalExit).Select(point => Scan(point.Step, point.Index))];
        ImmutableArray<IOperation?> found = [
            .. TraverseBreadthFirst(starts, current => current.Match is { } match ? through?.Invoke(match) is true ? [Scan(current.Step, current.Index)] : []
                    : from edge in Paths(token).Incoming[current.Step]
                      where edge.Condition is not { } condition || proves?.Invoke(condition, edge.Outcome) is not true
                      select Scan(edge.From, edge.End))
                .Where(static current => current.Match is not null || current.Step.Block.Kind is BasicBlockKind.Entry).Select(static current => current.Match).Distinct(),
        ];
        return ([.. found.OfType<IOperation>()], starts.IsEmpty || found.Contains(null));
    }

    // --- [SUCCESSORS]

    internal ImmutableArray<Branch> Successors(Step step)
        => _successors.TryGetValue(step, out ImmutableArray<Branch> edges) ? edges : _successors.GetOrAdd(step, Branches);

    private ImmutableArray<Branch> Branches(Step step) {
        BasicBlock block = step.Block;
        ImmutableArray<IOperation> operations = Operations[block.Ordinal];
        IOperation? condition = block is { ConditionKind: not ControlFlowConditionKind.None, BranchValue: { } value } ? Source.Original(value) : null;
        IEnumerable<Branch> Follow(ControlFlowBranch? branch, bool outcome)
            => branch is null || (condition?.ConstantValue is { HasValue: true, Value: bool constant } && constant != outcome)
                ? []
                : Destinations(branch, step.Within).Where(static next => next.Block.IsReachable || next.Block.Kind is BasicBlockKind.Exit)
                    .Select(next => new Branch(step, next, operations.Length, condition, outcome));
        bool whenTrue = block.ConditionKind is ControlFlowConditionKind.WhenTrue;
        return [
            .. Follow(block.ConditionalSuccessor, whenTrue),
            .. Follow(block.FallThroughSuccessor, !whenTrue),
            .. from index in Enumerable.Range(0, operations.Length)
               where Raises(operations[index]) || (operations[index] is IArgumentOperation argument && WritesOnReturn(argument))
               from next in Unwind(block.EnclosingRegion, step.Within, exception: null, implicitThrow: true, [])
               select new Branch(step, next, index),
        ];
    }

    private IEnumerable<Step> Destinations(ControlFlowBranch branch, Continuation? within)
        => branch switch {
            { Semantics: ControlFlowBranchSemantics.ProgramTermination or ControlFlowBranchSemantics.Error } => [],
            { Destination: { } target } when within is Continuation.Filter filter && branch.LeavingRegions.Any(static region => region.Kind is ControlFlowRegionKind.Filter)
                => [CleanupBefore(new(target, filter.Parent), filter.Pending, filter.Parent)],
            { Destination: { } target } => [CleanupBefore(new(target, within), branch.FinallyRegions.Reverse(), within)],
            { Semantics: ControlFlowBranchSemantics.Throw or ControlFlowBranchSemantics.Rethrow }
                => Unwind(branch.Source.EnclosingRegion, within,
                    branch.Source.BranchValue is { } value && SkipConversions(value) is IObjectCreationOperation creation ? creation.Type : null,
                    implicitThrow: false, []),
            _ => Resume(within),
        };

    private Step CleanupBefore(Step target, IEnumerable<ControlFlowRegion> outermostFirst, Continuation? within)
        => outermostFirst.Aggregate(target, (next, region) => new Step(graph.Blocks[region.FirstBlockOrdinal], new Continuation.Resume(next) { Parent = within }));

    private IEnumerable<Step> Resume(Continuation? within)
        => within switch {
            Continuation.Resume resume => [resume.Target],
            Continuation.Filter filter => Handlers(filter.Handler, filter.Parent, filter.Exception, filter.Implicit, filter.Pending),
            _ => [],
        };

    private IEnumerable<Step> Unwind(ControlFlowRegion? region, Continuation? within, ITypeSymbol? exception, bool implicitThrow, ImmutableStack<ControlFlowRegion> pending)
        => region switch {
            null or { Kind: ControlFlowRegionKind.Root } => [CleanupBefore(new(graph.Blocks[^1], IsImplicitExit: implicitThrow, IsExplicitThrow: !implicitThrow), pending, within)],
            { Kind: ControlFlowRegionKind.Finally } => Unwind(region.EnclosingRegion, within?.Parent, exception, implicitThrow, pending),
            { Kind: ControlFlowRegionKind.Filter } => Resume(within),
            { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndFinally, NestedRegions: [.., var cleanup] } attempt }
                => Unwind(attempt.EnclosingRegion, within, exception, implicitThrow, pending.Push(cleanup)),
            { Kind: ControlFlowRegionKind.Try, EnclosingRegion.Kind: ControlFlowRegionKind.TryAndCatch } => Handlers(region, within, exception, implicitThrow, pending),
            _ => Unwind(region.EnclosingRegion, within, exception, implicitThrow, pending),
        };

    private IEnumerable<Step> Handlers(ControlFlowRegion after, Continuation? within, ITypeSymbol? exception, bool implicitThrow, ImmutableStack<ControlFlowRegion> pending) {
        ControlFlowRegion attempt = after.EnclosingRegion!;
        bool AcceptsAll(ControlFlowRegion handler)
            => handler.ExceptionType is null or { SpecialType: SpecialType.System_Object } || IsSame(handler.ExceptionType, ExceptionType)
                || (exception is not null && BaseTypesAndSelf(exception).Any(type => SymbolEqualityComparer.Default.Equals(type, handler.ExceptionType)));

        IEnumerable<ControlFlowRegion> choices = attempt.NestedRegions.SkipWhile(region => region != after).Skip(1);
        ControlFlowRegion? last = choices.FirstOrDefault(AcceptsAll);
        return choices.TakeWhile(handler => last is null || handler.FirstBlockOrdinal <= last.FirstBlockOrdinal).Where(handler => exception is null || handler == last)
            .Select(handler => handler.Kind is ControlFlowRegionKind.FilterAndHandler
                ? new Step(graph.Blocks[handler.FirstBlockOrdinal], new Continuation.Filter(handler, exception, implicitThrow, pending) { Parent = within })
                : CleanupBefore(new(graph.Blocks[handler.FirstBlockOrdinal], within), pending, within))
            .Concat(last is null ? Unwind(attempt.EnclosingRegion, within, exception, implicitThrow, pending) : []);
    }

    private static bool Raises(IOperation operation)
        => operation is IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation or IImplicitIndexerReferenceOperation or IArrayElementReferenceOperation or IArrayCreationOperation
            or IAwaitOperation or IThrowOperation or IEventAssignmentOperation or IDynamicInvocationOperation or IDynamicIndexerAccessOperation or IDynamicMemberReferenceOperation
            or IDynamicObjectCreationOperation or IFunctionPointerInvocationOperation
            or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsChecked: true } or IConversionOperation { Conversion.IsUnion: true }
            or IConversionOperation { IsImplicit: false, IsTryCast: false, Conversion: { IsIdentity: false, IsImplicit: false, IsNumeric: false } }
            or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
            or IIncrementOrDecrementOperation { OperatorMethod: not null } or IIncrementOrDecrementOperation { IsChecked: true }
            or ICompoundAssignmentOperation { OperatorMethod: not null } or ICompoundAssignmentOperation { IsChecked: true }
            or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
            or IFieldReferenceOperation { Instance: { Type.IsReferenceType: true } and not (IInstanceReferenceOperation or IObjectCreationOperation) }
        or ({ Type.SpecialType: not (SpecialType.System_Double or SpecialType.System_Single) }
            and (IBinaryOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder }
                or ICompoundAssignmentOperation { OperatorKind: BinaryOperatorKind.Divide or BinaryOperatorKind.Remainder }));
}

internal sealed class SourceOperations(ImmutableArray<IOperation> operations) {
    private readonly ImmutableArray<IOperation> _operations = operations;

    internal bool HasNestedFunctions { get; } = operations.Any(static operation => operation is IAnonymousFunctionOperation or ILocalFunctionOperation);

    internal ILookup<ISymbol, IOperation> Writes
        => field ??= _operations.SelectMany(static operation => AssignedVariables(operation).Select(variable => (Variable: variable, Write: operation)))
            .ToLookup(static row => row.Variable, static row => row.Write, SymbolEqualityComparer.Default);

    internal ILookup<ISymbol, IOperation> Reads
        => field ??= _operations.Where(static operation => Variable(operation) is not null && !IsWriteOnly(operation))
            .ToLookup(static operation => Variable(operation)!, SymbolEqualityComparer.Default);

    internal ILookup<ISymbol, IOperation> Calls
        => field ??= _operations.Where(static operation => TargetSymbol(operation) is IMethodSymbol { MethodKind: MethodKind.LocalFunction })
            .ToLookup(static operation => TargetSymbol(operation)!, DeclarationComparer.s_shared);

    private ILookup<(SyntaxNode Syntax, OperationKind Kind), IOperation> BySyntax => field ??= _operations.ToLookup(static operation => (operation.Syntax, LoweredKind(operation.Kind)));

    internal IOperation Original(IOperation lowered)
        => BySyntax[(lowered.Syntax, LoweredKind(lowered.Kind))].FirstOrDefault(operation => (operation, lowered) switch {
            (IVariableDeclaratorOperation declared, ISimpleAssignmentOperation assigned) => IsSame(declared.Symbol, Variable(assigned.Target)),
            (IAnonymousFunctionOperation function, IFlowAnonymousFunctionOperation lambda) => IsSame(function.Symbol, lambda.Symbol),
            (ICoalesceAssignmentOperation, ISimpleAssignmentOperation) => true,
            _ => operation.Kind == lowered.Kind && SymbolEqualityComparer.Default.Equals(SymbolOf(operation), SymbolOf(lowered))
                && SymbolEqualityComparer.Default.Equals(operation.Type, lowered.Type),
        }) ?? lowered;

    private static OperationKind LoweredKind(OperationKind kind)
        => kind switch {
            OperationKind.AnonymousFunction => OperationKind.FlowAnonymousFunction,
            OperationKind.VariableDeclarator or OperationKind.CoalesceAssignment => OperationKind.SimpleAssignment,
            _ => kind,
        };

    private static ISymbol? SymbolOf(IOperation operation) => TargetSymbol(operation) ?? Variable(operation) ?? (operation as IArgumentOperation)?.Parameter;
}
