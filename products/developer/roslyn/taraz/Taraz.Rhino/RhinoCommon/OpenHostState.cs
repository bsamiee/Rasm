using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [MODELS] --------------------------------------------------------------------------

file closed record DrawFact(ISymbol Close) {
    internal sealed record Push(ISymbol Close, bool RunsAlways, Diagnostic Finding) : DrawFact(Close);

    internal sealed record Pop(ISymbol Close, int Minimum, int Count) : DrawFact(Close);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ClosingPairs(CompilationStart host, RhinoCommonSymbols sdk) {
    internal ImmutableHashSet<ISymbol> Closings { get; } = [with(SymbolEqualityComparer.Default), .. sdk.ClosingMembers.Values];

    internal ISymbol? Close(ISymbol? open) => open is not null && sdk.ClosingMembers.TryGetValue(OriginalDeclaration(open), out ISymbol? close) ? close : null;

    internal static Diagnostic Finding(IOperation site, ISymbol open, ISymbol close) => Diagnostic.Create(Descriptors.OpenHostState, site.Syntax.GetLocation(), DisplayName(open), DisplayName(close));

    internal static bool IsSameReceiver(DataFlow flow, IOperation? left, IOperation? right) => flow.SameOrigin(left, right, static property => !IsInSource(property));

    internal static bool IsRead(DataFlow flow, IPropertyReferenceOperation property, IOperation value)
        => SkipConversions(value) is IPropertyReferenceOperation read && IsSame(property.Property, read.Property) && IsSameReceiver(flow, property.Instance, read.Instance);

    // --- [LEAKS]

    internal bool Leaks(DataFlow flow, IOperation open, ISymbol close) {
        bool isUndoRecord = open is IInvocationOperation record && IsOneOf(record.TargetMethod, sdk.UndoRecords);

        bool IsSerialNumber(IOperation value) => flow.ReachingDefinitions(value) is [var source] && source.Syntax == open.Syntax;

        bool IsNested(IOperation step)
            => open is IInvocationOperation start && step is IInvocationOperation next && IsSame(close, Close(next.TargetMethod)) && IsSameReceiver(flow, start.Instance, next.Instance);

        bool IsClosed(IOperation step)
            => (open, step) switch {
                (ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property } assignment, ISimpleAssignmentOperation write)
                    => IsRestored(flow, assignment, property, write),
                (IInvocationOperation start, IInvocationOperation end) when IsSame(end.TargetMethod, close)
                    => IsSameReceiver(flow, start.Instance, end.Instance) && (!isUndoRecord || (Argument(end, 0) is { } serial && IsSerialNumber(serial))),
                _ => false,
            };

        return isUndoRecord
            ? flow.Escapes(open, IsClosed, rejected: (condition, outcome) => DataFlow.NonzeroTest(condition, outcome) is (var value, false) && IsSerialNumber(value))
            : IsOneOf(close.ContainingType, sdk.Streams) ? flow.Exits(open, IsClosed, IsNested) : flow.Escapes(open, IsClosed, IsNested);
    }

    private static bool IsRestored(DataFlow flow, ISimpleAssignmentOperation open, IPropertyReferenceOperation property, ISimpleAssignmentOperation write)
        => IsRead(flow, property, write.Target) && flow.ReachingDefinitions(write.Value) is { IsEmpty: false } origins
        && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: true }
            ? flow.Guarded(open, (condition, outcome) => outcome && IsRead(flow, property, condition))
            : IsRead(flow, property, origin) && flow.Before(open, step => step.Syntax == origin.Syntax) is ( { IsEmpty: false }, false));

    // --- [CALLBACKS]

    internal bool IsClosedByCallee(DataFlow flow, IOperation open, ISymbol close, EffectSdk effects, CancellationToken token) {
        return CallGraph.EnclosingFunction(open) is IAnonymousFunctionOperation lambda && ExplicitParent(lambda) is IDelegateCreationOperation creation
            && ExplicitParent(creation) is IArgumentOperation { Parameter: { } opening, Parent: IInvocationOperation { TargetMethod: var callee } call } argument
            && (IsOneOf(callee, effects.EffectLifts) || call.Arguments.Any(other => other != argument && other.Parameter is { } closing && other.Value.DescendantsAndSelf().Any(IsClose)
                && (effects.IsReleaseArgument(call, closing) || (SkipConversions(other.Value) is IDelegateCreationOperation
                    && RunsInOrder(callee, opening.Ordinal, closing.Ordinal, IsOneOf(close.ContainingType, sdk.Streams), token)))));

        bool IsClose(IOperation step)
            => IsSame(TargetSymbol(step), close) && (IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(step))
                || CallGraph.Instance(step)?.DescendantsAndSelf().Any(static part => Variable(part) is IParameterSymbol {
                    ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction },
                }) is true);
    }

    private bool RunsInOrder(IMethodSymbol method, int opening, int closing, bool ignoresExceptions, CancellationToken token) {
        IMethodSymbol implementation = (method.PartialImplementationPart ?? method).OriginalDefinition;
        return implementation.DeclaringSyntaxReferences is { IsEmpty: false } declarations
            && declarations.Select(declaration => host.Operation(declaration.GetSyntax(token), token)).OfType<IOperation>().ToImmutableArray() is { IsEmpty: false } bodies
            && bodies.All(code => code.Descendants().Any(IsClosing) && (code is not IMethodBodyOperation { Parent: null } body || OpeningCalls(code).All(call => IsClosedAfter(call, body))));

        bool IsClosing(IOperation step) => IsSame(Variable(step), implementation.Parameters[closing]);

        bool IsSettled(IOperation step) => IsClosing(step) || (step is IAnonymousFunctionOperation function && function.Body.Descendants().Any(IsClosing));

        IEnumerable<IInvocationOperation> OpeningCalls(IOperation code)
            => code.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>().Where(call
                => call.Instance is { } called && IsSame(Variable(called), implementation.Parameters[opening]));

        bool IsClosedAfter(IInvocationOperation call, IMethodBodyOperation body)
            => host.Flow(call, ControlFlowGraph.Create(body, token), token) is var flow && !(ignoresExceptions ? flow.Exits(call, IsSettled) : flow.Escapes(call, IsSettled));
    }

    // --- [DRAWING]

    internal bool IsDrawCall(IOperation operation, ISymbol container, DataFlow flow, ImmutableArray<ISymbol> callbacks)
        => container is IMethodSymbol { IsOverride: true } method && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, callbacks))
        && operation is IInvocationOperation { Instance: { } pipeline } && CallGraph.EnclosingFunction(operation) is null
        && flow.ReachingDefinitions(pipeline) is [IPropertyReferenceOperation { Instance: { } receiver } property]
        && IsOneOf(property.Property, sdk.DrawPipeline) && flow.ReachingDefinitions(receiver) is [IParameterReferenceOperation argument]
        && IsSame(argument.Parameter.ContainingSymbol, method);
}

