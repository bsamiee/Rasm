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
    public sealed record ClipTesting(bool Enabled) : DrawState;
    public sealed record Clipped(Seq<Plane> Planes) : DrawState;
    public sealed record Lighting(bool Enabled) : DrawState;
    public sealed record Scoped(Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>> Scope) : DrawState;
    public sealed record Projection(ViewportInfo View) : DrawState;
    public sealed record Lights(Seq<Light> Values) : DrawState;
    public sealed record DepthCleared(bool InPlace = false) : DrawState;
    public sealed record BackBuffer : DrawState;
    public sealed record ColorLocked : DrawState;
    public sealed record Attributes(Seq<Step<DisplayPipelineAttributes>> Steps) : DrawState;
    public sealed record Nested(DrawFrameStages Stages, Option<Guid> Mode = default) : DrawState {
        public int Level { get; init; } = 1;
        public bool Active { get; init; }
    }
    public sealed record Captured(ViewportInfo Destination) : DrawState;

    // --- [FRAMES]

    private sealed record FrameState {
        private const rhino_frame_push_flags DepthFlags = rhino_frame_push_flags.clears_depth | rhino_frame_push_flags.clears_depth_in_place;

        public Option<ViewportInfo> View { get; init; }
        public Option<Seq<Light>> Lights { get; init; }
        public Option<bool> Lighting { get; init; }
        public Option<bool> Clipping { get; init; }
        public Seq<Step<DisplayPipelineAttributes>> Steps { get; init; }
        public rhino_frame_push_flags Flags { get; init; }

        public FrameState Then(FrameState inner)
            => new() {
                View = inner.View | View,
                Lights = inner.Lights | Lights,
                Lighting = inner.Lights.IsSome ? inner.Lighting : inner.Lighting | Lighting,
                Clipping = inner.Clipping | Clipping,
                Steps = (Steps + inner.Steps).Strict(),
                Flags = ((Flags | inner.Flags) & ~DepthFlags) | ((Flags & DepthFlags) is not rhino_frame_push_flags.none ? Flags & DepthFlags : inner.Flags & DepthFlags),
            };

        public bool Inherited => Clipping.IsNone && Lighting.IfNone(noneValue: true) && Lights.IsNone && Flags is rhino_frame_push_flags.none && View.IsNone;

        public unsafe Fin<Unit> Pushed(DisplayPipeline pipeline, Func<DisplayPipeline, Fin<Unit>> body) {
            Option<Seq<Light>> active = Lighting.IfNone(noneValue: true) ? Lights : Some(Seq<Light>());
            using SimpleArrayGeometryPointer? lights = active.Map(static held => new SimpleArrayGeometryPointer(held)).ValueUnsafe();
            return Native.Sent(Clipping, clipping => Framed(pipeline, this, new() {
                kind = rhino_frame_scope_kind.projection,
                data = new() {
                    projection = new() {
                        projection = (void*)View.Map(Interop.NativeNonConstPointer).IfNone(nint.Zero),
                        lights = (void*)(lights?.ConstPointer() ?? nint.Zero),
                        clipping = clipping,
                        flags = Flags,
                    },
                },
            }, inner => Steps.IsEmpty
                ? body(inner)
                : EditStage.InPlace<DisplayPipelineAttributes>().Apply(inner.DisplayPipelineAttributes, Steps).RunSafe().Bind(_ => body(inner))));
        }
    }

    private unsafe Either<FrameState, Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>>> Lowered
        => this switch {
            Testing { Enabled: var enabled } => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting()),
            Writing { Enabled: var enabled } => Pushed(pipeline => pipeline.PushDepthWriting(enabled), static pipeline => pipeline.PopDepthWriting()),
            Culling { Mode: var mode } => Pushed(pipeline => pipeline.PushCullFaceMode(mode), static pipeline => pipeline.PopCullFaceMode()),
            Model { Motion: var motion } => Pushed(pipeline => pipeline.PushModelTransform(pipeline.ModelTransform * motion), static pipeline => pipeline.PopModelTransform()),
            Screen => Pushed(static pipeline => Try.lift(pipeline.Flush).Run().Bind(_ => Try.lift(pipeline.Push2dProjection).Run()),
                static (pipeline, _) => (Try.lift(pipeline.Flush).Run(), Try.lift(pipeline.PopProjection).Run()).Apply(static (_, _) => unit).As()),
            Depth { Mode: var mode } => Replaced(static pipeline => pipeline.DepthMode, static (pipeline, held) => pipeline.DepthMode = held, mode),
            Bias { Mode: var mode } => Replaced(static pipeline => pipeline.ZBiasMode, static (pipeline, held) => pipeline.ZBiasMode = held, mode),
            ClipTesting { Enabled: var enabled } => new FrameState { Clipping = Some(enabled) },
            Clipped clipped => Pushed(pipeline => Clip(pipeline, clipped.Planes), Remove),
            Lighting lighting => new FrameState { Lighting = lighting.Enabled },
            Scoped scoped => Applied(scoped.Scope),
            Projection { View: var view } => new FrameState { View = view },
            Lights { Values: var lights } => new FrameState { Lights = lights },
            DepthCleared { InPlace: true } => new FrameState { Flags = rhino_frame_push_flags.clears_depth_in_place },
            DepthCleared => new FrameState { Flags = rhino_frame_push_flags.clears_depth },
            BackBuffer => new FrameState { Flags = rhino_frame_push_flags.saves_back_buffer },
            ColorLocked => new FrameState { Flags = rhino_frame_push_flags.disables_color_write },
            Attributes { Steps: var steps } => new FrameState { Steps = steps, Flags = rhino_frame_push_flags.saves_attributes },
            Nested nested => Applied((pipeline, body) => Native.Sent(nested.Mode, mode => Framed(pipeline, nested, new() {
                kind = rhino_frame_scope_kind.nested,
                data = new() {
                    nested = new() {
                        mode = mode,
                        channels = (uint)nested.Stages,
                        level = nested.Level,
                        active = nested.Active,
                    },
                },
            }, body))),
            Captured { Destination: var destination } => Applied((pipeline, body) => Framed(pipeline, destination, new() {
                kind = rhino_frame_scope_kind.captured,
                data = new() { captured = (void*)Interop.NativeNonConstPointer(destination) },
            }, body)),
        };

    // --- [DRAWING]

    public static Action<DisplayPipeline> Around(Seq<DrawState> states, Action<DisplayPipeline> draw) {
        Func<DisplayPipeline, Fin<Unit>> composed = Within(states, pipeline => Try.lift(() => draw(pipeline)).Run());
        return pipeline => _ = Try.lift(() => composed(pipeline)).Run().IfFail(static error => Session.Failed(error, nameof(Around)));
    }

    internal static Func<DisplayPipeline, Fin<Unit>> Within(Seq<DrawState> states, Func<DisplayPipeline, Fin<Unit>> draw)
        => Composed(states.FoldBack(
            (Frame: Option<FrameState>.None, Body: draw),
            static (next, state) => state.Lowered.Match(
                Left: frame => frame.Flags.HasFlag(rhino_frame_push_flags.clears_depth_in_place)
                    && next.Frame.Exists(static inner => inner.Flags.HasFlag(rhino_frame_push_flags.clears_depth))
                    ? (Some(frame), Composed(next))
                    : (Some(next.Frame.Match(Some: frame.Then, None: () => frame)), next.Body),
                Right: around => (Option<FrameState>.None, around(Composed(next))))));

    private static Func<DisplayPipeline, Fin<Unit>> Composed((Option<FrameState> Frame, Func<DisplayPipeline, Fin<Unit>> Body) plan)
        => plan.Frame.Filter(static frame => !frame.Inherited).Match(Some: state => pipeline => state.Pushed(pipeline, plan.Body), None: () => plan.Body);

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Applied(Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>> scope)
        => body => pipeline => Try.lift(() => scope(pipeline, body)).Run();

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Pushed<T>(Func<DisplayPipeline, Fin<T>> push, Func<DisplayPipeline, T, Fin<Unit>> pop)
        => body => pipeline => push(pipeline).Bind(held => Popped(pipeline, body, () => pop(pipeline, held)));

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop)
        => Pushed(pipeline => Try.lift(() => push(pipeline)).Run(), (pipeline, _) => Try.lift(() => pop(pipeline)).Run());

    private static Func<Func<DisplayPipeline, Fin<Unit>>, Func<DisplayPipeline, Fin<Unit>>> Replaced<T>(Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value)
        => Pushed(pipeline => Try.lift(() => read(pipeline)).Run().Bind(prior => Try.lift(() => write(pipeline, value)).Run().Map(_ => prior)),
            (pipeline, prior) => Try.lift(() => write(pipeline, prior)).Run());

    private static Fin<Seq<int>> Clip(DisplayPipeline pipeline, Seq<Plane> planes)
        => planes.Traverse(static plane => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)).As().Bind(_ => {
            Seq<Fin<int>> added = planes.Map(plane => Try.lift(() => pipeline.AddClippingPlane(plane.Origin, plane.Normal)).Run()
                .Bind(index => Conversions.Present(index).ToFin(Fault.Of(RhinoReason.Declined, plane)))).Strict();
            return added.Traverse(identity).As().BindFail(error =>
                Remove(pipeline, added.Choose(static result => result.ToOption())).MapFail(failed => Error.Many(Seq(error, failed)))
                    .Bind(_ => Fin.Fail<Seq<int>>(error)));
        });

    private static Fin<Unit> Remove(DisplayPipeline pipeline, Seq<int> indices)
        => toSeq(indices.Reverse()).Traverse(index => Try.lift(() => pipeline.RemoveClippingPlane(index)).Run()).As().Map(static _ => unit);

    private static Fin<Unit> Popped(DisplayPipeline pipeline, Func<DisplayPipeline, Fin<Unit>> body, Func<Fin<Unit>> pop)
        => (Try.lift(() => body(pipeline)).Run(), Try.lift(pop).Run()).Apply(static (_, _) => unit).As();

    // --- [NATIVE]

    private static unsafe Fin<Unit> Framed(DisplayPipeline pipeline, object subject, rhino_frame_scope scope, Func<DisplayPipeline, Fin<Unit>> body)
        => Native.Available
            ? Try.lift(pipeline.Flush).Run()
                .Bind(_ => Native.Value<nint>(subject, prior => {
                    rhino_frame_scope pushed = scope;
                    return HostNative.rhino_frame_push((void*)Interop.NativeNonConstPointer(pipeline), &pushed, (rhino_prior_frame**)prior);
                }, pipeline, subject))
                .Bind(prior => Popped(pipeline, body, () => (
                    Try.lift(pipeline.Flush).Run(),
                    prior == nint.Zero ? Fin.Succ(unit) : Native.Value<Unit>(subject,
                        _ => HostNative.rhino_frame_pop((void*)Interop.NativeNonConstPointer(pipeline), (rhino_prior_frame*)prior), pipeline))
                    .Apply(static (_, _) => unit).As()))
            : Fault.Of(RhinoReason.Unavailable, subject);
}
