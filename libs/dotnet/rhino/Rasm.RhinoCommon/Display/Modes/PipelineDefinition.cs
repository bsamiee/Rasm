using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class PipelineStage {
    public static readonly PipelineStage FrameBuffer = new(rasm_rhino_pipeline_stage_flags.frame_buffer);
    public static readonly PipelineStage BoundingBox = new(rasm_rhino_pipeline_stage_flags.bounding_box);
    public static readonly PipelineStage ClippingPlanes = new(rasm_rhino_pipeline_stage_flags.clipping_planes);
    public static readonly PipelineStage Frustum = new(rasm_rhino_pipeline_stage_flags.frustum);
    public static readonly PipelineStage Lighting = new(rasm_rhino_pipeline_stage_flags.lighting);
    public static readonly PipelineStage Background = new(rasm_rhino_pipeline_stage_flags.background);
    public static readonly PipelineStage Middleground = new(rasm_rhino_pipeline_stage_flags.middleground);
    public static readonly PipelineStage Foreground = new(rasm_rhino_pipeline_stage_flags.foreground);
    public static readonly PipelineStage Overlays = new(rasm_rhino_pipeline_stage_flags.overlays);
    public static readonly PipelineStage PostProcess = new(rasm_rhino_pipeline_stage_flags.post_process);
    public static readonly PipelineStage Show = new(rasm_rhino_pipeline_stage_flags.show);

    internal rasm_rhino_pipeline_stage_flags Bit { get; }
}

public sealed record StageContext(DisplayPipeline Pipeline, PipelineStage Stage, Option<BoundingBox> Bounds);

public sealed record PipelineDefinition(Guid Id, string Name) {
    public HashMap<PipelineStage, Func<StageContext, Fin<Option<BoundingBox>>>> Replaced { get; init; }
    public HashMap<PipelineStage, Func<StageContext, Fin<Option<BoundingBox>>>> Observed { get; init; }
    public bool Wireframe { get; init; } = true;
    public bool Shaded { get; init; } = true;

    // --- [REGISTRATION]

    public unsafe IO<Unit> Register()
        => Native.Register(this, this, (session, context, handle) => Native.Sent(Name, name => {
            rasm_rhino_pipeline pipeline = new() {
                id = Id,
                name = name,
                replaced = Stages(Replaced),
                observed = Stages(Observed),
                wireframe = Wireframe,
                shaded = Shaded,
            };
            return HostNative.rasm_rhino_pipeline_register(session, &pipeline, new() { on = &On, released = &Native.Released, context = context }, handle);
        })).Map(static _ => unit);

    private static rasm_rhino_pipeline_stage_flags Stages(HashMap<PipelineStage, Func<StageContext, Fin<Option<BoundingBox>>>> runs)
        => runs.Keys.Fold(rasm_rhino_pipeline_stage_flags.none, static (stages, stage) => stages | stage.Bit);

    // --- [STAGES]

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rasm_rhino_status On(void* context, rasm_rhino_pipeline_stage* stage) {
        (nint pipeline, nint bounds, rasm_rhino_pipeline_stage_flags bit) = ((nint)stage->pipeline, (nint)stage->bounds, stage->stage);
        return Native.Dispatch<PipelineDefinition>(context, definition =>
            from found in toSeq(PipelineStage.Items).Find(item => item.Bit == bit).ToFin(Fault.Of(RhinoReason.Mismatched, bit))
            from run in (definition.Replaced.Find(found) || definition.Observed.Find(found)).ToFin(Fault.Of(RhinoReason.Missing, (definition.Id, Stage: found)))
            from answered in run(new StageContext(Wrapped(pipeline), found, bounds is 0 ? None : Some(*(BoundingBox*)bounds)))
            from written in Try.lift(() => answered.Filter(_ => bounds is not 0).Map(box => Written(bounds, box)).IfNone(unit)).Run()
            select rasm_rhino_status.done);
    }

    private static unsafe Unit Written(nint target, BoundingBox box) {
        *(BoundingBox*)target = box;
        return unit;
    }

    [UnsafeAccessor(UnsafeAccessorKind.Constructor)]
    internal static extern DisplayPipeline Wrapped(nint pointer);
}
