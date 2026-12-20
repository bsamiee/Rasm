using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using static Taraz.DataFlow;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ControlFlow(ControlFlowGraph graph, ControlFlow? outer = null) {
    internal closed record Continuation {
        internal sealed record Resume(Step Target, Continuation? Parent) : Continuation;

        internal sealed record Unwind(ControlFlowRegion After, ITypeSymbol? Exception, bool Implicit, Continuation? Parent) : Continuation;

        internal Continuation? Outer => this switch { Resume resume => resume.Parent, Unwind unwind => unwind.Parent };
    }

    internal sealed record Branch(Step From, Step To, int End, IOperation? Condition = null, bool Outcome = false);

    private readonly ConcurrentDictionary<IMethodSymbol, ControlFlow> _nested = new(SymbolEqualityComparer.Default);

    private readonly ConcurrentDictionary<Step, ImmutableArray<Branch>> _successors = new();

    private readonly ConcurrentDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> _definitions = new();

    private readonly ConcurrentDictionary<ISymbol, ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)>> _effects = new(SymbolEqualityComparer.Default);

    private ILookup<BasicBlock, Step>? _steps;

    private ILookup<Step, Branch>? _predecessors;

    private ControlFlow Root => outer?.Root ?? this;

    private INamedTypeSymbol? ExceptionType => field ??= graph.OriginalOperation.SemanticModel?.Compilation.GetTypeByMetadataName(typeof(Exception).FullName);

    internal SourceOperations Source => outer?.Source ?? (field ??= new([.. graph.OriginalOperation.DescendantsAndSelf(static operation => operation is not INameOfOperation)]));

    internal IMethodSymbol? Function => graph.OriginalOperation switch {
        ILocalFunctionOperation local => local.Symbol,
        IAnonymousFunctionOperation lambda => lambda.Symbol,
        _ => null,
    };

    internal IReadOnlyCollection<IOperation> CallSites
        => field ??= graph.OriginalOperation switch {
            ILocalFunctionOperation local => [.. Source.Calls[local.Symbol].SelectMany(Invocations)],
            IAnonymousFunctionOperation lambda => [.. Invocations(lambda)],
            _ => [],
        };

    private IEnumerable<IOperation> Invocations(IOperation function)
        => ExplicitParent(function) is IDelegateCreationOperation creation && ExplicitParent(creation) is { } use
            ? use is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } ? [use]
                : AssignedVariables((use as IVariableInitializerOperation)?.Parent ?? use).ToImmutableArray() is [ILocalSymbol local] && !Source.Writes[local].Skip(1).Any()
                    ? Source.Reads[local].Select(static read => ExplicitParent(read) is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } call ? call : read)
                    : [function]
            : [function];

    internal ControlFlow Containing(IOperation operation, CancellationToken token)
        => operation.SemanticModel is null || (operation == graph.OriginalOperation && outer is null) ? this
            : CallGraph.EnclosingFunction(operation) is not { } function ? Root
            : function == graph.OriginalOperation ? this
            : Containing(function, token).Nested(function, token);

    private ILookup<ISymbol, IFlowAnonymousFunctionOperation> Lambdas
        => field ??= graph.Blocks.SelectMany(static block => block.Operations.Append(block.BranchValue)).SelectMany(static root => root.DescendantsAndSelf())
            .OfType<IFlowAnonymousFunctionOperation>().ToLookup(static ISymbol (lambda) => lambda.Symbol, SymbolEqualityComparer.Default);

    private ControlFlow Nested(IOperation operation, CancellationToken token)
        => operation switch {
            ILocalFunctionOperation { Symbol: var symbol } when graph.LocalFunctions.Contains(symbol, SymbolEqualityComparer.Default)
                => _nested.GetOrAdd(symbol, local => new(graph.GetLocalFunctionControlFlowGraph(local, token), this)),
            IAnonymousFunctionOperation { Symbol: var symbol } when Lambdas[symbol].FirstOrDefault() is { } lambda
                => _nested.GetOrAdd(symbol, _ => new(graph.GetAnonymousFunctionControlFlowGraph(lambda, token), this)),
            _ => this,
        };

    internal ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> Effects(ISymbol variable, CancellationToken token)
        => !Source.HasNestedFunctions ? [] : Root._effects.GetOrAdd(variable, target => (
            from scope in Source.Writes[target].Select(write => Containing(write, token)).Distinct()
            where scope.Function is { IsAsync: false, IsIterator: false } method && !IsSame(method, target.ContainingSymbol)
            let exit = scope.ExitWrites(target, token)
            where !exit.Nearest.IsEmpty
            from call in scope.CallSites
            where call is IInvocationOperation
            select (Call: call, Exit: exit)).ToImmutableDictionary(static pair => pair.Call, static pair => pair.Exit));

    private (ImmutableArray<IOperation> Nearest, bool FromEntry) ExitWrites(ISymbol target, CancellationToken token)
        => Before(graph.OriginalOperation, operation => AssignedVariables(operation).Contains(target, SymbolEqualityComparer.Default), token);

    // --- [EVALUATION]

    internal ImmutableArray<ImmutableArray<IOperation>> Operations
        => field.IsDefault ? field = [
            .. graph.Blocks.Select(block => block.Operations.Append(block.BranchValue).OfType<IOperation>().SelectMany(InEvaluationOrder).Select(Source.Original).ToImmutableArray()),
        ] : field;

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
            .Where(static stack => !stack.IsEmpty && stack.Peek().Expanded).Select(static stack => stack.Peek().Operation);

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

    private ILookup<BasicBlock, Step> Steps(CancellationToken token)
        => _steps ??= TraverseBreadthFirst([new Step(graph.Blocks[0])], step => {
            token.ThrowIfCancellationRequested();
            return Successors(step).Select(static edge => edge.To);
        }).ToLookup(static step => step.Block);

    internal IEnumerable<(Step Step, int Index, int Next)> Points(IOperation operation, CancellationToken token)
        => from point in Locate(operation)
           from step in Steps(token)[point.Block]
           where !step.IsImplicitExit
           select (step, point.Index, point.Next);

    internal bool IsReachable(IOperation operation, CancellationToken token)
        => !Locations.Contains(operation) || Locations[operation].Any(point => Steps(token).Contains(point.Block));

    // --- [PREDECESSORS]

    internal (ImmutableArray<IOperation> Writes, bool FromEntry) Definitions(IOperation site, Func<IOperation, bool> writes, CancellationToken token)
        => _definitions.TryGetValue(site, out (ImmutableArray<IOperation> Writes, bool FromEntry) cached) ? cached : _definitions.GetOrAdd(site, use => Before(use, writes, token));

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(
        IOperation use, Func<IOperation, bool>? matches, CancellationToken token, Func<IOperation, bool, bool>? proves = null) {
        (Step Step, int End, IOperation? Match) Scan(Step step, int end) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> operations = Operations[step.Block.Ordinal];
            return (step, end, matches is null ? null : Enumerable.Range(1, end).Select(offset => operations[end - offset]).FirstOrDefault(matches));
        }

        IEnumerable<Branch> Incoming(Step step)
            => (_predecessors ??= Steps(token).SelectMany(static group => group).SelectMany(source => Successors(source)).ToLookup(static edge => edge.To))[step];

        ImmutableArray<(Step Step, int End, IOperation? Match)> starts = [.. Points(use, token).Select(point => Scan(point.Step, point.Index))];
        ImmutableArray<IOperation?> found = [
            .. TraverseBreadthFirst(starts, current => current.Match is not null ? []
                    : from edge in Incoming(current.Step)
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
               where Raises(operations[index]) || operations[index] is IArgumentOperation { Parameter.RefKind: RefKind.Ref or RefKind.Out }
               from next in Unwind(block.EnclosingRegion, step.Within, exception: null, implicitThrow: true)
               select new Branch(step, next, index),
        ];
    }

    private IEnumerable<Step> Destinations(ControlFlowBranch branch, Continuation? within)
        => branch switch {
            { Semantics: ControlFlowBranchSemantics.ProgramTermination or ControlFlowBranchSemantics.Error } => [],
            { Destination: { } target } => [
                branch.FinallyRegions.Reverse().Aggregate(new Step(target, branch.LeavingRegions.Any(static region => region.Kind is ControlFlowRegionKind.Filter) ? within?.Outer : within),
                    (next, region) => new Step(graph.Blocks[region.FirstBlockOrdinal], new Continuation.Resume(next, within))),
            ],
            { Semantics: ControlFlowBranchSemantics.Throw or ControlFlowBranchSemantics.Rethrow }
                => Unwind(branch.Source.EnclosingRegion, within,
                    branch.Source.BranchValue is { } value && SkipConversions(value) is IObjectCreationOperation creation ? creation.Type : null, implicitThrow: false),
            _ => Resume(within),
        };

    private IEnumerable<Step> Resume(Continuation? within)
        => within switch {
            Continuation.Resume resume => [resume.Target],
            Continuation.Unwind { After: { Kind: ControlFlowRegionKind.FilterAndHandler } handler } pending
                => Handlers(handler, pending.Outer, pending.Exception, pending.Implicit),
            Continuation.Unwind pending => Unwind(pending.After.EnclosingRegion, pending.Outer, pending.Exception, pending.Implicit),
            _ => [],
        };

    private IEnumerable<Step> Unwind(ControlFlowRegion? region, Continuation? within, ITypeSymbol? exception, bool implicitThrow)
        => region switch {
            null or { Kind: ControlFlowRegionKind.Root } => [new(graph.Blocks[^1], IsImplicitExit: implicitThrow)],
            { Kind: ControlFlowRegionKind.Finally } => Unwind(region.EnclosingRegion, within?.Outer, exception, implicitThrow),
            { Kind: ControlFlowRegionKind.Filter } => Resume(within),
            { Kind: ControlFlowRegionKind.Try, EnclosingRegion: { Kind: ControlFlowRegionKind.TryAndFinally, NestedRegions: [.., var cleanup] } attempt }
                => [new(graph.Blocks[cleanup.FirstBlockOrdinal], new Continuation.Unwind(attempt, exception, implicitThrow, within))],
            { Kind: ControlFlowRegionKind.Try, EnclosingRegion.Kind: ControlFlowRegionKind.TryAndCatch } => Handlers(region, within, exception, implicitThrow),
            _ => Unwind(region.EnclosingRegion, within, exception, implicitThrow),
        };

    private IEnumerable<Step> Handlers(ControlFlowRegion after, Continuation? within, ITypeSymbol? exception, bool implicitThrow) {
        ControlFlowRegion attempt = after.EnclosingRegion!;
        bool AcceptsAll(ControlFlowRegion handler)
            => handler.ExceptionType is null or { SpecialType: SpecialType.System_Object } || IsSame(handler.ExceptionType, ExceptionType)
                || (exception is not null && BaseTypesAndSelf(exception).Any(type => SymbolEqualityComparer.Default.Equals(type, handler.ExceptionType)));

        IEnumerable<ControlFlowRegion> choices = attempt.NestedRegions.SkipWhile(region => region != after).Skip(1);
        ControlFlowRegion? last = choices.FirstOrDefault(AcceptsAll);
        return choices.TakeWhile(handler => last is null || handler.FirstBlockOrdinal <= last.FirstBlockOrdinal).Where(handler => exception is null || handler == last)
            .Select(handler => new Step(graph.Blocks[handler.FirstBlockOrdinal], handler.Kind is ControlFlowRegionKind.FilterAndHandler
                ? new Continuation.Unwind(handler, exception, implicitThrow, within) : within))
            .Concat(last is null ? Unwind(attempt.EnclosingRegion, within, exception, implicitThrow) : []);
    }

    private static bool Raises(IOperation operation)
        => operation is IInvocationOperation or IObjectCreationOperation or IPropertyReferenceOperation or IArrayElementReferenceOperation or IArrayCreationOperation
            or IAwaitOperation or IThrowOperation or IEventAssignmentOperation or IDynamicInvocationOperation or IDynamicIndexerAccessOperation or IDynamicMemberReferenceOperation
            or IDynamicObjectCreationOperation or IFunctionPointerInvocationOperation
            or IConversionOperation { OperatorMethod: not null } or IConversionOperation { IsChecked: true } or IConversionOperation { IsImplicit: false, IsTryCast: false }
            or IUnaryOperation { OperatorMethod: not null } or IUnaryOperation { IsChecked: true }
            or IIncrementOrDecrementOperation { OperatorMethod: not null } or IIncrementOrDecrementOperation { IsChecked: true }
            or ICompoundAssignmentOperation { OperatorMethod: not null } or ICompoundAssignmentOperation { IsChecked: true }
            or IBinaryOperation { OperatorMethod: not null } or IBinaryOperation { IsChecked: true }
            or IFieldReferenceOperation { Instance: not (null or IInstanceReferenceOperation) }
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
