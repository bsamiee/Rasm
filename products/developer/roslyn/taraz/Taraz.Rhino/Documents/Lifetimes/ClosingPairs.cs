using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.Documents.Lifetimes;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ClosingPairs(CompilationStart host, RhinoCommonSymbols sdk) {
    private ImmutableArray<ISymbol> DrawPipeline { get; } = host.Members("P:Rhino.Display.DrawEventArgs.Display");

    internal ImmutableArray<ISymbol> BeforeDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PreDrawObjects");

    internal ImmutableArray<ISymbol> AfterDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PostDrawObjects");

    private ImmutableArray<ISymbol> RedrawMethods { get; } = host.Members("M:Rhino.DocObjects.Tables.ViewTable.EnableRedraw(System.Boolean,System.Boolean,System.Boolean)");

    private ImmutableArray<ISymbol> RedrawState { get; } = host.Members("P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled");

    internal ImmutableDictionary<ISymbol, ISymbol> ClosingMembers => field ??= (
        from open in host.Members("T:Rhino.Display.DisplayPipeline", "T:Rhino.Runtime.ViewCaptureWriter", "T:Rhino.FileIO.TextLog",
                "T:Rhino.Render.RenderContent", "T:Rhino.Render.PostEffects.PostEffect", "T:Rhino.Render.RenderMaterialTable",
                "T:Rhino.Render.RenderEnvironmentTable", "T:Rhino.Render.RenderTextureTable", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader")
            .OfType<INamedTypeSymbol>().SelectMany(static owner => owner.GetMembers())
            .Concat(sdk.UndoRecords).Concat(host.Members("O:Rhino.Display.RhinoView.BeginDynamicViewChange"))
        let end = open switch {
            IMethodSymbol { Name: "Push2dProjection" } => "PopProjection",
            IMethodSymbol { Name: ['P', 'u', 's', 'h', .. var suffix] } => $"Pop{suffix}",
            IMethodSymbol { Name: ['B', 'e', 'g', 'i', 'n', .. var suffix] } => $"End{suffix}",
            _ => null,
        }
        where end is not null
        let close = open.ContainingType.GetMembers(end).OfType<IMethodSymbol>().FirstOrDefault(candidate => candidate.DeclaredAccessibility == open.DeclaredAccessibility)
        where close is not null
        select (Open: open, Close: (ISymbol)close)).Concat(
            RedrawState.Concat(host.Members("P:Rhino.RhinoDoc.UndoRecordingEnabled", "P:Grasshopper2.Doc.SolutionServer.EnableSolutions"))
                .Select(static property => (Open: property, Close: property)))
        .Concat(from method in RedrawMethods from property in RedrawState select (Open: method, Close: property))
        .ToImmutableDictionary(static pair => pair.Open, static pair => pair.Close, DeclarationComparer.s_shared);

    private ImmutableArray<ISymbol> Streams { get; } = host.Members("T:Rhino.FileIO.TextLog", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader");

    private ImmutableArray<ISymbol> Pairs { get; } = host.Members(MemberRole.PairedCallbacks);

    internal IMethodSymbol? EndEncoding { get; } = host.Members("M:Metal.IMTLCommandEncoder.EndEncoding").OfType<IMethodSymbol>().FirstOrDefault();

    internal ImmutableArray<ISymbol> Encoders { get; } = [
        .. from encoder in host.Members("T:Metal.IMTLCommandEncoder")
           from owner in host.Members("T:Metal.IMTLCommandBuffer", "T:Metal.IMTLParallelRenderCommandEncoder", "T:Metal.MTLCommandBuffer_Extensions").OfType<INamedTypeSymbol>()
           from member in owner.GetMembers()
           where member is IPropertySymbol or IMethodSymbol { MethodKind: MethodKind.Ordinary }
               && MemberType(member) is { } result && (IsSame(result, encoder) || result.AllInterfaces.Any(contract => IsSame(contract, encoder)))
           select member,
    ];

    internal ImmutableHashSet<ISymbol> Closings => field ??= [with(DeclarationComparer.s_shared), .. ClosingMembers.Values];

    internal ISymbol? Close(ISymbol? open)
        => OverriddenMembersAndSelf(open).Select(member => ClosingMembers.GetValueOrDefault(member)).OfType<ISymbol>().FirstOrDefault();

    internal static Diagnostic Finding(IOperation site, ISymbol open, ISymbol close) => Diagnostic.Create(Descriptors.OpenHostState, site.Syntax.GetLocation(), DisplayName(open), DisplayName(close));

    internal static bool IsSameReceiver(DataFlow flow, IOperation? left, IOperation? right) => flow.SameOrigin(left, right, static property => !IsInSource(property));

    // --- [LEAKS]

    private (ISymbol Property, IOperation? Instance, IOperation Value)? SwitchWrite(IOperation step)
        => step switch {
            ISimpleAssignmentOperation { Target: IPropertyReferenceOperation property, Value: var value } when IsSame(Close(property.Property), property.Property)
                => (property.Property, property.Instance, value),
            IInvocationOperation call when IsOneOf(call.TargetMethod, RedrawMethods) && RedrawState is [var property] && Argument(call, 0) is { } value
                => (property, call.Instance, value),
            _ => null,
        };

    internal IOperation? OpenedState(IOperation operation, ISymbol container, DataFlow flow)
        => (operation is IPropertyReferenceOperation { Parent: ISimpleAssignmentOperation write } && write.Target == operation ? write : operation) switch {
            var step when SwitchWrite(step) is (var property, var instance, var value) => flow.ReachingDefinitions(value) is { IsEmpty: false } origins
                && origins.All(static origin => origin.ConstantValue is { HasValue: true, Value: false })
                && !flow.Guarded(step, (test, outcome) => !outcome && ReadsSwitch(flow, property, instance, test)) ? step : null,
            IInvocationOperation call when !IsDrawCall(call, container, flow, BeforeDraw) => call,
            _ => null,
        };

    private static bool ReadsSwitch(DataFlow flow, ISymbol property, IOperation? instance, IOperation value)
        => SkipConversions(value) is IPropertyReferenceOperation read && IsSame(property, read.Property) && IsSameReceiver(flow, instance, read.Instance);

    internal bool Leaks(DataFlow flow, IOperation open, ISymbol close) {
        bool isUndoRecord = open is IInvocationOperation record && IsOneOf(record.TargetMethod, sdk.UndoRecords);
        (ISymbol Property, IOperation? Instance, IOperation Value)? suspended = SwitchWrite(open);

        bool IsResult(IOperation value) => flow.ReachingDefinitions(value) is [var source] && source.Syntax == open.Syntax;

        IOperation? WrittenValue(IOperation step)
            => suspended is (var property, var instance, _) && SwitchWrite(step) is (var target, var receiver, var value)
                && IsSame(property, target) && IsSameReceiver(flow, instance, receiver) ? value : null;

        bool IsNested(IOperation step)
            => open is IInvocationOperation start && step is IInvocationOperation next && IsSame(close, Close(next.TargetMethod)) && IsSameReceiver(flow, start.Instance, next.Instance);

        bool IsClosed(IOperation step)
            => suspended is (var property, var instance, _) ? WrittenValue(step) is { } restored
                && flow.ReachingDefinitions(restored) is { IsEmpty: false } origins
                && origins.All(origin => origin.ConstantValue is { HasValue: true, Value: true }
                    ? flow.Guarded(open, (condition, outcome) => outcome && ReadsSwitch(flow, property, instance, condition))
                    : ReadsSwitch(flow, property, instance, origin)
                        && flow.Before(open, prior => prior.Syntax == origin.Syntax || WrittenValue(prior) is not null) is ([var captured], false)
                        && captured.Syntax == origin.Syntax)
                : (open, step) switch {
                    (IInvocationOperation start, IInvocationOperation end) when OverriddenMembersAndSelf(end.TargetMethod).Any(member => IsSame(member, close))
                        => IsSameReceiver(flow, start.Instance, end.Instance) && (!isUndoRecord || (Argument(end, 0) is { } serial && IsResult(serial))),
                    _ => false,
                };

        return isUndoRecord
            ? flow.Escapes(open, IsClosed, rejected: (condition, outcome) => DataFlow.NonzeroTest(condition, outcome) is (var value, false) && IsResult(value))
            : IsOneOf(close.ContainingType, Streams) ? flow.Exits(open, IsClosed, IsNested,
                rejected: open.Type?.SpecialType is SpecialType.System_Boolean ? (tested, result) => !result && IsResult(tested) : null)
            : flow.Escapes(open, IsClosed, suspended is null ? IsNested : null);
    }

    // --- [CALLBACKS]

    internal bool IsClosedByCallee(DataFlow flow, IOperation open, ISymbol close, EffectSdk effects, CancellationToken token) {
        IParameterSymbol? ReceiverParameter(IOperation call, IMethodSymbol? callback)
            => CallGraph.Instance(call) is { } receiver && flow.ReachingDefinitions(receiver) is [IParameterReferenceOperation { Parameter: var parameter }]
            && IsSame(parameter.ContainingSymbol, callback) ? parameter : null;

        bool DeclaresPair(IInvocationOperation call, IParameterSymbol opening, IParameterSymbol closing)
            => opening.Ordinal is 0 && closing.Ordinal is 1 && call.TargetMethod.Parameters.Length is 2 && IsOneOf(call.TargetMethod, Pairs);

        bool ClosesAfterRun(IInvocationOperation run, IOperation step)
            => step is IInvocationOperation end && OverriddenMembersAndSelf(end.TargetMethod).Any(member => IsSame(member, close))
            && IsSameReceiver(flow, CallGraph.Instance(open), end.Instance)
            && (!IsOneOf(TargetSymbol(open), sdk.UndoRecords)
                || (Argument(end, 0) is { } serial && flow.ReachingDefinitions(serial) is [var origin] && origin.Syntax == run.Syntax));

        bool PairsArguments(IAnonymousFunctionOperation lambda, IInvocationOperation call, IParameterSymbol opening, IArgumentOperation other)
            => other.Parameter is { } closing && !IsSame(opening, closing)
            && flow.ReachingDefinitions(other.Value, effects.Prepared) is { IsEmpty: false } ends
            && ends.All(end => OverriddenMembersAndSelf(TargetSymbol(end)).Any(member => IsSame(member, close))
                && (IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(end))
                    ? effects.IsReleaseArgument(call, closing) || DeclaresPair(call, opening, closing)
                        || RunsInOrder(call.TargetMethod, opening, closing, receiver: null, IsOneOf(close.ContainingType, Streams), token)
                    : ReceiverParameter(open, lambda.Symbol) is { } first && ReceiverParameter(end, Lambda(other.Value)?.Symbol) is { } last
                        && ((first.Ordinal == last.Ordinal && DeclaresPair(call, opening, closing))
                            || RunsInOrder(call.TargetMethod, opening, closing, (first.Ordinal, last.Ordinal), IsOneOf(close.ContainingType, Streams), token))));

        return CallGraph.EnclosingFunction(open) is IAnonymousFunctionOperation lambda && ExplicitParent(lambda) is IDelegateCreationOperation creation
            && ExplicitParent(creation) is IArgumentOperation { Parameter: { } opening, Parent: IInvocationOperation call }
            && ((IsOneOf(call.TargetMethod, effects.EffectLifts)
                && (effects.ImmediateRun(call) is not { } run || !flow.Exits(run, step => ClosesAfterRun(run, step))))
                || (!IsOneOf(TargetSymbol(open), sdk.UndoRecords)
                && call.Arguments.Any(other => PairsArguments(lambda, call, opening, other))));
    }

    private bool RunsInOrder(IMethodSymbol method, IParameterSymbol opening, IParameterSymbol closing, (int Acquire, int Release)? receiver, bool ignoresExceptions, CancellationToken token) {
        IMethodSymbol implementation = (method.PartialImplementationPart ?? method).OriginalDefinition;
        bool Calls(DataFlow flow, IOperation step, IParameterSymbol callback)
            => step is IInvocationOperation { TargetMethod.MethodKind: MethodKind.DelegateInvoke, Instance: { } invoked }
            && flow.ReachingDefinitions(invoked) is [var origin] && IsSame(Variable(origin), implementation.Parameters[callback.Ordinal]);

        bool Paired(IOperation code)
            => code is IMethodBodyOperation { Parent: null } body
            && host.Flow(body, ControlFlowGraph.Create(body, token), token) is var paths
            && body.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation)).OfType<IInvocationOperation>()
                .Where(step => Calls(paths, step, opening)).ToImmutableArray() is { IsEmpty: false } steps
            && steps.All(call => !(ignoresExceptions ? paths.Exits(call, step => Ends(paths, call, step)) : paths.Escapes(call, step => Ends(paths, call, step))));

        bool Ends(DataFlow flow, IInvocationOperation acquisition, IOperation step)
            => Calls(flow, step, closing) && (receiver is null || (receiver is (var acquire, var release)
                && step is IInvocationOperation releaseCall && Argument(acquisition, acquire) is { } first && Argument(releaseCall, release) is { } last
                && IsSameReceiver(flow, first, last)));

        return implementation.DeclaringSyntaxReferences.Select(declaration => host.Operation(declaration.GetSyntax(token), token)).OfType<IOperation>()
            .ToImmutableArray() is { IsEmpty: false } bodies && bodies.All(Paired);
    }

    // --- [DRAWING]

    internal bool IsDrawCall(IOperation operation, ISymbol container, DataFlow flow, ImmutableArray<ISymbol> callbacks)
        => container is IMethodSymbol { IsOverride: true } method && OverriddenMembersAndSelf(method).Any(member => IsOneOf(member, callbacks))
        && operation is IInvocationOperation { Instance: { } pipeline } && CallGraph.EnclosingFunction(operation) is null
        && flow.ReachingDefinitions(pipeline) is [IPropertyReferenceOperation { Instance: { } receiver } property]
        && IsOneOf(property.Property, DrawPipeline) && flow.ReachingDefinitions(receiver) is [IParameterReferenceOperation argument]
        && IsSame(argument.Parameter.ContainingSymbol, method);
}
