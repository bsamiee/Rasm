using System.Collections.Immutable;
using System.Numerics;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class DataFlow(ControlFlow graph, CancellationToken token) {
    internal sealed record Step(BasicBlock Block, ControlFlow.Continuation? Within = null, bool IsImplicitExit = false, bool IsExplicitThrow = false);

    private readonly record struct Acquisitions(int Depth, BigInteger Accepted, BigInteger Refused) {
        internal bool HasOutcomes => !Accepted.IsZero || !Refused.IsZero;

        internal Acquisitions AfterOpening(BigInteger flag, bool succeeds, int limit)
            => succeeds ? new(Math.Min(limit, Depth + 1), Accepted | flag, Refused & ~flag)
                : new(Depth, Accepted & ~flag, Refused | flag);

        internal bool Refutes(BigInteger flag, bool outcome) => !((outcome ? Refused : Accepted) & flag).IsZero;
    }

    private sealed record Run(Step Step, ImmutableArray<IOperation> Operations, int Start, int End, Acquisitions Acquired, bool Nested) {
        internal IEnumerable<IOperation> Values => Operations.Skip(Start).Take(End - Start);
    }

    // --- [DEFINITIONS]

    internal ImmutableArray<IOperation> Definitions(IOperation read)
        => read is IFlowCaptureReferenceOperation { Id: var id }
            ? graph.Definitions(read, operation => operation is IFlowCaptureOperation capture && capture.Id.Equals(id), token).Writes
            : Variable(read) is { } variable ? FindDefinitions(read, variable).Writes
            : [];

    internal ImmutableArray<IOperation> Reads(IOperation write)
        => [.. AssignedVariables(write).SelectMany(variable => graph.Source.Reads[variable].Where(read => FindDefinitions(read, variable).Writes.Contains(write))).Distinct()];

    internal ImmutableArray<(IOperation Read, Step? Along)> Carries(IOperation write, Step? along) {
        ControlFlow scope = graph.Containing(write, token);
        return [
            .. from variable in AssignedVariables(write)
               where graph.Source.Reads.Contains(variable)
               from run in Forward(write, operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default), along: along)
               from read in run.Values
               where SymbolEqualityComparer.Default.Equals(Variable(read), variable) && !IsWriteOnly(read)
               select (read, (Step?)run.Step),
            .. graph.Source.HasNestedFunctions ? Reads(write).Where(read => graph.Containing(read, token) != scope).Select(static read => (read, (Step?)null)) : [],
        ];
    }

    internal ImmutableArray<IOperation> ReachingDefinitions(IOperation value, Func<IOperation, IOperation?>? step = null, Func<IOperation, bool>? stop = null)
        => Origins(value, FindDefinitions, step, stop);

    internal ImmutableArray<IOperation> LocalOrigins(IOperation value)
        => Origins(value, (read, variable) => {
            (ImmutableArray<IOperation> writes, bool entered) = Before(read, operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default));
            IOperation body = ContainingBody(read);
            return (writes, entered || graph.Source.Writes[variable].Any(write => ContainingBody(write) != body));
        });

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) MemberWrites(IOperation use, IOperation creation, ISymbol? member)
        => Before(use, step => step is ISimpleAssignmentOperation { Target: IMemberReferenceOperation target } write && IsSame(target.Member, member) && Sets(write, creation));

    internal bool Sets(ISimpleAssignmentOperation assignment, IOperation creation)
        => assignment.Target is IMemberReferenceOperation { Instance: var instance }
        && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
            ? FirstAncestor<IObjectCreationOperation>(assignment)?.Syntax == creation.Syntax
            : instance is not null && ReachingDefinitions(instance).Any(origin => origin.Syntax == creation.Syntax));

    private (ImmutableArray<IOperation> Writes, bool FromEntry) FindDefinitions(IOperation read, ISymbol variable) {
        ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> effects = graph.Effects(variable, token);
        bool Writes(IOperation operation) => effects.ContainsKey(operation) || AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default);
        bool Through(IOperation operation) => effects.TryGetValue(operation, out (ImmutableArray<IOperation> Writes, bool FromEntry) effect) && effect.FromEntry;
        (ImmutableArray<IOperation> Writes, bool FromEntry, ImmutableArray<IOperation> Callers) Inspect(IOperation site) {
            ControlFlow scope = graph.Containing(site, token);
            (ImmutableArray<IOperation> nearest, bool entered) = site == read ? scope.Definitions(site, Writes, token, Through) : scope.Before(site, Writes, token, through: Through);
            bool captured = entered && scope.Function is { } function && !IsSame(function, variable.ContainingSymbol);
            return (nearest, entered && !captured, captured ? scope.CallSites(token) : []);
        }

        IEnumerable<IOperation> Expand(IOperation operation) => effects.TryGetValue(operation, out (ImmutableArray<IOperation> Writes, bool FromEntry) effect) ? effect.Writes : [operation];
        (ImmutableArray<IOperation> writes, bool fromEntry, ImmutableArray<IOperation> callers) = Inspect(read);
        if (callers.IsEmpty) return (effects.IsEmpty ? writes : [.. writes.SelectMany(Expand).Distinct()], fromEntry && variable is IParameterSymbol);

        Dictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry, ImmutableArray<IOperation> Callers)> visited = new() { [read] = (writes, fromEntry, callers) };
        ImmutableArray<IOperation> sites = [.. TraverseBreadthFirst([read], site => site == read ? callers : (visited[site] = Inspect(site)).Callers)];
        return ([
            .. sites.SelectMany(site => visited[site].Writes)
                .Concat(sites.Skip(1).Where(static site => site is not IInvocationOperation).SelectMany(site => Forward(site, static _ => false, inferConditions: false))
                    .SelectMany(static run => run.Values).Where(Writes))
                .SelectMany(Expand).Distinct(),
        ], variable is IParameterSymbol && sites.Any(site => visited[site].FromEntry));
    }

    private ImmutableArray<IOperation> Origins(IOperation value,
        Func<IOperation, ISymbol, (ImmutableArray<IOperation> Writes, bool FromEntry)> definitions, Func<IOperation, IOperation?>? step = null,
        Func<IOperation, bool>? stop = null)
        => [.. TraverseBreadthFirst([(Value: value, Ends: false)], row => row.Ends ? [] : OriginSteps(row.Value, definitions, step, stop))
            .Where(static row => row.Ends).Select(static row => row.Value)];

    private IEnumerable<(IOperation Value, bool Ends)> OriginSteps(IOperation value,
        Func<IOperation, ISymbol, (ImmutableArray<IOperation> Writes, bool FromEntry)> definitions, Func<IOperation, IOperation?>? step, Func<IOperation, bool>? stop) {
        IEnumerable<(IOperation Value, bool Ends)> Continue(params ImmutableArray<IOperation> sources)
            => from source in sources
               where SkipConversions(source) is not IThrowOperation
               let reachable = graph.Containing(source, token).IsReachable(source, token)
               where reachable || stop is not null
               select (source, !reachable);
        IEnumerable<(IOperation Value, bool Ends)> Stop() => [(value, true)];
        return value switch {
            _ when stop?.Invoke(value) is true => Stop(),
            _ when step?.Invoke(value) is { } source && source != value => Continue(source),
            IConversionOperation { OperatorMethod: null, Conversion.IsUnion: false, Operand: var operand } => Continue(operand),
            IDelegateCreationOperation { Target: var target } => Continue(target),
            IFlowCaptureOperation capture => Continue(graph.Source.Original(capture.Value)),
            ITranslatedQueryOperation { Operation: var query } => Continue(query),
            ISimpleAssignmentOperation { Value: var assigned } => Continue(assigned),
            IVariableDeclaratorOperation { Initializer.Value: var initial } => Continue(initial),
            IConditionalAccessOperation access => IsNullConstant(access.Operation) ? Stop() : Continue(access.WhenNotNull).Concat(Stop()),
            _ when ControlFlow.Alternatives(value) is { IsDefault: false } alternatives => Continue(alternatives),
            IPropertyReferenceOperation {
                Instance: { } nullable,
                Property: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.Value) },
            }
                => Continue(nullable),
            IInvocationOperation {
                Instance: { } nullable, TargetMethod: { ContainingType.OriginalDefinition.SpecialType: SpecialType.System_Nullable_T, Name: nameof(Nullable<>.GetValueOrDefault) },
                Arguments: var arguments,
            } => Continue([nullable, .. arguments.Select(static argument => argument.Value)]).Concat(arguments.IsEmpty ? Stop() : []),
            IPatternOperation pattern when MatchedValue(pattern) is { } matched => Continue(matched),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput } when SkipConversions(value) is var matched && matched != value => Continue(matched),
            IConditionalAccessInstanceOperation instance when ConditionalReceiver(instance) is { } receiver => Continue(receiver),
            IFlowCaptureReferenceOperation => Continue([.. Definitions(value).OfType<IFlowCaptureOperation>().Select(capture => graph.Source.Original(capture.Value))]),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref, Value: var argument } => Continue(argument).Concat(Stop()),
            _ when OriginVariable(value) is { } variable && definitions(value, variable) is ( { IsEmpty: false } writes, var fromEntry)
                => Continue([.. writes.Select(write => AssignedValue(write, variable))]).Concat(fromEntry ? Stop() : []),
            _ => Stop(),
        };
    }

    private static IOperation AssignedValue(IOperation write, ISymbol variable)
        => write switch {
            IDeconstructionAssignmentOperation { Target: var target, Value: var value } => AssignedElement(target, value, variable) ?? write,
            IForEachLoopOperation { LoopControlVariable: var target } => AssignedElement(target, value: null, variable) ?? write,
            _ => write,
        };

    private static IOperation? AssignedElement(IOperation target, IOperation? value, ISymbol variable)
        => (target, value is null ? null : SkipConversions(value)) switch {
            (IDeclarationExpressionOperation { Expression: var declaration }, _) => AssignedElement(declaration, value, variable),
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, (left, right) => AssignedElement(left, right, variable)).LastOrDefault(static element => element is not null),
            (ITupleOperation { Elements: var targets }, _) => targets.Select(left => AssignedElement(left, value: null, variable)).LastOrDefault(static element => element is not null),
            _ => IsSame(Variable(target), variable) ? value ?? target : null,
        };

    // --- [PATHS]

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(IOperation use, Func<IOperation, bool> matches)
        => graph.Containing(use, token).Before(use, matches, token);

    internal bool Reaches(IOperation start, IOperation use, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null) {
        ControlFlow scope = graph.Containing(start, token);
        return scope == graph.Containing(use, token) && scope.Points(use, token).ToImmutableArray() is { IsEmpty: false } points
            && Forward(start, stops, rejected).Any(run => points.Any(point => point.Step == run.Step && point.Index >= run.Start && point.Index <= run.End));
    }

    internal bool Guarded(IOperation use, Func<IOperation, bool, bool> proves, Func<IOperation, bool>? ensures = null) {
        (IOperation Site, ImmutableArray<IOperation> Callers, bool Proven) At(IOperation site) {
            ControlFlow scope = graph.Containing(site, token);
            DataFlow flow = scope == graph ? this : new(scope, token);
            bool proven = !scope.Before(site, ensures, token, (condition, outcome) => flow.Proves(condition, outcome, proves)).FromEntry;
            return (site, proven ? [] : scope.CallSites(token), proven);
        }

        ImmutableArray<(IOperation Site, ImmutableArray<IOperation> Callers, bool Proven)> sites = [.. TraverseBreadthFirst([At(use)], row => row.Callers.Select(At))];
        return sites.Any(static row => row.Proven) && sites.All(static row => row.Proven || !row.Callers.IsEmpty);
    }

    internal bool Escapes(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any();

    internal bool Exits(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any(static step => !step.IsImplicitExit);

    internal bool ExitsNormally(IOperation site, Func<IOperation, bool>? stops = null)
        => ExitSteps(site, stops ?? (static _ => false), nests: null, static (_, _) => false).Any(static step => !step.IsImplicitExit && !step.IsExplicitThrow);

    private IEnumerable<Step> ExitSteps(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests, Func<IOperation, bool, bool>? rejected)
        => Forward(site, closes, rejected ?? (site.Type?.SpecialType is SpecialType.System_Boolean ? (tested, result) => !result && tested == site : null), nests)
            .Select(static run => run.Step).Where(static step => step.Block.Kind is BasicBlockKind.Exit);

    private IEnumerable<Run> Forward(
        IOperation site, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null, Func<IOperation, bool>? nests = null, Step? along = null, bool inferConditions = true) {
        ControlFlow scope = graph.Containing(site, token);
        int limit = nests is null ? 0 : scope.Operations.Sum(static block => block.Length);
        Dictionary<IOperation, BigInteger>? flags = nests is null ? null : scope.Operations.SelectMany(static block => block)
            .Where(operation => operation.Type?.SpecialType is SpecialType.System_Boolean && nests(operation)).Distinct()
            .Select(static (operation, index) => (Operation: operation, Flag: BigInteger.One << index))
            .ToDictionary(static row => row.Operation, static row => row.Flag);

        Run Segment(Step step, int start, Acquisitions open) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> operations = scope.Operations[step.Block.Ordinal];
            int end = start + operations.Skip(start).TakeWhile(operation => !stops(operation) && nests?.Invoke(operation) is not true).Count();
            return new(step, operations, start, end, open, end < operations.Length && nests?.Invoke(operations[end]) is true);
        }

        bool Refutes(Run run, IOperation condition, bool outcome)
            => (inferConditions && Contradicts(site, condition, outcome))
            || (rejected is not null && Proves(condition, outcome, rejected))
            || (run.Acquired.HasOutcomes && flags is not null
                && Proves(condition, outcome, (tested, result) => flags.TryGetValue(tested, out BigInteger flag) && run.Acquired.Refutes(flag, result)));

        bool Passes(Run run, ControlFlow.Branch edge)
            => edge.End == run.Operations.Length
                ? edge.End == run.End && (edge.Condition is not { } condition || !Refutes(run, condition, edge.Outcome))
                : edge.End >= run.Start && ((edge.End == run.End && run.Nested) || (edge.End < run.End
                    && (run.End == run.Operations.Length || !run.Operations[run.End].Syntax.Span.Contains(run.Operations[edge.End].Syntax.Span))));

        IEnumerable<Acquisitions> After(Run run)
            => run.End == run.Operations.Length ? []
                : run.Nested ? flags is not null && flags.TryGetValue(run.Operations[run.End], out BigInteger flag)
                    ? [run.Acquired.AfterOpening(flag, succeeds: true, limit), run.Acquired.AfterOpening(flag, succeeds: false, limit)]
                    : [run.Acquired.AfterOpening(BigInteger.Zero, succeeds: true, limit)]
                : run.Acquired.Depth > 0 ? [run.Acquired with { Depth = run.Acquired.Depth - 1 }]
                : [];

        return TraverseBreadthFirst(
            from point in scope.Points(site, token)
            where along is null || point.Step.Within == along.Within
            select Segment(point.Step, point.Next, default),
            run => scope.Successors(run.Step).Where(edge => Passes(run, edge)).Select(edge => Segment(edge.To, 0, run.Acquired))
                .Concat(After(run).Select(open => Segment(run.Step, run.End + 1, open))));
    }

    private bool Contradicts(IOperation site, IOperation condition, bool outcome)
        => IsSideEffectFree(condition)
        && condition.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().All(variable => graph.Source.Writes[variable].All(static write => write is IVariableDeclaratorOperation))
        && Guarded(site, (tested, result) => result != outcome && OperationShape.Equivalent(tested, condition));

    // --- [IDENTITY]

    internal IEnumerable<IOperation> Copies(IOperation source)
        => Copies(source, write => Reads(write));

    internal static IEnumerable<IOperation> Copies(IOperation source, Func<IOperation, IEnumerable<IOperation>> reads, bool terminal = false)
        => TraverseBreadthFirst([source], value => Copy(value) switch {
            null => [],
            (IVariableDeclaratorOperation or IArgumentOperation) and var write => reads(write),
            ISimpleAssignmentOperation assignment => terminal && assignment.Parent is not IExpressionStatementOperation
                ? reads(assignment).Prepend(assignment) : reads(assignment),
            var next => [next],
        }).Where(value => !terminal || Copy(value) is null);

    internal bool SameOrigin(IOperation? first, IOperation? second, Func<IPropertySymbol, bool> stable)
        => first is null ? second is null : second is not null && SameIdentity(Identity(first, stable, []), Identity(second, stable, []));

    internal ImmutableArray<object> Identity(IOperation value) => Identity(value, stable: null, []);

    internal static bool SameIdentity(ImmutableArray<object> left, ImmutableArray<object> right)
        => !left.IsEmpty && left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol counterpart) => SymbolEqualityComparer.Default.Equals(symbol, counterpart),
            _ => Equals(one, other),
        }).All(static same => same);

    private static IOperation? Copy(IOperation value)
        => value.Parent switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => declaration,
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment
                when assignment.Value == value || SkipConversions(assignment.Value) == value
                => assignment,
            IDelegateCreationOperation creation => creation,
            IConversionOperation { OperatorMethod: null, Conversion.IsUnion: false } conversion
                when conversion.IsImplicit || conversion.Conversion is { IsIdentity: true } or { IsReference: true } => conversion,
            IConditionalOperation choice when choice.Condition != value => choice,
            IConditionalAccessOperation access when access.WhenNotNull == value => access,
            ICoalesceOperation choice when choice.WhenNull == value || choice.ValueConversion.IsIdentity => choice,
            ISwitchExpressionArmOperation { Parent: ISwitchExpressionOperation choice, Value: var result } when result == value => choice,
            _ when value is IArgumentOperation { Parameter.RefKind: RefKind.Out } => value,
            _ => null,
        };

    private ImmutableArray<object> Identity(IOperation value, Func<IPropertySymbol, bool>? stable, ImmutableHashSet<IOperation> seen)
        => ReachingDefinitions(value) is [var origin] && !seen.Contains(origin)
            ? origin switch {
                IMemberReferenceOperation member when member switch {
                    IPropertyReferenceOperation property => property.Arguments.IsEmpty && (stable is null || stable(property.Property)),
                    IFieldReferenceOperation field => stable is null || field.Field.IsReadOnly,
                    _ => stable is null,
                } => member.Instance is null || (stable is null && member.Instance is IInstanceReferenceOperation { ReferenceKind: not InstanceReferenceKind.PatternInput })
                        ? [member.Member]
                        : Identity(member.Instance, stable, seen.Add(origin)) is { IsEmpty: false } path ? path.Add(member.Member) : [],
                IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ContainingTypeInstance, Type: { } type } when stable is not null => [type],
                IParameterReferenceOperation { Parameter.RefKind: not RefKind.None } or ILocalReferenceOperation { Local.RefKind: not RefKind.None } when stable is not null => [origin.Syntax],
                _ => OriginVariable(origin) is { } variable ? [variable] : [origin.Syntax],
            }
            : [];

    // --- [CONDITIONS]

    internal bool Proves(IOperation condition, bool outcome, Func<IOperation, bool, bool> proves) {
        bool Visit(IOperation condition, bool outcome, ImmutableHashSet<IOperation> seen) {
            bool Test(IOperation operand, bool result) => Visit(operand, result, seen);
            return proves(condition, outcome) || SkipConversions(condition) switch {
                IUnaryOperation { OperatorKind: UnaryOperatorKind.Not, OperatorMethod: null, Operand: var operand } => Test(operand, !outcome),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.ConditionalAnd or BinaryOperatorKind.ConditionalOr) and var conjunction,
                    OperatorMethod: null, LeftOperand: var left, RightOperand: var right,
                } => outcome == (conjunction is BinaryOperatorKind.ConditionalAnd)
                    ? Test(left, outcome) || Test(right, outcome)
                    : Test(left, outcome) && Test(right, outcome),
                IBinaryOperation {
                    OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var equality, OperatorMethod: null,
                    LeftOperand: { Type.SpecialType: SpecialType.System_Boolean } left, RightOperand: { Type.SpecialType: SpecialType.System_Boolean } right,
                } when (left.ConstantValue.HasValue ? (left, right) : (right, left)) is ( { ConstantValue: { HasValue: true, Value: bool constant } }, var tested)
                    => Test(tested, outcome == constant == (equality is BinaryOperatorKind.Equals)),
                IIsPatternOperation { Pattern: var pattern } => Test(pattern, outcome),
                INegatedPatternOperation { Pattern: var negated } => Test(negated, !outcome),
                IBinaryPatternOperation { OperatorKind: var conjunction, LeftPattern: var left, RightPattern: var right } => outcome == (conjunction is BinaryOperatorKind.And)
                    ? Test(left, outcome) || Test(right, outcome)
                    : Test(left, outcome) && Test(right, outcome),
                IRecursivePatternOperation { DeconstructionSubpatterns: var positions, PropertySubpatterns: var properties }
                    => outcome && positions.Concat(properties.Select(static property => property.Pattern)).Any(nested => Test(nested, outcome)),
                IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool constant } } pattern
                    => MatchedValue(pattern) is { Type.SpecialType: SpecialType.System_Boolean } tested && Test(tested, outcome == constant),
                { } read when (read is IFlowCaptureReferenceOperation || Variable(read) is not null) && !seen.Contains(read)
                    => ReachingDefinitions(read).RemoveAll(origin => origin.ConstantValue is { HasValue: true, Value: bool constant } && constant != outcome) is { IsEmpty: false } origins
                        && origins.All(origin => origin != read && Visit(origin, outcome, seen.Add(read))),
                _ => false,
            };
        }

        return Visit(condition, outcome, []);
    }

    internal static (IOperation Left, IOperation Right, bool Equal)? Compared(IOperation operation, ImmutableArray<ISymbol> equalities)
        => SkipConversions(operation) switch {
            IBinaryOperation { OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right }
                => (left, right, kind is BinaryOperatorKind.Equals),
            IInvocationOperation call when OverridesOrImplements(call.TargetMethod, member => IsOneOf(member, equalities))
                && Receiver(call) is { } left && Argument(call, call.Instance is null ? 1 : 0) is { } right
                => (left, right, true),
            _ => null,
        };

    internal static (IOperation Value, bool IsNonzero)? NonzeroTest(IOperation condition, bool outcome) {
        (IOperation, bool)? Compare(IOperation value, BinaryOperatorKind kind, double limit) {
            SpecialType? type = SkipConversions(value).Type?.SpecialType;
            bool unsigned = type is SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UInt16 or SpecialType.System_Byte or SpecialType.System_Char or SpecialType.System_UIntPtr;
            return !unsigned && type is not (SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Int16 or SpecialType.System_SByte or SpecialType.System_IntPtr)
                ? null : (kind, limit) switch {
                    (BinaryOperatorKind.Equals, 0) => (value, !outcome),
                    (BinaryOperatorKind.NotEquals, 0) => (value, outcome),
                    (BinaryOperatorKind.GreaterThan, 0) or (BinaryOperatorKind.GreaterThanOrEqual, 1) when outcome || unsigned => (value, outcome),
                    (BinaryOperatorKind.LessThanOrEqual, 0) or (BinaryOperatorKind.LessThan, 1) when !outcome || unsigned => (value, !outcome),
                    _ => null,
                };
        }

        return SkipConversions(condition) switch {
            IIsPatternOperation { Pattern: var pattern } => NonzeroTest(pattern, outcome),
            INegatedPatternOperation { Pattern: var pattern } => NonzeroTest(pattern, !outcome),
            var expression => Bound(expression, ConstantNumber) is (var value, var kind, var limit) ? Compare(value, kind, limit) : null,
        };
    }
}
