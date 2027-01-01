using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.Documents.Lifetimes;

namespace Taraz.Rhino.Execution;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class CallbackDispatch(CompilationStart host, RhinoCommonSymbols rhino) {
    private readonly ConcurrentDictionary<IParameterSymbol, bool> _dispatch = new(DeclarationComparer.s_shared);

    private readonly EffectSdk _effects = host.Table(static start => new EffectSdk(start));
    private readonly ImmutableArray<ISymbol> _interfaceEffects = host.Members(MemberRole.UiDispatch);

    private readonly ImmutableArray<ISymbol> _runs = host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");

    internal bool OnThread(IOperation site, DataFlow flow, ExecutionThread thread, ImmutableArray<IOperation> awaits = default)
        => HasCurrentThreadTest(site, flow, (condition, outcome) => ThreadTest(condition, outcome) == thread, awaits);

    private ExecutionThread? ThreadTest(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IRecursivePatternOperation {
                DeconstructionSubpatterns.IsEmpty: true,
                PropertySubpatterns: [{ Member: var member, Pattern: IConstantPatternOperation { Value.ConstantValue.Value: bool test } }],
            } when outcome => ThreadTest(member, test),
            var step when IsOneOf(TargetSymbol(step), rhino.IsOnMainThread) => outcome ? ExecutionThread.Interface : ExecutionThread.Worker,
            var step when outcome && IsOneOf(TargetSymbol(step), rhino.InvokeRequired) => ExecutionThread.Worker,
            _ => null,
        };

    internal bool Dispatches(IOperation operation, CallGraph.Edge edge, Func<DataFlow> flow, CancellationToken token)
        => edge.Taker is { } taker && (IsDispatcher(operation, taker, flow)
            || (IsInSource(taker) && CallGraph.Arguments(operation).Any(argument => argument.Value.Syntax.Span.Contains(edge.Site.SourceSpan) && ForwardsToDispatcher(argument, token)))
            || ((IsOneOf(taker, _effects.EffectLifts) || IsOneOf(taker, _effects.Binds))
                && (IsOneOf(edge.Consumer, _interfaceEffects) || RunsOnInterface(operation, flow(), token))));

    private bool ForwardsToDispatcher(IArgumentOperation argument, CancellationToken token)
        => ForwardedSlot(argument) is { } slot && _dispatch.GetOrAdd(slot, parameter => AllDispatched(parameter, next => Uses(next, token)));

    private static bool AllDispatched<T>(T start, Func<T, IEnumerable<(T? Next, bool Dispatched)>> uses) where T : class
        => TraverseBreadthFirst([(Next: (T?)start, Dispatched: false)], row => row.Next is { } next ? uses(next).DefaultIfEmpty() : [])
            .Where(static row => row.Next is null).DefaultIfEmpty().All(static row => row.Dispatched);

    private static IParameterSymbol? ForwardedSlot(IArgumentOperation argument)
        => argument is { Parameter: { Type.TypeKind: TypeKind.Delegate } parameter, Parent: IInvocationOperation { IsVirtual: false, ConstrainedToType: null, TargetMethod: var method } }
            && IsInSource(method) ? parameter.OriginalDefinition : null;

    private bool IsDispatcher(IOperation call, ISymbol target, Func<DataFlow> flow)
        => rhino.Dispatchers.Contains(target) && (!IsOneOf(target, rhino.FrameDispatchers)
            || !HasCurrentThreadTest(call, flow(), (condition, outcome) => !outcome && IsOneOf(TargetSymbol(condition), rhino.InvokeRequired)));

    private static bool HasCurrentThreadTest(IOperation site, DataFlow flow, Func<IOperation, bool, bool> proves, ImmutableArray<IOperation> suspensions = default)
        => (suspensions.IsDefault ? flow.Before(site, static step => step is IAwaitOperation).Nearest : suspensions) is var awaits
        && flow.Guarded(site, (condition, outcome) => proves(SkipConversions(condition), outcome)
            && ContainingBody(condition) == ContainingBody(site)
            && !awaits.Any(awaited => flow.Reaches(condition, awaited, static _ => false)));

    private IEnumerable<(IParameterSymbol? Next, bool Dispatched)> Uses(IParameterSymbol slot, CancellationToken token)
        => slot.ContainingSymbol is IMethodSymbol method ? (method.PartialImplementationPart ?? method).DeclaringSyntaxReferences
            .Select(reference => host.Operation(reference.GetSyntax(token), token)).OfType<IMethodBodyOperation>().SelectMany(body => {
                DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, token), token);
                return body.Descendants().OfType<IParameterReferenceOperation>().Where(read => IsSame(read.Parameter, slot)
                    || (read.Parameter.Ordinal == slot.Ordinal && IsSame(read.Parameter.ContainingSymbol, method.PartialImplementationPart)))
                    .SelectMany(flow.Copies).Select(ExplicitParent).Where(static use => use is not (IVariableInitializerOperation
                        or ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation }))
                    .Select((IParameterSymbol? Next, bool Dispatched) (use) => use switch {
                        IArgumentOperation { Parent: IInvocationOperation call } when IsDispatcher(call, call.TargetMethod, () => flow) => (null, true),
                        IArgumentOperation argument when ForwardedSlot(argument) is { } next => (next, false),
                        IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } call
                            => (null, OnThread(call, flow, ExecutionThread.Interface)),
                        _ => (null, false),
                    });
            }) : [];

    private bool RunsOnInterface(IOperation effect, DataFlow flow, CancellationToken token) {
        IEnumerable<(IOperation? Next, bool Dispatched)> Consumers(IOperation value)
            => flow.Copies(value).Select(static copy => ExplicitParent(copy) switch {
                IArgumentOperation argument => argument.Parent,
                IVariableInitializerOperation or ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } => null,
                var consumer => consumer,
            }).OfType<IOperation>().Select((IOperation? Next, bool Dispatched) (use) => TargetSymbol(use) switch {
                var target when IsOneOf(target, _effects.Binds) || _effects.Sequence(use) is not null => (use, false),
                var target when IsOneOf(target, _interfaceEffects) => (null, true),
                var target when IsOneOf(target, _runs) && use is IInvocationOperation && CallGraph.EnclosingFunction(use) is IAnonymousFunctionOperation lambda
                    && ExplicitParent(lambda) is IDelegateCreationOperation creation && ExplicitParent(creation) is IArgumentOperation { Parent: IInvocationOperation call } argument
                    => (null, IsDispatcher(call, call.TargetMethod, () => flow) || ForwardsToDispatcher(argument, token)),
                _ => (null, false),
            });

        return AllDispatched(effect, Consumers);
    }
}
