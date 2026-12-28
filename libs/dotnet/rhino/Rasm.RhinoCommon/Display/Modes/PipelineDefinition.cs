using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Bindings;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

[Flags]
public enum PipelineStages {
    None = (int)rhino_pipeline_stage_flags.none,
    FrameBuffer = (int)rhino_pipeline_stage_flags.frame_buffer,
    ClippingPlanes = (int)rhino_pipeline_stage_flags.clipping_planes,
    Frustum = (int)rhino_pipeline_stage_flags.frustum,
    Lighting = (int)rhino_pipeline_stage_flags.lighting,
    Background = (int)rhino_pipeline_stage_flags.background,
    Middleground = (int)rhino_pipeline_stage_flags.middleground,
    Foreground = (int)rhino_pipeline_stage_flags.foreground,
    Overlays = (int)rhino_pipeline_stage_flags.overlays,
    PostProcess = (int)rhino_pipeline_stage_flags.post_process,
    Show = (int)rhino_pipeline_stage_flags.show,
}

public sealed record PipelineDefinition(Guid Id, string Name) {
    public bool Wireframe { get; init; } = true;
    public bool Shaded { get; init; } = true;
    public Seq<(PipelineStages At, Func<DisplayPipeline, Fin<Unit>> Draw, bool Replaces)> Stages { get; init; }

    public Option<(Func<DisplayPipeline, BoundingBox, Fin<BoundingBox>> Measure, bool Replaces)> Bounds { get; init; }

    public unsafe IO<Unit> Register() {
        (rhino_pipeline_stage_flags replaced, rhino_pipeline_stage_flags observed) = (Flagged(replaces: true), Flagged(replaces: false));
        return Native.Register(this, this, (session, context, handle) => Native.Sent(Name, name => {
            rhino_pipeline pipeline = new() { id = Id, name = name, replaced = replaced, observed = observed & ~replaced, wireframe = Wireframe, shaded = Shaded };
            return NativeMethods.rhino_pipeline_register(session, &pipeline, new() { on = &On, released = &Native.Released, context = context }, handle);
        })).Map(unit);
    }

    private rhino_pipeline_stage_flags Flagged(bool replaces)
        => Stages.Filter(row => row.Replaces == replaces).Fold(
            Bounds.Exists(held => held.Replaces == replaces) ? rhino_pipeline_stage_flags.bounding_box : rhino_pipeline_stage_flags.none,
            static (flags, row) => flags | (rhino_pipeline_stage_flags)row.At);

    private unsafe Fin<Unit> Run(DisplayPipeline pipeline, PipelineStages stage, nint bounds)
        => bounds is 0
            ? Stages.Filter(row => row.At.HasFlag(stage)).TraverseM(row => row.Draw(pipeline)).As().Map(static _ => unit)
            : Bounds.Traverse(held => held.Measure(pipeline, *(BoundingBox*)bounds)
                .Bind(box => Fault.Unless(box.IsValid, RhinoReason.Invalid, box).Map(_ => ignore(*(BoundingBox*)bounds = box)))).As().Map(static _ => unit);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status On(void* context, rhino_pipeline_stage* stage) {
        (nint pipeline, nint bounds, PipelineStages at) = ((nint)stage->pipeline, (nint)stage->bounds, (PipelineStages)stage->stage);
        return Native.Dispatch<PipelineDefinition>(context, definition => definition.Run(Native.Pipeline(pipeline), at, bounds).Map(static _ => rhino_status.done));
    }
}