file sealed class ConduitState(CompilationStart host, INamedTypeSymbol conduit, RhinoCommonSymbols sdk, ClosingPairs pairs) : ScopeAnalyzer<DrawFact, SymbolAnalysisContext> {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<DrawFact> Facts(OperationBlockAnalysisContext block) {
        if (block.OwningSymbol is not IMethodSymbol { IsOverride: true } method || !IsSame(method.ContainingType, conduit)) return [];

        bool isBefore = OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, sdk.BeforeDraw));
        bool isAfter = !isBefore && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, sdk.AfterDraw));
        return (isBefore || isAfter)
            && block.OperationBlocks.FirstOrDefault(static body => body is IBlockOperation or IMethodBodyOperation) is { } body
            && body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).ToImmutableArray() is var steps
            && steps.OfType<IInvocationOperation>().Where(call
                => isBefore ? pairs.Close(call.TargetMethod) is not null : pairs.Closings.Contains(OriginalDeclaration(call.TargetMethod)))
                .ToImmutableArray() is { IsEmpty: false } calls
            && steps.FirstOrDefault(static step => step.ChildOperations.Count is 0) is { } entry
            ? Facts(method, isBefore, entry, calls, host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken))
            : [];
    }

    private IEnumerable<DrawFact> Facts(IMethodSymbol method, bool isBefore, IOperation entry, ImmutableArray<IInvocationOperation> calls, DataFlow flow)
        => isBefore
            ? calls.Select(call => pairs.Close(call.TargetMethod) is { } close && pairs.IsDrawCall(call, method, flow, sdk.BeforeDraw) && pairs.Leaks(flow, call, close)
                ? (DrawFact)new DrawFact.Push(close, !flow.Exits(entry, step => step.Syntax == call.Syntax), ClosingPairs.Finding(call, call.TargetMethod, close))
                : null).OfType<DrawFact>()
            : from pops in calls
                  .Where(call => pairs.IsDrawCall(call, method, flow, sdk.AfterDraw))
                  .GroupBy(static call => OriginalDeclaration(call.TargetMethod), SymbolEqualityComparer.Default)
              let grouped = pops.ToImmutableArray()
              select (DrawFact)new DrawFact.Pop(pops.Key, MinimumPops(flow, entry, grouped, grouped.Length), grouped.Length);

    private static int MinimumPops(DataFlow flow, IOperation start, ImmutableArray<IInvocationOperation> pops, int limit) {
        bool IsPop(IOperation step) => pops.Any(pop => pop.Syntax == step.Syntax);
        return limit is 0 || flow.Exits(start, IsPop) ? 0
            : 1 + pops.Where(pop => flow.Reaches(start, pop, IsPop)).Select(pop => MinimumPops(flow, pop, pops, limit - 1)).DefaultIfEmpty(0).Min();
    }

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<DrawFact> facts, SymbolAnalysisContext end)
        => from pushes in facts.OfType<DrawFact.Push>().ToLookup(static push => push.Close, SymbolEqualityComparer.Default)
           let pops = facts.OfType<DrawFact.Pop>().Where(pop => IsSame(pop.Close, pushes.Key)).ToImmutableArray()
           let certain = pushes.Where(static push => push.RunsAlways).ToImmutableArray()
           from push in certain.OrderByDescending(static push => push.Finding.Location.SourceSpan.Start).Skip(pops.Sum(static pop => pop.Minimum))
               .Concat(pushes.Where(push => !push.RunsAlways && pops.Sum(static pop => pop.Count) <= certain.Length))
           select push.Finding;
}

