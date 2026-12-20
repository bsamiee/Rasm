using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.FlowAnalysis;
using Microsoft.CodeAnalysis.Operations;

namespace Taraz.Rhino.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ClosingPairs(CompilationStart host, RhinoCommonSymbols sdk) {
    private ImmutableArray<ISymbol> DrawPipeline { get; } = host.Members("P:Rhino.Display.DrawEventArgs.Display");

    internal ImmutableArray<ISymbol> BeforeDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PreDrawObjects");

    internal ImmutableArray<ISymbol> AfterDraw { get; } = host.Members("O:Rhino.Display.DisplayConduit.PostDrawObjects");

    internal ImmutableDictionary<ISymbol, ISymbol> ClosingMembers { get; } = (
        from open in host.Members(
            "O:Rhino.Display.DisplayPipeline.PushModelTransform", "O:Rhino.Display.DisplayPipeline.PushDepthTesting", "O:Rhino.Display.DisplayPipeline.PushDepthWriting",
            "O:Rhino.Display.DisplayPipeline.PushClipTesting", "O:Rhino.Display.DisplayPipeline.PushCullFaceMode", "O:Rhino.Display.DisplayPipeline.Push2dProjection",
            "O:Rhino.Runtime.ViewCaptureWriter.PushClipPath", "O:Rhino.FileIO.TextLog.PushIndent", "O:Rhino.Render.RenderContent.BeginChange",
            "O:Rhino.Render.RenderContent.BeginCreateDynamicFields",
            "O:Rhino.Render.PostEffects.PostEffect.BeginChange", "O:Rhino.Render.RenderMaterialTable.BeginChange", "O:Rhino.Render.RenderEnvironmentTable.BeginChange",
            "O:Rhino.Render.RenderTextureTable.BeginChange", "O:Rhino.RhinoDoc.BeginUndoRecord", "O:Rhino.FileIO.BinaryArchiveWriter.BeginWrite3dmChunk",
            "O:Rhino.FileIO.BinaryArchiveReader.BeginRead3dmChunk", "P:Rhino.DocObjects.Tables.ViewTable.RedrawEnabled", "P:Rhino.RhinoDoc.UndoRecordingEnabled",
            "O:Rhino.Display.RhinoView.BeginDynamicViewChange", "P:Grasshopper2.Doc.SolutionServer.EnableSolutions")
        let name = open.Name switch {
            "Push2dProjection" => "PopProjection",
            ['P', 'u', 's', 'h', .. var suffix] => $"Pop{suffix}",
            ['B', 'e', 'g', 'i', 'n', .. var suffix] => $"End{suffix}",
            _ => open.Name,
        }
        from close in open.ContainingType.GetMembers(name)
        where close.Kind == open.Kind
        select (Open: open, Close: close)).ToImmutableDictionary(static pair => pair.Open, static pair => pair.Close, DeclarationComparer.s_shared);

    private ImmutableArray<ISymbol> Streams { get; } = host.Members("T:Rhino.FileIO.TextLog", "T:Rhino.FileIO.BinaryArchiveWriter", "T:Rhino.FileIO.BinaryArchiveReader");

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

    internal ISymbol? Close(ISymbol? open) => open is not null && ClosingMembers.TryGetValue(open, out ISymbol? close) ? close : null;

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
            : IsOneOf(close.ContainingType, Streams) ? flow.Exits(open, IsClosed, IsNested) : flow.Escapes(open, IsClosed, IsNested);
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
                    && RunsInOrder(callee, opening.Ordinal, closing.Ordinal, IsOneOf(close.ContainingType, Streams), token)))));

        bool IsClose(IOperation step)
            => IsSame(TargetSymbol(step), close) && (IsSameReceiver(flow, CallGraph.Instance(open), CallGraph.Instance(step))
                || CallGraph.Instance(step)?.DescendantsAndSelf().Any(static part => Variable(part) is IParameterSymbol {
                    ContainingSymbol: IMethodSymbol { MethodKind: MethodKind.AnonymousFunction },
                }) is true);
    }

    private bool RunsInOrder(IMethodSymbol method, int opening, int closing, bool ignoresExceptions, CancellationToken token) {
        IMethodSymbol implementation = (method.PartialImplementationPart ?? method).OriginalDefinition;
        bool IsClosing(IOperation step) => IsSame(Variable(step), implementation.Parameters[closing]);

        bool IsSettled(IOperation step) => IsClosing(step) || (step is IAnonymousFunctionOperation function && function.Body.Descendants().Any(IsClosing));

        bool Paired(IOperation code) {
            ImmutableArray<IOperation> steps = [.. code.Descendants(static child => child is not (IAnonymousFunctionOperation or ILocalFunctionOperation))];
            DataFlow? flow = null;
            bool Unbalanced(IInvocationOperation call)
                => code is IMethodBodyOperation { Parent: null } body && (flow ??= host.Flow(body, ControlFlowGraph.Create(body, token), token)) is var paths
                && (ignoresExceptions ? paths.Exits(call, IsSettled) : paths.Escapes(call, IsSettled));

            return steps.Any(IsSettled) && !steps.OfType<IInvocationOperation>().Any(call
                => call.Instance is { } called && IsSame(Variable(called), implementation.Parameters[opening]) && Unbalanced(call));
        }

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
