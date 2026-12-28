using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DepthClearing {
    None = (int)rhino_frame_push_flags.none,
    Restored = (int)rhino_frame_push_flags.clears_depth,
    InPlace = (int)rhino_frame_push_flags.clears_depth_in_place,
}

public sealed record DrawState {
    public Option<ViewportInfo> Projection { get; init; }
    public Option<Seq<Light>> Lights { get; init; }
    public Option<bool> ClipTesting { get; init; }
    public Option<(Atom<ViewLine> Line, bool Opposite)> Side { get; init; }
    public DepthClearing DepthClearing { get; init; }
    public bool BackBuffer { get; init; }
    public bool ColorLocked { get; init; }
    public Seq<Step<DisplayPipelineAttributes>> Attributes { get; init; }
    public bool Projection2d { get; init; }
    public Seq<Plane> ClippingPlanes { get; init; }
    public Option<Transform> ModelTransform { get; init; }
    public Option<bool> DepthTesting { get; init; }
    public Option<bool> DepthWriting { get; init; }
    public Option<CullFaceMode> CullFaceMode { get; init; }
    public Option<DepthMode> DepthMode { get; init; }
    public Option<ZBiasMode> ZBiasMode { get; init; }
    public Option<Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>>> Scope { get; init; }

    private rhino_frame_push_flags Flags
        => (rhino_frame_push_flags)DepthClearing
            | (BackBuffer ? rhino_frame_push_flags.saves_back_buffer : rhino_frame_push_flags.none)
            | (ColorLocked ? rhino_frame_push_flags.disables_color_write : rhino_frame_push_flags.none)
            | (Attributes.IsEmpty ? rhino_frame_push_flags.none : rhino_frame_push_flags.saves_attributes);

    private Seq<Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>>> Pushes => Seq(
        Conversions.Present(Projection.IsSome || Lights.IsSome || ClipTesting.IsSome || Side.IsSome || Flags is not rhino_frame_push_flags.none, Pushed<nint>(PushFrame, PopFrame)),
        Conversions.Present(!Attributes.IsEmpty, Pushed(
            pipeline => EditStage.InPlace<DisplayPipelineAttributes>().Apply(pipeline.DisplayPipelineAttributes, Attributes).Map(unit).RunSafe(), static (_, _) => unit)),
        Conversions.Present(Projection2d, Pushed(static pipeline => Try.lift(pipeline.Flush).Run().Bind(_ => Try.lift(pipeline.Push2dProjection).Run()),
            static (pipeline, _) => (Try.lift(pipeline.Flush).Run(), Try.lift(pipeline.PopProjection).Run()).Apply(static (_, _) => unit).As())),
        Conversions.Present(!ClippingPlanes.IsEmpty, Pushed(pipeline => Clip(pipeline, ClippingPlanes), Unclip)),
        ModelTransform.Map(motion => Pushed(pipeline => pipeline.PushModelTransform(pipeline.ModelTransform * motion), static pipeline => pipeline.PopModelTransform())),
        DepthTesting.Map(enabled => Pushed(pipeline => pipeline.PushDepthTesting(enabled), static pipeline => pipeline.PopDepthTesting())),
        DepthWriting.Map(enabled => Pushed(pipeline => pipeline.PushDepthWriting(enabled), static pipeline => pipeline.PopDepthWriting())),
        CullFaceMode.Map(mode => Pushed(pipeline => pipeline.PushCullFaceMode(mode), static pipeline => pipeline.PopCullFaceMode())),
        DepthMode.Map(mode => Replaced(static pipeline => pipeline.DepthMode, static (pipeline, held) => pipeline.DepthMode = held, mode)),
        ZBiasMode.Map(mode => Replaced(static pipeline => pipeline.ZBiasMode, static (pipeline, held) => pipeline.ZBiasMode = held, mode)),
        Scope).Somes();

    // --- [DRAWING]

