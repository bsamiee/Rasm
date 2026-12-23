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

    private readonly ImmutableArray<ISymbol> _interfaceEffects = host.Members(MemberRole.UiDispatch);

    private readonly ImmutableArray<ISymbol> _runs = host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");

    private readonly EffectSdk _effects = host.Table(static start => new EffectSdk(start));

    internal ExecutionThread? ThreadTest(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IRecursivePatternOperation {
                DeconstructionSubpatterns.IsEmpty: true,
                PropertySubpatterns: [{ Member: var member, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool test } } }],
            } when outcome => ThreadTest(member, test),
            var step when IsOneOf(TargetSymbol(step), rhino.IsOnMainThread) => outcome ? ExecutionThread.Interface : ExecutionThread.Worker,
            var step when outcome && IsOneOf(TargetSymbol(step), rhino.InvokeRequired) => ExecutionThread.Worker,
            _ => null,
        };

    internal bool Dispatches(IOperation operation, CallGraph.Edge edge, Func<DataFlow> flow, CancellationToken token)
        => edge.Taker is { } taker && (IsDispatcher(operation, taker, flow)
            || (IsInSource(taker) && CallGraph.Arguments(operation).Any(argument => argument.Value.Syntax.Span.Contains(edge.Site.SourceSpan) && Dispatches(argument, flow, token)))
            || ((IsOneOf(taker, _effects.EffectLifts) || IsOneOf(taker, _effects.Binds))
                && (IsOneOf(edge.Consumer, _interfaceEffects) || RunsOnInterface(operation, flow(), token))));

    private bool Dispatches(IArgumentOperation argument, Func<DataFlow> flow, CancellationToken token)
        => argument.Parent is IInvocationOperation call && (IsDispatcher(call, call.TargetMethod, flow)
            || (ForwardedSlot(argument) is { } slot && _dispatch.GetOrAdd(slot, parameter => TraverseBreadthFirst(
                [(Slot: (IParameterSymbol?)parameter, Dispatched: false)], row => row.Slot is { } next ? Uses(next, token) : [])
                .Where(static row => row.Slot is null).ToImmutableArray() is { IsEmpty: false } terminals && terminals.All(static row => row.Dispatched))));

    private static IParameterSymbol? ForwardedSlot(IArgumentOperation argument)
        => argument is { Parameter: { Type.TypeKind: TypeKind.Delegate } parameter, Parent: IInvocationOperation { IsVirtual: false, TargetMethod: var method } }
            && IsInSource(method) ? parameter.OriginalDefinition : null;

    private bool IsDispatcher(IOperation call, ISymbol target, Func<DataFlow> flow)
        => rhino.Dispatchers.Contains(target) && (!IsOneOf(target, rhino.FrameDispatchers)
            || !HasCurrentThreadTest(call, flow(), (condition, outcome) => !outcome && IsOneOf(TargetSymbol(condition), rhino.InvokeRequired)));

    private static bool HasCurrentThreadTest(IOperation site, DataFlow flow, Func<IOperation, bool, bool> proves)
        => flow.Before(site, static step => step is IAwaitOperation).Nearest is var awaits
        && flow.Guarded(site, (condition, outcome) => proves(SkipConversions(condition), outcome)
            && ContainingBody(condition) == ContainingBody(site)
            && !awaits.Any(awaited => flow.Reaches(condition, awaited, static _ => false)));

    private IEnumerable<(IParameterSymbol? Slot, bool Dispatched)> Uses(IParameterSymbol slot, CancellationToken token)
        => slot.ContainingSymbol is IMethodSymbol method ? (method.PartialImplementationPart ?? method).DeclaringSyntaxReferences
            .Select(reference => host.Operation(reference.GetSyntax(token), token)).OfType<IMethodBodyOperation>().SelectMany(body => {
                DataFlow flow = host.Flow(body, ControlFlowGraph.Create(body, token), token);
                return body.Descendants().OfType<IParameterReferenceOperation>().Where(read => IsSame(read.Parameter, slot)
                    || (read.Parameter.Ordinal == slot.Ordinal && IsSame(read.Parameter.ContainingSymbol, method.PartialImplementationPart)))
                    .SelectMany(flow.Copies).Select(ExplicitParent).Where(static use => use is not (IVariableInitializerOperation
                        or ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation }))
                    .Select((IParameterSymbol? Slot, bool Dispatched) (use) => use switch {
                        IArgumentOperation { Parent: IInvocationOperation call } when IsDispatcher(call, call.TargetMethod, () => flow) => (null, true),
                        IArgumentOperation argument when ForwardedSlot(argument) is { } next => (next, false),
                        IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } call
                            => (null, HasCurrentThreadTest(call, flow, (condition, outcome) => ThreadTest(condition, outcome) is ExecutionThread.Interface)),
                        _ => (null, false),
                    }).DefaultIfEmpty((null, false));
            }) : [(null, false)];

    private bool RunsOnInterface(IOperation effect, DataFlow flow, CancellationToken token) {
        IEnumerable<IOperation> Uses(IOperation value)
            => flow.Copies(value).Select(static copy => ExplicitParent(copy) switch {
                IArgumentOperation argument => argument.Parent,
                IVariableInitializerOperation or ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } => null,
                var consumer => consumer,
            }).OfType<IOperation>();
        bool Continues(IOperation step) => IsOneOf(TargetSymbol(step), _effects.Binds) || _effects.Sequence(step) is not null;
        bool Dispatched(IOperation use)
            => IsOneOf(TargetSymbol(use), _interfaceEffects)
            || (use is IInvocationOperation run && IsOneOf(run.TargetMethod, _runs)
                && CallGraph.EnclosingFunction(run) is IAnonymousFunctionOperation lambda && ExplicitParent(lambda) is IDelegateCreationOperation creation
                && ExplicitParent(creation) is IArgumentOperation argument && Dispatches(argument, () => flow, token));

        return TraverseBreadthFirst(Uses(effect), step => Continues(step) ? Uses(step) : []).Where(step => !Continues(step)).ToImmutableArray()
            is { IsEmpty: false } uses && uses.All(Dispatched);
    }
}
