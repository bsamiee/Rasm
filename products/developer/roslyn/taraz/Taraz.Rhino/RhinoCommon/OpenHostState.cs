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

file sealed class ConduitState(CompilationStart host, INamedTypeSymbol conduit, ClosingPairs pairs) : ScopeAnalyzer<DrawFact, SymbolAnalysisContext> {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<DrawFact> Facts(OperationBlockAnalysisContext block) {
        if (block.OwningSymbol is not IMethodSymbol { IsOverride: true } method || !IsSame(method.ContainingType, conduit)) return [];

        bool isBefore = OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, pairs.BeforeDraw));
        bool isAfter = !isBefore && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, pairs.AfterDraw));
        return (isBefore || isAfter)
            && block.OperationBlocks.FirstOrDefault(static body => body is IBlockOperation or IMethodBodyOperation) is { } body
            && body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).ToImmutableArray() is var steps
            && steps.OfType<IInvocationOperation>().Where(call
                => isBefore ? pairs.Close(call.TargetMethod) is not null : pairs.Closings.Contains(call.TargetMethod))
                .ToImmutableArray() is { IsEmpty: false } calls
            && steps.FirstOrDefault(static step => step.ChildOperations.Count is 0) is { } entry
            ? Facts(method, isBefore, entry, calls, host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken))
            : [];
    }

    private IEnumerable<DrawFact> Facts(IMethodSymbol method, bool isBefore, IOperation entry, ImmutableArray<IInvocationOperation> calls, DataFlow flow)
        => isBefore
            ? calls.Select(call => pairs.Close(call.TargetMethod) is { } close && pairs.IsDrawCall(call, method, flow, pairs.BeforeDraw) && pairs.Leaks(flow, call, close)
                ? (DrawFact)new DrawFact.Push(close, !flow.Exits(entry, step => step.Syntax == call.Syntax), ClosingPairs.Finding(call, call.TargetMethod, close))
                : null).OfType<DrawFact>()
            : from pops in calls
                  .Where(call => pairs.IsDrawCall(call, method, flow, pairs.AfterDraw))
                  .GroupBy(static call => OriginalDeclaration(call.TargetMethod), SymbolEqualityComparer.Default)
              let grouped = pops.ToImmutableArray()
              select (DrawFact)new DrawFact.Pop(pops.Key, MinimumPops(flow, entry, grouped), grouped.Length);

    private static int MinimumPops(DataFlow flow, IOperation entry, ImmutableArray<IInvocationOperation> pops) {
        ImmutableHashSet<SyntaxNode> sites = [.. pops.Select(static pop => pop.Syntax)];
        bool IsPop(IOperation step) => sites.Contains(step.Syntax);
        return TraverseBreadthFirst([(Step: entry, Count: 0)], row => pops.Where(pop => flow.Reaches(row.Step, pop, IsPop)).Select(pop => (Step: (IOperation)pop, Count: row.Count + 1)))
            .FirstOrDefault(row => row.Count == pops.Length || flow.Exits(row.Step, IsPop)).Count;
    }

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<DrawFact> facts, SymbolAnalysisContext end)
        => from pushes in facts.OfType<DrawFact.Push>().ToLookup(static push => push.Close, SymbolEqualityComparer.Default)
           let pops = facts.OfType<DrawFact.Pop>().Where(pop => IsSame(pop.Close, pushes.Key)).ToImmutableArray()
           let certain = pushes.Where(static push => push.RunsAlways).ToImmutableArray()
           from push in certain.OrderByDescending(static push => push.Finding.Location.SourceSpan.Start).Skip(pops.Sum(static pop => pop.Minimum))
               .Concat(pushes.Where(push => !push.RunsAlways && pops.Sum(static pop => pop.Count) <= certain.Length))
           select push.Finding;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class OpenHostStateRule() : CompilationStartAnalyzer(Descriptors.OpenHostState) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        RhinoCommonSymbols sdk = host.Table(static start => new RhinoCommonSymbols(start));
        ClosingPairs pairs = host.Table(start => new ClosingPairs(start, sdk));
        if (pairs.ClosingMembers.IsEmpty && pairs.Encoders.IsEmpty) return [];

        EffectSdk effects = host.Table(static start => new EffectSdk(start));

        IOperation? OpenedState(IOperation operation, ISymbol container, DataFlow flow)
            => operation switch {
                IInvocationOperation call => pairs.IsDrawCall(call, container, flow, pairs.BeforeDraw) ? null : call,
                IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } property when write.Target == operation
                    && flow.ReachingDefinitions(write.Value) is { IsEmpty: false } origins && origins.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })
                    && !flow.Guarded(write, (condition, outcome) => !outcome && ClosingPairs.IsRead(flow, property, condition)) => write,
                _ => null,
            };

        bool IsUnended(IOperation encoder, DataFlow flow) {
            bool IsEncoder(IOperation value) => flow.ReachingDefinitions(value).Any(origin => origin.Syntax == encoder.Syntax);

            bool IsEnded(IOperation step)
                => (step is IInvocationOperation { Instance: { } ended, TargetMethod: var method }
                    && OverridesOrImplements(method, member => IsSame(member, pairs.EndEncoding)) && IsEncoder(ended))
                || IsPassedOn(step, read => Variable(read) is not null && IsEncoder(read));

            bool ProvesNull(IOperation condition, bool outcome)
                => SkipConversions(condition) switch {
                    IIsNullOperation { Operand: var tested } => outcome && IsEncoder(tested),
                    IPatternOperation pattern => RhinoCommonSymbols.NullPatternPolarity(pattern) == outcome && MatchedValue(pattern) is { } tested && IsEncoder(tested),
                    var test => DataFlow.Compared(test, sdk.Equalities) is (var left, var right, var equal) && outcome == equal
                        && ((IsNullConstant(left) && IsEncoder(right)) || (IsNullConstant(right) && IsEncoder(left))),
                };

            return !IsPassedOn(encoder, static _ => true) && flow.Escapes(encoder, IsEnded, rejected: ProvesNull);
        }

        return [
            new AnalyzerAction.MemberReference([.. pairs.ClosingMembers.Keys], (operation, analysis)
                => (operation is IInvocationOperation || (operation is IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } && write.Target == operation))
                    && TargetSymbol(operation) is { } member && pairs.Close(member) is { } close
                    && host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken) is var flow
                    && OpenedState(operation, analysis.ContainingSymbol, flow) is { } open && !pairs.IsClosedByCallee(flow, operation, close, effects, analysis.CancellationToken)
                    && ((IsOneOf(member, sdk.UndoRecords) && open is IInvocationOperation call && IsResultDiscarded(call)) || pairs.Leaks(flow, open, close))
                    ? [ClosingPairs.Finding(open, member, close)]
                    : []),
            .. sdk.Conduit is { } conduit
                ? [new AnalyzerAction.NamedType(type => InheritsFrom(type, conduit) ? new ConduitState(host, type, pairs) : null)]
                : Array.Empty<AnalyzerAction>(),
            new AnalyzerAction.MemberReference(pairs.ClosingMembers.IsEmpty ? [] : [.. effects.Sequences, .. effects.Binds], (operation, analysis)
                => EffectSteps.Sequence(operation, effects) is (var earlier, var later)
                    ? new EffectSteps(effects, pairs, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                        .UnprotectedPairs(earlier, later, FirstAncestor<IInvocationOperation>(operation, call => IsOneOf(call.TargetMethod, effects.UninterruptibleScopes)) is not null)
                    : []),
            new AnalyzerAction.MemberReference(pairs.Encoders, (operation, analysis)
                => operation is IInvocationOperation or IPropertyReferenceOperation && TargetSymbol(operation) is { } member && pairs.EndEncoding is { } end
                    && IsUnended(operation, host.Flow(operation, analysis.GetControlFlowGraph(), analysis.CancellationToken))
                    ? [ClosingPairs.Finding(operation, member, end)]
                    : []),
        ];
    }
}