    public Func<DisplayPipeline, Fin<Unit>> Around(Func<DisplayPipeline, Fin<Unit>> draw)
        => Pushes.FoldBack(draw, static (body, push) => pipeline => Try.lift(() => push(pipeline, body)).Run());

    // --- [SCOPES]

    private static Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>> Pushed<T>(
        Func<DisplayPipeline, Fin<T>> push, Func<DisplayPipeline, T, Fin<Unit>> pop)
        => (pipeline, body) => push(pipeline).Bind(held =>
            (Try.lift(() => body(pipeline)).Run(), Try.lift(() => pop(pipeline, held)).Run()).Apply(static (_, _) => unit).As());

    private static Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>> Pushed(Action<DisplayPipeline> push, Action<DisplayPipeline> pop)
        => Pushed(pipeline => Try.lift(() => push(pipeline)).Run(), (pipeline, _) => Try.lift(() => pop(pipeline)).Run());

    private static Func<DisplayPipeline, Func<DisplayPipeline, Fin<Unit>>, Fin<Unit>> Replaced<T>(
        Func<DisplayPipeline, T> read, Action<DisplayPipeline, T> write, T value)
        => Pushed(pipeline => Try.lift(() => read(pipeline)).Run().Bind(prior => Try.lift(() => write(pipeline, value)).Run().Map(_ => prior)),
            (pipeline, prior) => Try.lift(() => write(pipeline, prior)).Run());

    private static Fin<Seq<int>> Clip(DisplayPipeline pipeline, Seq<Plane> planes)
        => planes.Traverse(static plane => Fault.Unless(plane.IsValid, RhinoReason.Invalid, plane)).As().Bind(_ => {
            Seq<Fin<int>> added = planes.Map(plane => Try.lift(() => pipeline.AddClippingPlane(plane.Origin, plane.Normal)).Run()
                .Bind(index => Conversions.Present(index).ToFin(Fault.Of(RhinoReason.Declined, plane)))).Strict();
            return added.Traverse(identity).As().BindFail(error =>
                Unclip(pipeline, added.Choose(static result => result.ToOption())).MapFail(failed => Error.Many(Seq(error, failed)))
                    .Bind(_ => Fin.Fail<Seq<int>>(error)));
        });

    private static Fin<Unit> Unclip(DisplayPipeline pipeline, Seq<int> indices)
        => toSeq(indices.Reverse()).Traverse(index => Try.lift(() => pipeline.RemoveClippingPlane(index)).Run()).As().Map(static _ => unit);

    private unsafe Fin<nint> PushFrame(DisplayPipeline pipeline) {
        nint[] replacement = Lights.Map(Pointers).IfNone([]);
        return Native.Available
            ? Try.lift(pipeline.Flush).Run().Bind(_ => Native.Sent(ClipTesting, clipping => Native.Sent(Side.Map(static held => held.Line.Value.Beside(held.Opposite)), side => Native.Value<nint>(this, prior => {
                fixed (nint* lights = replacement) {
                    rhino_frame_projection change = new() {
                        projection = (ON_Viewport*)Projection.Map(Interop.NativeNonConstPointer).IfNone(nint.Zero),
                        lights = (ON_Light**)lights,
                        light_count = (nuint)Lights.Map(static held => held.Count).IfNone(0),
                        clipping = clipping,
                        side = side,
                        flags = Flags,
                    };
                    return HostNative.rhino_frame_push((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &change, (rhino_prior_frame**)prior);
                }
            }, pipeline, this))))
            : Fault.Of(RhinoReason.Unavailable, this);
    }

    internal static nint[] Pointers(Seq<Light> lights) => [.. lights.Map(Interop.NativeGeometryConstPointer), nint.Zero];

    private static unsafe Fin<Unit> PopFrame(DisplayPipeline pipeline, nint prior)
        => (Try.lift(pipeline.Flush).Run(),
            Native.Value<Unit>(pipeline, _ => HostNative.rhino_frame_pop((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), (rhino_prior_frame*)prior), pipeline))
            .Apply(static (_, _) => unit).As();
}
