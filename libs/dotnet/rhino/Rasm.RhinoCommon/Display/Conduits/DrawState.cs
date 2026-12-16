using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public closed record DrawState {
    public sealed record Testing(bool Enabled) : DrawState;
    public sealed record Writing(bool Enabled) : DrawState;
    public sealed record Culling(CullFaceMode Mode) : DrawState;
    public sealed record Model(Transform Motion) : DrawState;
    public sealed record Screen : DrawState;
    public sealed record Depth(DepthMode Mode) : DrawState;
    public sealed record Bias(ZBiasMode Mode) : DrawState;
    public sealed record Clipped(Seq<Plane> Planes) : DrawState;
    public sealed record Lighting(bool Enabled) : DrawState;
    public sealed record Scoped(Action<DisplayPipeline, Action<DisplayPipeline>> Scope) : DrawState;
    public sealed record Projection(ViewportInfo View) : DrawState;
    public sealed record Lights(Seq<Light> Values) : DrawState;
    public sealed record DepthCleared(bool InPlace = false) : DrawState;
    public sealed record BackBuffer : DrawState;
    public sealed record ColorLocked : DrawState;
    public sealed record Attributes(Seq<Step<DisplayPipelineAttributes>> Steps) : DrawState;
    public sealed record Nested(DrawFrameStages Stages, Option<DisplayPipelineAttributes> Display = default) : DrawState {
        public int Level { get; init; } = 1;
        public bool Active { get; init; }
    }
    public sealed record Captured(ViewportInfo Destination) : DrawState;

    // --- [FRAMES]

    private sealed record FrameState {
        private const rasm_rhino_frame_push_flags DepthFlags = rasm_rhino_frame_push_flags.clears_depth | rasm_rhino_frame_push_flags.clears_depth_in_place;

        public Option<ViewportInfo> View { get; init; }
        public Option<Seq<Light>> Lights { get; init; }
        public Seq<Step<DisplayPipelineAttributes>> Steps { get; init; }
        public rasm_rhino_frame_push_flags Flags { get; init; }

        public FrameState Then(FrameState inner)
            => new() {
                View = inner.View | View,
                Lights = inner.Lights | Lights,
                Steps = (Steps + inner.Steps).Strict(),
                Flags = ((Flags | inner.Flags) & ~DepthFlags) | ((Flags & DepthFlags) is not rasm_rhino_frame_push_flags.none ? Flags & DepthFlags : inner.Flags & DepthFlags),
            };

        public unsafe Fin<Unit> Pushed(DisplayPipeline pipeline, Func<DisplayPipeline, Fin<Unit>> body) {
            using SimpleArrayGeometryPointer? lights = Lights.Map(static held => new SimpleArrayGeometryPointer(held)).ValueUnsafe();
            return Framed(pipeline, this, new() {
                kind = rasm_rhino_frame_scope_kind.projection,
                data = new() {
                    projection = new() {
                        projection = (void*)View.Map(Interop.NativeNonConstPointer).IfNone(nint.Zero),
                        lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                        flags = Flags,
                    },
                },
            }, inner => Steps.IsEmpty
                ? body(inner)
                : EditStage.InPlace<DisplayPipelineAttributes>().Apply(inner.DisplayPipelineAttributes, Steps).RunSafe().Bind(_ => body(inner)));
        }
    }

    private unsafe Either<FrameState, Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>>> Lowered
        => this switch {
            Testing { Enabled: var enabled } => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting()),
            Writing { Enabled: var enabled } => Pushed(pipeline => pipeline.PushDepthWriting(enabled), static pipeline => pipeline.PopDepthWriting()),
            Culling { Mode: var mode } => Pushed(pipeline => pipeline.PushCullFaceMode(mode), static pipeline => pipeline.PopCullFaceMode()),
            Model { Motion: var motion } => Pushed(pipeline => pipeline.PushModelTransform(motion), static pipeline => pipeline.PopModelTransform()),
            Screen => Pushed(static pipeline => pipeline.Push2dProjection(), static pipeline => pipeline.PopProjection()),
            Depth { Mode: var mode } => Replaced(static pipeline => pipeline.DepthMode, static (pipeline, held) => pipeline.DepthMode = held, mode),
            Bias { Mode: var mode } => Replaced(static pipeline => pipeline.ZBiasMode, static (pipeline, held) => pipeline.ZBiasMode = held, mode),
            Clipped { Planes: var planes } => Pushed(pipeline => Clip(pipeline, planes), static (pipeline, indices) => indices.Iter(index => pipeline.RemoveClippingPlane(index))),
            Lighting { Enabled: true } => Right(identity<Func<DisplayPipeline, Fin<Unit>>>),
            Lighting => new FrameState { Lights = Seq<Light>() },
            Scoped { Scope: var around } => Right(Func<DisplayPipeline, Fin<Unit>> (Func<DisplayPipeline, Fin<Unit>> body) => pipeline => Try.lift(fun(() => around(pipeline, inner => _ = body(inner).IfFail(error => Session.Failed(error, nameof(Scoped)))))).Run()),
            Projection { View: var view } => new FrameState { View = view },
            Lights { Values: var lights } => new FrameState { Lights = lights },
            DepthCleared { InPlace: true } => new FrameState { Flags = rasm_rhino_frame_push_flags.clears_depth_in_place },
            DepthCleared => new FrameState { Flags = rasm_rhino_frame_push_flags.clears_depth },
            BackBuffer => new FrameState { Flags = rasm_rhino_frame_push_flags.saves_back_buffer },
            ColorLocked => new FrameState { Flags = rasm_rhino_frame_push_flags.disables_color_write },
            Attributes { Steps: var steps } => new FrameState { Steps = steps, Flags = rasm_rhino_frame_push_flags.saves_attributes },
            Nested nested => Right(Func<DisplayPipeline, Fin<Unit>> (Func<DisplayPipeline, Fin<Unit>> body) => pipeline => Framed(pipeline, nested, new() {
                kind = rasm_rhino_frame_scope_kind.nested,
                data = new() {
                    nested = new() {
                        attributes = (void*)nested.Display.Map(AttributesPointer).IfNone(nint.Zero),
                        channels = (uint)nested.Stages,
                        level = nested.Level,
                        active = nested.Active,
                    },
                },
            }, body)),
            Captured { Destination: var destination } => Right(Func<DisplayPipeline, Fin<Unit>> (Func<DisplayPipeline, Fin<Unit>> body) => pipeline => Framed(pipeline, destination, new() {
                kind = rasm_rhino_frame_scope_kind.captured,
                data = new() { captured = (void*)Interop.NativeNonConstPointer(destination) },
            }, body)),
        };

    // --- [DRAWING]

    public static Action<DisplayPipeline> Around(Seq<DrawState> states, Action<DisplayPipeline> draw)
        => pipeline => _ = Within(states, pipeline, inner => Try.lift(fun(() => draw(inner))).Run()).IfFail(static error => Session.Failed(error, nameof(Around)));

    internal static Fin<Unit> Within(Seq<DrawState> states, DisplayPipeline pipeline, Func<DisplayPipeline, Fin<Unit>> draw)
        => Composed(states.FoldBack(
            (Frame: Option<FrameState>.None, Body: draw),
            static (next, state) => state.Lowered.Match(
                Left: frame => frame.Flags.HasFlag(rasm_rhino_frame_push_flags.clears_depth_in_place)
                    && next.Frame.Exists(static inner => inner.Flags.HasFlag(rasm_rhino_frame_push_flags.clears_depth))
                    ? (Some(frame), Composed(next))
                    : (Some(next.Frame.Match(Some: frame.Then, None: () => frame)), next.Body),
                Right: around => (Option<FrameState>.None, around(Composed(next))))))(pipeline);

    private static Func<DisplayPipeline, Fin<Unit>> Composed((Option<FrameState> Frame, Func<DisplayPipeline, Fin<Unit>> Body) plan)
        => plan.Frame.Match(Some: state => pipeline => state.Pushed(pipeline, plan.Body), None: () => plan.Body);

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Pushed<T>(Func<DisplayPipeline, Fin<T>> push, Action<DisplayPipeline, T> pop)
        => body => pipeline => push(pipeline).Bind(held => Popped(pipeline, body, () => Try.lift(fun(() => pop(pipeline, held))).Run()));

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop)
        => Pushed(pipeline => Try.lift(fun(() => push(pipeline))).Run(), (pipeline, _) => pop(pipeline));

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Replaced<T>(Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value)
        => Pushed(pipeline => Try.lift(() => read(pipeline)).Run().Bind(prior => Try.lift(fun(() => write(pipeline, value))).Run().Map(_ => prior)), write);

    private static Fin<Seq<int>> Clip(DisplayPipeline pipeline, Seq<Plane> planes)
        => from valid in planes.Traverse(static plane => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane).Map(_ => plane)).As()
           from added in Try.lift(() => valid.Map(plane => (Plane: plane, Index: pipeline.AddClippingPlane(plane.Origin, plane.Normal))).Strict()).Run()
           from accepted in added.Traverse(static row => Fault.Unless(row.Index >= 0, RhinoReason.Declined, row.Plane)).As()
               .BindFail(error => Try.lift(fun(() => added.Filter(static row => row.Index >= 0).Iter(row => pipeline.RemoveClippingPlane(row.Index)))).Run().Bind(_ => Fin.Fail<Seq<Unit>>(error)))
           select added.Map(static row => row.Index).Strict();

    private static Fin<Unit> Popped(DisplayPipeline pipeline, Func<DisplayPipeline, Fin<Unit>> body, Func<Fin<Unit>> pop) {
        try {
            return body(pipeline);
        } finally {
            _ = pop().IfFail(static error => Session.Failed(error, nameof(Around)));
        }
    }

    // --- [NATIVE]

    private static unsafe Fin<Unit> Framed(DisplayPipeline pipeline, object subject, rasm_rhino_frame_scope scope, Func<DisplayPipeline, Fin<Unit>> body)
        => Native.Available
            ? Try.lift(fun(pipeline.Flush)).Run()
                .Bind(_ => Native.Value<nint>(subject, prior => {
                    rasm_rhino_frame_scope pushed = scope;
                    return HostNative.rasm_rhino_frame_push((void*)Interop.NativeNonConstPointer(pipeline), &pushed, (rasm_rhino_prior_frame**)prior);
                }, pipeline, subject))
                .Bind(prior => Popped(
                    pipeline,
                    inner => body(inner).Bind(drawn => Try.lift(fun(inner.Flush)).Run().Map(_ => drawn)),
                    () => Native.Value<Unit>(subject, _ => HostNative.rasm_rhino_frame_pop((void*)Interop.NativeNonConstPointer(pipeline), (rasm_rhino_prior_frame*)prior), pipeline)))
            : Fault.Of(RhinoReason.Unavailable, subject);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    internal static extern nint AttributesPointer(DisplayPipelineAttributes attributes);
}
