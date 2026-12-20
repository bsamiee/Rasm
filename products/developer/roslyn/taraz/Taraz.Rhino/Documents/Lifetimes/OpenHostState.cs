using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents.Lifetimes;

// --- [MODELS] --------------------------------------------------------------------------

file closed record DrawFact(ISymbol Close) {
    internal sealed record Push(ISymbol Close, Diagnostic Finding) : DrawFact(Close);

    internal sealed record Pop(ISymbol Close, int Minimum) : DrawFact(Close);
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class ConduitState(CompilationStart host, INamedTypeSymbol conduit, ClosingPairs pairs) : ScopeAnalyzer<DrawFact, SymbolAnalysisContext> {
    internal override bool ReadsBlocks => true;

    protected override IEnumerable<DrawFact> Facts(OperationBlockAnalysisContext block)
        => block.OwningSymbol is IMethodSymbol { IsOverride: true } method && IsSame(method.ContainingType, conduit)
            && OverriddenMembersAndSelf(method).FirstOrDefault(member => IsOneOf(member, pairs.BeforeDraw) || IsOneOf(member, pairs.AfterDraw)) is { } callback
            && block.OperationBlocks.FirstOrDefault(static body => body is IBlockOperation or IMethodBodyOperation) is { } body
                ? Facts(method, body, IsOneOf(callback, pairs.BeforeDraw), block) : [];

    private IEnumerable<DrawFact> Facts(IMethodSymbol method, IOperation body, bool before, OperationBlockAnalysisContext block) {
        DataFlow? flow = null;
        DataFlow Paths() => flow ??= host.Flow(body, block.GetControlFlowGraph(body), block.CancellationToken);
        IEnumerable<IInvocationOperation> calls = body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))
            .OfType<IInvocationOperation>().Where(call => (before ? pairs.Close(call.TargetMethod) is not null : pairs.Closings.Contains(call.TargetMethod))
                && pairs.IsDrawCall(call, method, Paths(), before ? pairs.BeforeDraw : pairs.AfterDraw));
        return before
            ? from call in calls
              let close = pairs.Close(call.TargetMethod)
              where close is not null && pairs.Leaks(Paths(), call, close)
              select (DrawFact)new DrawFact.Push(close, ClosingPairs.Finding(call, call.TargetMethod, close))
            : from pops in calls.GroupBy(static call => OriginalDeclaration(call.TargetMethod), DeclarationComparer.s_shared)
              let sites = pops.Select(static pop => pop.Syntax).ToImmutableHashSet()
              select (DrawFact)new DrawFact.Pop(pops.Key, MinimumPops(Paths(), Root(body), sites));
    }

    private static int MinimumPops(DataFlow flow, IOperation exit, ImmutableHashSet<SyntaxNode> pops)
        => TraverseBreadthFirst([(Before: exit, Count: 0)], row => flow.Before(row.Before, step => pops.Contains(step.Syntax)).Nearest
                .Select(prior => (Before: prior, Count: row.Count + 1)))
            .FirstOrDefault(row => row.Count >= pops.Count || flow.Before(row.Before, step => pops.Contains(step.Syntax)).FromEntry).Count;

    protected override IEnumerable<Diagnostic> Find(ImmutableArray<DrawFact> facts, SymbolAnalysisContext end)
        => from stack in facts.ToLookup(static fact => fact.Close, DeclarationComparer.s_shared)
           let available = stack.OfType<DrawFact.Pop>().Sum(static pop => pop.Minimum)
           from push in stack.OfType<DrawFact.Push>().OrderByDescending(static push => push.Finding.Location.SourceSpan.Start).Skip(available)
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
                    && pairs.OpenedState(operation, analysis.ContainingSymbol, flow) is { } open && !pairs.IsClosedByCallee(flow, operation, close, effects, analysis.CancellationToken)
                    && ((IsOneOf(member, sdk.UndoRecords) && open is IInvocationOperation call && IsResultDiscarded(call)) || pairs.Leaks(flow, open, close))
                    ? [ClosingPairs.Finding(open, member, close)]
                    : []),
            .. sdk.Conduit is { } conduit
                ? [new AnalyzerAction.NamedType(type => InheritsFrom(type, conduit) ? new ConduitState(host, type, pairs) : null)]
                : Array.Empty<AnalyzerAction>(),
            new AnalyzerAction.Operation(pairs.ClosingMembers.IsEmpty || effects.EffectLifts.IsEmpty ? [] : [OperationKind.Binary, OperationKind.Invocation], (operation, analysis)
                => effects.Sequence(operation) is (var earlier, var later)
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
