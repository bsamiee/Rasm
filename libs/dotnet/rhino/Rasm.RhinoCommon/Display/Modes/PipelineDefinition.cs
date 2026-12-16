using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<uint>]
public sealed partial class PipelineStage {
    public static readonly PipelineStage FrameBuffer = new((uint)rhino_pipeline_stage_flags.frame_buffer);
    public static readonly PipelineStage BoundingBox = new((uint)rhino_pipeline_stage_flags.bounding_box);
    public static readonly PipelineStage ClippingPlanes = new((uint)rhino_pipeline_stage_flags.clipping_planes);
    public static readonly PipelineStage Frustum = new((uint)rhino_pipeline_stage_flags.frustum);
    public static readonly PipelineStage Lighting = new((uint)rhino_pipeline_stage_flags.lighting);
    public static readonly PipelineStage Background = new((uint)rhino_pipeline_stage_flags.background);
    public static readonly PipelineStage Middleground = new((uint)rhino_pipeline_stage_flags.middleground);
    public static readonly PipelineStage Foreground = new((uint)rhino_pipeline_stage_flags.foreground);
    public static readonly PipelineStage Overlays = new((uint)rhino_pipeline_stage_flags.overlays);
    public static readonly PipelineStage PostProcess = new((uint)rhino_pipeline_stage_flags.post_process);
    public static readonly PipelineStage Show = new((uint)rhino_pipeline_stage_flags.show);
}

public enum StageAction {
    Observe,
    Replace,
}

public readonly ref struct StageContext {
    internal unsafe StageContext(nint pipeline, PipelineStage stage, nint bounds) {
        Pipeline = PipelineDefinition.Wrapped(pipeline);
        Stage = stage;
        Bounds = bounds == 0 ? None : Some(*(BoundingBox*)bounds);
    }

    public DisplayPipeline Pipeline { get; }
    public PipelineStage Stage { get; }
    public Option<BoundingBox> Bounds { get; }
}

public sealed record PipelineDefinition(Guid Id, string Name) {
    public HashMap<PipelineStage, (StageAction Action, Func<StageContext, Fin<Option<BoundingBox>>> Run)> Stages { get; init; }
    public bool Wireframe { get; init; } = true;
    public bool Shaded { get; init; } = true;

    // --- [REGISTRATION]

    public unsafe IO<Unit> Register()
        => Native.Register(this, this, (session, context, handle) => Native.Sent(Name, name => {
            (rhino_pipeline_stage_flags observed, rhino_pipeline_stage_flags replaced) = toSeq(Stages.Keys).Fold(
                (Observed: rhino_pipeline_stage_flags.none, Replaced: rhino_pipeline_stage_flags.none),
                (flags, stage) => Stages[stage].Action switch {
                    StageAction.Observe => (flags.Observed | (rhino_pipeline_stage_flags)stage.Key, flags.Replaced),
                    StageAction.Replace => (flags.Observed, flags.Replaced | (rhino_pipeline_stage_flags)stage.Key),
                });
            rhino_pipeline pipeline = new() {
                id = Id,
                name = name,
                replaced = replaced,
                observed = observed,
                wireframe = Wireframe,
                shaded = Shaded,
            };
            return HostNative.rhino_pipeline_register(session, &pipeline, new() { on = &On, released = &Native.Released, context = context }, handle);
        })).Map(unit);

    // --- [STAGES]

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status On(void* context, rhino_pipeline_stage* stage) {
        (nint pipeline, nint bounds, uint bit) = ((nint)stage->pipeline, (nint)stage->bounds, (uint)stage->stage);
        return Native.Dispatch<PipelineDefinition>(context, definition =>
            PipelineStage.TryGet(bit, out PipelineStage? found)
                ? definition.Stages.Find(found).ToFin(Fault.Of(RhinoReason.Missing, (definition.Id, Stage: found)))
                    .Bind(entry => entry.Run(new StageContext(pipeline, found, bounds)))
                    .Bind(answer => answer.Match(
                        Some: box => Fault.Unless(bounds != 0, RhinoReason.Unsupported, found)
                            .Bind(_ => Fault.Unless(box.IsValid, RhinoReason.Invalid, box))
                            .Map(_ => {
                                *(BoundingBox*)bounds = box;
                                return rhino_status.done;
                            }),
                        None: static () => rhino_status.done))
                : Fault.Of(RhinoReason.Mismatched, bit));
    }

    // Native stage and realtime callbacks can supply temporary pipelines. RhinoView.DisplayPipeline returns the pipeline owned by the view.
    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    internal static extern DisplayPipeline Wrapped(nint pointer);
}
