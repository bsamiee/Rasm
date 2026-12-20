using System.Collections.Concurrent;
using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;
using Taraz.Rhino.RhinoCommon;

namespace Taraz.Rhino.CallReachability;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class CallbackDispatch(CompilationStart host, RhinoCommonSymbols rhino) {
    private readonly ConcurrentDictionary<IParameterSymbol, bool> _dispatch = new(DeclarationComparer.s_shared);

    private readonly ImmutableArray<ISymbol> _interfaceEffects = host.Members(MemberRole.UiDispatch);

    private readonly ImmutableArray<ISymbol> _lifts = host.Members("O:LanguageExt.IO.lift", "O:LanguageExt.IO.liftAsync", "O:LanguageExt.IO.liftVAsync");

    private readonly ImmutableArray<ISymbol> _runs = host.Members(
        "O:LanguageExt.IO`1.Run", "O:LanguageExt.IO`1.RunAsync", "O:LanguageExt.IOExtensions.RunSafe", "O:LanguageExt.IOExtensions.RunSafeAsync");

    private readonly EffectSdk _effects = host.Table(static start => new EffectSdk(start));

    internal bool OnInterface(IOperation condition, bool outcome)
        => SkipConversions(condition) switch {
            IRecursivePatternOperation {
                DeconstructionSubpatterns.IsEmpty: true, InputType: var input, NarrowedType: var narrowed,
                PropertySubpatterns: [{ Member: var member, Pattern: IConstantPatternOperation { Value.ConstantValue: { HasValue: true, Value: bool test } } }],
            } when outcome || IsSame(narrowed, input) => OnInterface(member, outcome == test),
            var step => IsOneOf(TargetSymbol(step), outcome ? rhino.IsOnMainThread : rhino.InvokeRequired),
        };

    internal bool Dispatches(IOperation operation, CallGraph.Edge edge, Func<DataFlow> flow, CancellationToken token)
        => edge.Taker is { } taker && (rhino.Dispatchers.Contains(taker)
            || (IsInSource(taker) && CallGraph.Arguments(operation).Any(argument => argument.Value.Syntax.Span.Contains(edge.Site.SourceSpan) && Dispatches(argument, token)))
            || ((IsOneOf(taker, _lifts) || IsOneOf(taker, _effects.Binds)) && (IsOneOf(edge.Consumer, _interfaceEffects) || RunsOnInterface(operation, flow(), token))));

    private bool Dispatches(IArgumentOperation argument, CancellationToken token, ImmutableHashSet<IParameterSymbol>? path = null)
        => argument.Parent is IInvocationOperation call && (rhino.Dispatchers.Contains(call.TargetMethod)
            || (argument.Parameter is { Type.TypeKind: TypeKind.Delegate } parameter && IsNonVirtual(call.TargetMethod) && IsInSource(call.TargetMethod)
                && path?.Contains(parameter.OriginalDefinition) is not true
                && _dispatch.GetOrAdd(parameter.OriginalDefinition, slot => Forwarded(slot, token, path ?? [with(DeclarationComparer.s_shared)]))));

    private bool Forwarded(IParameterSymbol slot, CancellationToken token, ImmutableHashSet<IParameterSymbol> path)
        => slot.ContainingSymbol is IMethodSymbol method && (method.PartialImplementationPart ?? method).DeclaringSyntaxReferences
            .Select(reference => host.Operation(reference.GetSyntax(token), token)).OfType<IMethodBodyOperation>().Any(body => {
                DataFlow? flow = null;
                bool OnInterfacePath(IOperation call)
                    => (flow ??= host.Flow(body, ControlFlowGraph.Create(body, token), token)).Guarded(call, OnInterface)
                    && !flow.Before(call, step => step is IAwaitOperation || rhino.TestsThread(step)).Nearest.Any(static step => step is IAwaitOperation);

                return body.Descendants().OfType<IParameterReferenceOperation>().Where(read => IsSame(read.Parameter, slot)).ToImmutableArray() is { IsEmpty: false } uses
                    && uses.All(read => ExplicitParent(read) switch {
                        IArgumentOperation argument => Dispatches(argument, token, path.Add(slot)),
                        IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke } invocation
                            => CallGraph.EnclosingFunction(invocation) is null && OnInterfacePath(invocation),
                        _ => false,
                    });
            });

    private bool RunsOnInterface(IOperation effect, DataFlow flow, CancellationToken token) {
        IEnumerable<IOperation> Uses(IOperation value)
            => flow.Copies(value).Select(static copy => ExplicitParent(copy) switch {
                IArgumentOperation argument => argument.Parent,
                IVariableInitializerOperation or ISimpleAssignmentOperation { Target: ILocalReferenceOperation or IParameterReferenceOperation } => null,
                var consumer => consumer,
            }).OfType<IOperation>();
        bool Continues(IOperation step) => step is IInvocationOperation call && IsOneOf(call.TargetMethod, _effects.Binds);
        bool Dispatched(IOperation use)
            => IsOneOf(TargetSymbol(use), _interfaceEffects)
            || (use is IInvocationOperation run && IsOneOf(run.TargetMethod, _runs)
                && CallGraph.EnclosingFunction(run) is IAnonymousFunctionOperation lambda && ExplicitParent(lambda) is IDelegateCreationOperation creation
                && ExplicitParent(creation) is IArgumentOperation argument && Dispatches(argument, token));

        return TraverseBreadthFirst(Uses(effect), step => Continues(step) ? Uses(step) : []).Where(step => !Continues(step)).ToImmutableArray()
            is { IsEmpty: false } uses && uses.All(Dispatched);
    }
}