file sealed class EffectSteps(EffectSdk effects, ClosingPairs pairs, DataFlow flow) {
    internal static (IOperation Earlier, IOperation Later)? Sequence(IOperation operation, EffectSdk effects)
        => SkipConversions(operation) switch {
            ITranslatedQueryOperation { Operation: var query } => Sequence(query, effects),
            IBinaryOperation { LeftOperand: var earlier, RightOperand: var later, OperatorMethod: var sequence } when IsOneOf(sequence, effects.Sequences) => (earlier, later),
            IInvocationOperation bind when IsOneOf(bind.TargetMethod, effects.Binds) && Receiver(bind) is { } earlier
                && Argument(bind, bind.Instance is null ? 1 : 0) is { } next && Lambda(next) is { } continuation && SingleOperation(continuation.Body) is { } later
                => (earlier, later),
            _ => null,
        };

    internal IEnumerable<Diagnostic> UnprotectedPairs(IOperation first, IOperation second, bool isUninterruptible) {
        ImmutableArray<IOperation> earlier = [.. Flatten(first)];
        ImmutableArray<IOperation> later = [.. Flatten(second)];
        return [
            .. from opening in earlier.Select((step, index) => (Step: step, After: earlier.Length - index - 1))
               from closing in later.Select((step, index) => (Step: step, Before: index))
               let isSeparated = opening.After + closing.Before > 0
               from release in flow.ReachingDefinitions(closing.Step).OfType<IInvocationOperation>()
               from released in release.Arguments.Where(argument
                       => argument.Parameter is { } parameter && effects.IsReleaseArgument(release, parameter) && (isSeparated || !isUninterruptible))
                   .Select(static argument => argument.Value).Concat(isSeparated ? [release] : [])
               from finding in PairFindings(opening.Step, release, released)
               select finding,
            .. from step in earlier.Any(IsUnitScope) ? later.Where(IsUnitScope).Take(1) : []
               from use in flow.ReachingDefinitions(step).OfType<IInvocationOperation>()
               from finding in Argument(use, 0) is { } acquire && Argument(use, 1) is { } release ? PairFindings(acquire, use, release) : []
               select finding,
        ];
    }

    private IEnumerable<IOperation> Flatten(IOperation operation) => Sequence(operation, effects) is (var earlier, var later) ? Flatten(earlier).Concat(Flatten(later)) : [operation];

    private bool IsUnitScope(IOperation step)
        => flow.ReachingDefinitions(step) is [IInvocationOperation { TargetMethod: { TypeArguments: [var resource] } use }] && IsOneOf(use, effects.Uses)
        && IsSame(resource, effects.Unit);

    private IEnumerable<IOperation> HostCalls(IOperation effect)
        => flow.ReachingDefinitions(effect).SelectMany(IEnumerable<IOperation> (origin) => origin switch {
            IInvocationOperation { Arguments: [var lifted] } lift when IsOneOf(lift.TargetMethod, effects.EffectLifts) => HostCalls(lifted.Value),
            IAnonymousFunctionOperation { Body: var body } when SingleOperation(body) is { } step => HostCalls(step),
            IInvocationOperation or IMethodReferenceOperation => [origin],
            _ => [],
        });

    private IEnumerable<Diagnostic> PairFindings(IOperation acquire, IOperation site, IOperation release)
        => HostCalls(acquire).SelectMany(open => TargetSymbol(open) is { } member && pairs.Close(member) is { } close
            ? from end in HostCalls(release)
              where IsSame(TargetSymbol(end), close) && ClosingPairs.IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(end))
              select ClosingPairs.Finding(site, member, close)
            : []);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OpenHostStateRule() : CompilationStartAnalyzer(Descriptors.OpenHostState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        bool hasClosings = !sdk.ClosingMembers.IsEmpty;
        bool hasEncoders = !sdk.Encoders.IsEmpty && sdk.EndEncoding is not null;
        if (!hasClosings && !hasEncoders) return [];

        EffectSdk effects = host.Table(static start => new EffectSdk(start));
        ClosingPairs pairs = new(host, sdk);

        IOperation? OpenedState(IOperation operation, ISymbol container, DataFlow flow)
            => operation switch {
                IInvocationOperation call => pairs.IsDrawCall(call, container, flow, sdk.BeforeDraw) ? null : call,
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } property when write.Target == operation
                    && flow.ReachingDefinitions(write.Value) is { IsEmpty: false } origins && origins.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })
                    && !flow.Guarded(write, (condition, outcome) => !outcome && ClosingPairs.IsRead(flow, property, condition)) => write,
                _ => null,
            };

        bool IsUnended(IOperation encoder, DataFlow flow) {
            bool IsEncoder(IOperation value) => flow.ReachingDefinitions(value).Any(origin => origin.Syntax == encoder.Syntax);

            bool IsEnded(IOperation step)
                => (step is IInvocationOperation { Instance: { } ended, TargetMethod: var method }
                    && OverridesOrImplements(method, member => IsSame(member, sdk.EndEncoding)) && IsEncoder(ended))
                || IsPassedOn(step, read => Variable(read) is not null && IsEncoder(read));

            bool ProvesNull(IOperation condition, bool outcome)
                => SkipConversions(condition) switch {
                    IIsNullOperation { Operand: var tested } => outcome && IsEncoder(tested),
                    IConstantPatternOperation { Value: var constant } pattern => outcome && IsNullConstant(constant) && MatchedValue(pattern) is { } tested && IsEncoder(tested),
                    IPatternOperation { InputType: var input, NarrowedType: var narrowed } pattern when !outcome && IsSame(narrowed, input)
                        && pattern is IDeclarationPatternOperation or ITypePatternOperation or IRecursivePatternOperation {
                            PropertySubpatterns.IsEmpty: true, DeconstructionSubpatterns.IsEmpty: true,
                        } => MatchedValue(pattern) is { } tested && IsEncoder(tested),
                    var test => DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && outcome == equal
                        && ((IsNullConstant(left) && IsEncoder(right)) || (IsNullConstant(right) && IsEncoder(left))),
                };

            return !IsPassedOn(encoder, static _ => true) && flow.Escapes(encoder, IsEnded, rejected: ProvesNull);
        }

        return [
            .. hasClosings
                ? [new AnalyzerAction.MemberReference([.. sdk.ClosingMembers.Keys], (operation, analysis)
                    => (operation is IInvocationOperation || (operation is IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } && write.Target == operation))
                        && TargetSymbol(operation) is { } member && pairs.Close(member) is { } close
                        && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                        && OpenedState(operation, analysis.ContainingSymbol, flow) is { } open && !pairs.IsClosedByCallee(flow, operation, close, effects, analysis.CancellationToken)
                        && ((IsOneOf(member, sdk.UndoRecords) && open is IInvocationOperation call && IsResultDiscarded(call)) || pairs.Leaks(flow, open, close))
                        ? [ClosingPairs.Finding(open, member, close)]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            .. hasClosings && sdk.Conduit is { } conduit
                ? [new AnalyzerAction.NamedType(type => InheritsFrom(type, conduit) ? new ConduitState(host, type, sdk, pairs) : null)]
                : Array.Empty<AnalyzerAction>(),
            .. hasClosings && (!effects.Sequences.IsEmpty || !effects.Binds.IsEmpty)
                ? [new AnalyzerAction.MemberReference([.. effects.Sequences, .. effects.Binds], (operation, analysis)
                    => EffectSteps.Sequence(operation, effects) is (var earlier, var later) && Root(operation).Descendants().Any(step => pairs.Close(TargetSymbol(step)) is not null)
                        ? new EffectSteps(effects, pairs, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                            .UnprotectedPairs(earlier, later, FirstAncestor<IInvocationOperation>(operation, call => IsOneOf(call.TargetMethod, effects.UninterruptibleScopes)) is not null)
                        : [])]
                : Array.Empty<AnalyzerAction>(),
            .. hasEncoders
                ? [new AnalyzerAction.MemberReference(sdk.Encoders, (operation, analysis)
                    => operation is IInvocationOperation or IPropertyReferenceOperation && TargetSymbol(operation) is { } member && sdk.EndEncoding is { } end
                        && IsUnended(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                        ? [ClosingPairs.Finding(operation, member, end)]
                        : [])]
                : Array.Empty<AnalyzerAction>(),
        ];
    }
}
