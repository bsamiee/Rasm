using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class DataFlow(ControlFlow graph, CancellationToken token) {
    internal sealed record Step(BasicBlock Block, ControlFlow.Continuation? Within = null, bool IsImplicitExit = false);

    // --- [QUERIES]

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
               let reads = graph.Source.Reads[variable].ToImmutableHashSet()
               where !reads.IsEmpty
               from run in Forward(write, operation => AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default), along: along)
               from read in run.Values
               where reads.Contains(read)
               select (read, (Step?)run.Step),
            .. graph.Source.HasNestedFunctions ? Reads(write).Where(read => graph.Containing(read, token) != scope).Select(static read => (read, (Step?)null)) : [],
        ];
    }

    internal ImmutableArray<IOperation> ReachingDefinitions(IOperation value, Func<IOperation, IOperation?>? step = null)
        => [.. TraverseBreadthFirst([(Value: value, Ends: false)], row => row.Ends ? [] : Origins(row.Value, step)).Where(static row => row.Ends).Select(static row => row.Value)];

    internal (ImmutableArray<IOperation> Nearest, bool FromEntry) Before(IOperation use, Func<IOperation, bool> matches)
        => graph.Containing(use, token).Before(use, matches, token);

    internal bool Reaches(IOperation start, IOperation use, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null) {
        ControlFlow scope = graph.Containing(start, token);
        return scope == graph.Containing(use, token) && scope.Points(use, token).ToImmutableArray() is { IsEmpty: false } points
            && Forward(start, stops, rejected).Any(run => points.Any(point => point.Step == run.Step && point.Index >= run.Start && point.Index <= run.End));
    }

    internal bool Guarded(IOperation use, Func<IOperation, bool, bool> proves, Func<IOperation, bool>? ensures = null) {
        (IOperation Site, ControlFlow Scope, bool Proven) At(IOperation site) {
            ControlFlow scope = graph.Containing(site, token);
            return (site, scope, !scope.Before(site, ensures, token, (condition, outcome) => Proves(condition, outcome, proves)).FromEntry);
        }

        ImmutableArray<(IOperation Site, ControlFlow Scope, bool Proven)> sites = [
            .. TraverseBreadthFirst([At(use)], row => row.Proven ? [] : row.Scope.CallSites.Select(At)),
        ];
        return sites.Any(static row => row.Proven) && sites.All(static row => row.Proven || row.Scope.CallSites.Count > 0);
    }

    internal bool Escapes(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any();

    internal bool Sets(ISimpleAssignmentOperation assignment, IOperation creation)
        => assignment.Target is IPropertyReferenceOperation { Instance: var instance }
        && (instance is IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.ImplicitReceiver }
            ? FirstAncestor<IObjectCreationOperation>(assignment)?.Syntax == creation.Syntax
            : instance is not null && ReachingDefinitions(instance).Any(origin => origin.Syntax == creation.Syntax));

    internal bool Exits(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests = null, Func<IOperation, bool, bool>? rejected = null)
        => ExitSteps(site, closes, nests, rejected).Any(static step => !step.IsImplicitExit);

    // --- [VALUES]

    private (ImmutableArray<IOperation> Writes, bool FromEntry) FindDefinitions(IOperation read, ISymbol variable) {
        ImmutableDictionary<IOperation, (ImmutableArray<IOperation> Writes, bool FromEntry)> effects = graph.Effects(variable, token);
        bool Writes(IOperation operation) => effects.ContainsKey(operation) || AssignedVariables(operation).Contains(variable, SymbolEqualityComparer.Default);

        (ImmutableArray<IOperation> Writes, bool FromEntry, ImmutableArray<IOperation> Prior) At(IOperation site) {
            ControlFlow scope = graph.Containing(site, token);
            (ImmutableArray<IOperation> nearest, bool entered) = site == read ? scope.Definitions(site, Writes, token) : scope.Before(site, Writes, token);
            bool captured = entered && scope.Function is { } function && !IsSame(function, variable.ContainingSymbol);
            return (nearest, entered && !captured, [
                .. captured ? scope.CallSites : [],
                .. nearest.Where(operation => effects.TryGetValue(operation, out (ImmutableArray<IOperation> Writes, bool FromEntry) effect) && effect.FromEntry),
            ]);
        }

        (ImmutableArray<IOperation> writes, bool entered, ImmutableArray<IOperation> prior) = At(read);
        if (prior.IsEmpty && effects.IsEmpty) return (writes, entered && variable is IParameterSymbol);

        IEnumerable<IOperation> Expand(IOperation operation) => effects.TryGetValue(operation, out (ImmutableArray<IOperation> Writes, bool FromEntry) effect) ? effect.Writes : [operation];
        ImmutableArray<(IOperation Site, ImmutableArray<IOperation> Writes, bool FromEntry)> sites = [
            .. from site in TraverseBreadthFirst(prior, site => At(site).Prior)
               let state = At(site)
               select (site, state.Writes, state.FromEntry),
        ];
        return ([
            .. writes.Concat(sites.SelectMany(static row => row.Writes))
                .Concat(sites.Where(static row => row.Site is not IInvocationOperation).SelectMany(row => Forward(row.Site, static _ => false))
                    .SelectMany(static run => run.Values).Where(Writes))
                .SelectMany(Expand).Distinct(),
        ], variable is IParameterSymbol && (entered || sites.Any(static row => row.FromEntry)));
    }

    private IEnumerable<(IOperation Value, bool Ends)> Origins(IOperation value, Func<IOperation, IOperation?>? step) {
        IEnumerable<(IOperation Value, bool Ends)> Continue(params ImmutableArray<IOperation> sources)
            => sources.Where(source => SkipConversions(source) is not IThrowOperation && graph.Containing(source, token).IsReachable(source, token)).Select(static source => (source, false));
        IEnumerable<(IOperation Value, bool Ends)> Stop() => [step?.Invoke(value) is { } source ? (source, false) : (value, true)];
        return value switch {
            IConversionOperation { OperatorMethod: null, Operand: var operand } => Continue(operand),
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
            } => Continue([nullable, .. arguments.Select(static argument => argument.Value)]),
            IPatternOperation pattern when MatchedValue(pattern) is { } matched => Continue(matched),
            IInstanceReferenceOperation { ReferenceKind: InstanceReferenceKind.PatternInput } when SkipConversions(value) is var matched && matched != value => Continue(matched),
            IConditionalAccessInstanceOperation instance when ConditionalReceiver(instance) is { } receiver => Continue(receiver),
            IFlowCaptureReferenceOperation => Continue([.. Definitions(value).OfType<IFlowCaptureOperation>().Select(capture => graph.Source.Original(capture.Value))]),
            IArgumentOperation { Parameter.RefKind: RefKind.Ref, Value: var argument } => Continue(argument).Concat(Stop()),
            _ when Variable(value) is { } variable && FindDefinitions(value, variable) is ( { IsEmpty: false } writes, var fromEntry)
                => Continue([.. writes.Select(write => AssignedValue(write, variable))]).Concat(fromEntry ? Stop() : []),
            _ => Stop(),
        };
    }

    private static IOperation AssignedValue(IOperation write, ISymbol variable)
        => write is IDeconstructionAssignmentOperation { Target: var target, Value: var value } ? AssignedElement(target, value, variable) ?? write : write;

    private static IOperation? AssignedElement(IOperation target, IOperation value, ISymbol variable)
        => (target, SkipConversions(value)) switch {
            (IDeclarationExpressionOperation { Expression: var declaration }, _) => AssignedElement(declaration, value, variable),
            (ITupleOperation { Elements: var targets }, ITupleOperation { Elements: var values }) when targets.Length == values.Length
                => targets.Zip(values, (left, right) => AssignedElement(left, right, variable)).FirstOrDefault(static element => element is not null),
            _ => IsSame(Variable(target), variable) ? value : null,
        };

    // --- [PATHS]

    private IEnumerable<Step> ExitSteps(IOperation site, Func<IOperation, bool> closes, Func<IOperation, bool>? nests, Func<IOperation, bool, bool>? rejected)
        => Forward(site, closes, rejected ?? (site.Type?.SpecialType is SpecialType.System_Boolean ? (tested, result) => !result && tested == site : null), nests)
            .Select(static run => run.Step).Where(static step => step.Block.Kind is BasicBlockKind.Exit);

    private sealed record Run(Step Step, ImmutableArray<IOperation> Operations, int Start, int End, int Depth, bool Nested) {
        internal IEnumerable<IOperation> Values => Operations.Skip(Start).Take(End - Start);
    }

    private IEnumerable<Run> Forward(
        IOperation site, Func<IOperation, bool> stops, Func<IOperation, bool, bool>? rejected = null, Func<IOperation, bool>? nests = null, Step? along = null) {
        ControlFlow scope = graph.Containing(site, token);
        int limit = nests is null ? 0 : scope.Operations.Sum(static block => block.Length);

        Run Segment(Step step, int start, int depth) {
            token.ThrowIfCancellationRequested();
            ImmutableArray<IOperation> operations = scope.Operations[step.Block.Ordinal];
            int end = start + operations.Skip(start).TakeWhile(operation => !stops(operation) && nests?.Invoke(operation) is not true).Count();
            return new(step, operations, start, end, depth, end < operations.Length && nests?.Invoke(operations[end]) is true);
        }

        bool Passes(Run run, ControlFlow.Branch edge)
            => edge.End == run.Operations.Length
                ? edge.End == run.End && (edge.Condition is not { } condition || !(Contradicts(site, condition, edge.Outcome)
                    || (rejected is not null && Proves(condition, edge.Outcome, rejected))))
                : edge.End >= run.Start && ((edge.End == run.End && run.Nested) || (edge.End < run.End
                    && (run.End == run.Operations.Length || !run.Operations[run.End].Syntax.Span.Contains(run.Operations[edge.End].Syntax.Span))));

        return TraverseBreadthFirst(
            from point in scope.Points(site, token)
            where along is null || point.Step.Within == along.Within
            select Segment(point.Step, point.Next, 0),
            run => scope.Successors(run.Step).Where(edge => Passes(run, edge)).Select(edge => Segment(edge.To, 0, run.Depth))
                .Concat(run.End < run.Operations.Length && (run.Nested || run.Depth > 0)
                    ? [Segment(run.Step, run.End + 1, run.Nested ? Math.Min(limit, run.Depth + 1) : run.Depth - 1)]
                    : []));
    }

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

    private bool Contradicts(IOperation site, IOperation condition, bool outcome)
        => IsSideEffectFree(condition)
        && condition.DescendantsAndSelf().Select(Variable).OfType<ISymbol>().All(variable => graph.Source.Writes[variable].All(static write => write is IVariableDeclaratorOperation))
        && Guarded(site, (tested, result) => result != outcome && OperationShape.Equivalent(tested, condition));

    // --- [IDENTITY]

    internal IEnumerable<IOperation> Copies(IOperation source)
        => TraverseBreadthFirst([source], value => ExplicitParent(value) switch {
            IVariableInitializerOperation { Parent: IVariableDeclaratorOperation declaration } => Reads(declaration),
            ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } assignment
                when assignment.Value == value || SkipConversions(assignment.Value) == value
                => Reads(assignment),
            IConversionOperation { OperatorMethod: null, Conversion: { IsIdentity: true } or { IsReference: true } } conversion => [conversion],
            _ when value is IArgumentOperation { Parameter.RefKind: RefKind.Out } => Reads(value),
            _ => [],
        });

    internal bool SameOrigin(IOperation? first, IOperation? second, Func<IPropertySymbol, bool> stable)
        => first is null ? second is null : second is not null && SameIdentity(Identity(first, stable, []), Identity(second, stable, []));

    internal ImmutableArray<object> Identity(IOperation value) => Identity(value, stable: null, []);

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
                _ => Variable(origin) is { } variable ? [variable] : [origin.Syntax],
            }
            : [];

    internal static bool SameIdentity(ImmutableArray<object> left, ImmutableArray<object> right)
        => !left.IsEmpty && left.Length == right.Length && left.Zip(right, static (one, other) => (one, other) switch {
            (ISymbol symbol, ISymbol counterpart) => SymbolEqualityComparer.Default.Equals(symbol, counterpart),
            _ => Equals(one, other),
        }).All(static same => same);

    // --- [CONDITIONS]

    internal static (IOperation Left, IOperation Right, bool Equal)? Compared(IOperation operation, ImmutableArray<ISymbol> equalities)
        => SkipConversions(operation) switch {
            IBinaryOperation { OperatorKind: (BinaryOperatorKind.Equals or BinaryOperatorKind.NotEquals) and var kind, LeftOperand: var left, RightOperand: var right }
                => (left, right, kind is BinaryOperatorKind.Equals),
            IInvocationOperation call when OverridesOrImplements(call.TargetMethod, member => IsOneOf(member, equalities))
                && (call.Instance ?? Argument(call, 0)) is { } left && Argument(call, call.Instance is null ? 1 : 0) is { } right
                => (left, right, true),
            _ => null,
        };

    internal static (IOperation Value, bool IsNonzero)? NonzeroTest(IOperation condition, bool outcome) {
        (IOperation, bool)? Compare(IOperation value, BinaryOperatorKind kind, IOperation bound) {
            SpecialType? type = SkipConversions(value).Type?.SpecialType;
            bool unsigned = type is SpecialType.System_UInt32 or SpecialType.System_UInt64 or SpecialType.System_UInt16 or SpecialType.System_Byte or SpecialType.System_Char;
            return !unsigned && type is not (SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Int16 or SpecialType.System_SByte)
                ? null : (kind, ConstantNumber(bound)) switch {
                    (BinaryOperatorKind.Equals, 0) => (value, !outcome),
                    (BinaryOperatorKind.NotEquals, 0) => (value, outcome),
                    (BinaryOperatorKind.GreaterThan, 0) or (BinaryOperatorKind.GreaterThanOrEqual, 1) when outcome || unsigned => (value, outcome),
                    (BinaryOperatorKind.LessThanOrEqual, 0) or (BinaryOperatorKind.LessThan, 1) when !outcome || unsigned => (value, !outcome),
                    _ => null,
                };
        }

        return SkipConversions(condition) switch {
            IBinaryOperation { OperatorMethod: null, IsLifted: false, OperatorKind: var kind, LeftOperand: var left, RightOperand: var right }
                => left.ConstantValue.HasValue ? Compare(right, ReversedComparison(kind), left) : Compare(left, kind, right),
            IIsPatternOperation { Pattern: var pattern } => NonzeroTest(pattern, outcome),
            INegatedPatternOperation { Pattern: var pattern } => NonzeroTest(pattern, !outcome),
            IConstantPatternOperation pattern when MatchedValue(pattern) is { } value => Compare(value, BinaryOperatorKind.Equals, pattern.Value),
            IRelationalPatternOperation pattern when MatchedValue(pattern) is { } value => Compare(value, pattern.OperatorKind, pattern.Value),
            _ => null,
        };
    }
}
