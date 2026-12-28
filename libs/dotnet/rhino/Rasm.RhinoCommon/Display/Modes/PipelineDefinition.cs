using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly ref struct StageContext {
    private readonly Span<BoundingBox> _bounds;

    internal unsafe StageContext(DisplayPipeline pipeline, nint bounds) {
        Pipeline = pipeline;
        _bounds = new Span<BoundingBox>((void*)bounds, bounds is 0 ? 0 : 1);
    }

    public DisplayPipeline Pipeline { get; }
    public Option<BoundingBox> Bounds => _bounds.IsEmpty ? None : Some(_bounds[0]);

    public Fin<Unit> SetBounds(BoundingBox box)
        => (_bounds.IsEmpty, box.IsValid) switch {
            (true, _) => Fault.Of(RhinoReason.Unsupported, nameof(SetBounds)),
            (_, false) => Fault.Of(RhinoReason.Invalid, box),
            _ => ignore(_bounds[0] = box),
        };
}

public sealed record PipelineStage(params Seq<Func<StageContext, Fin<Unit>>> Handlers) {
    public bool Replaces { get; init; }

    internal Fin<rhino_status> Run(DisplayPipeline pipeline, nint bounds)
        => Handlers.TraverseM(handle => handle(new StageContext(pipeline, bounds))).As().Map(static _ => rhino_status.done);
}

public sealed record PipelineDefinition(Guid Id, string Name) {
    private static readonly PipelineStage s_plain = new();

    private static readonly Seq<(rhino_pipeline_stage_flags Flag, Func<PipelineDefinition, PipelineStage> Of)> s_stages = [
        (rhino_pipeline_stage_flags.frame_buffer, static held => held.InitFrameBuffer),
        (rhino_pipeline_stage_flags.bounding_box, static held => held.CalculateBoundingBox),
        (rhino_pipeline_stage_flags.clipping_planes, static held => held.CalculateClippingPlanes),
        (rhino_pipeline_stage_flags.frustum, static held => held.SetupFrustum),
        (rhino_pipeline_stage_flags.lighting, static held => held.SetupLighting),
        (rhino_pipeline_stage_flags.background, static held => held.DrawBackground),
        (rhino_pipeline_stage_flags.middleground, static held => held.DrawMiddleground),
        (rhino_pipeline_stage_flags.foreground, static held => held.DrawForeground),
        (rhino_pipeline_stage_flags.overlays, static held => held.DrawOverlay),
        (rhino_pipeline_stage_flags.post_process, static held => held.PostProcessFrameBuffer),
        (rhino_pipeline_stage_flags.show, static held => held.ShowFrameBuffer),
    ];

    public bool Wireframe { get; init; } = true;
    public bool Shaded { get; init; } = true;
    public PipelineStage InitFrameBuffer { get; init; } = s_plain;
    public PipelineStage CalculateBoundingBox { get; init; } = s_plain;
    public PipelineStage CalculateClippingPlanes { get; init; } = s_plain;
    public PipelineStage SetupFrustum { get; init; } = s_plain;
    public PipelineStage SetupLighting { get; init; } = s_plain;
    public PipelineStage DrawBackground { get; init; } = s_plain;
    public PipelineStage DrawMiddleground { get; init; } = s_plain;
    public PipelineStage DrawForeground { get; init; } = s_plain;
    public PipelineStage DrawOverlay { get; init; } = s_plain;
    public PipelineStage PostProcessFrameBuffer { get; init; } = s_plain;
    public PipelineStage ShowFrameBuffer { get; init; } = s_plain;

    public unsafe IO<Unit> Register()
        => Native.Register(this, this, (session, context, handle) => Native.Sent(Name, name => {
            rhino_pipeline pipeline = new() {
                id = Id,
                name = name,
                replaced = Flagged(static stage => stage.Replaces),
                observed = Flagged(static stage => !stage.Replaces && !stage.Handlers.IsEmpty),
                wireframe = Wireframe,
                shaded = Shaded,
            };
            return HostNative.rhino_pipeline_register(session, &pipeline, new() { on = &On, released = &Native.Released, context = context }, handle);
        })).Map(unit);

    private rhino_pipeline_stage_flags Flagged(Func<PipelineStage, bool> chosen)
        => s_stages.Filter(row => chosen(row.Of(this))).Fold(rhino_pipeline_stage_flags.none, static (flags, row) => flags | row.Flag);

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe rhino_status On(void* context, rhino_pipeline_stage* stage) {
        (nint pipeline, nint bounds, rhino_pipeline_stage_flags flag) = ((nint)stage->pipeline, (nint)stage->bounds, stage->stage);
        return Native.Dispatch<PipelineDefinition>(context, definition => s_stages.Find(row => row.Flag == flag)
            .ToFin(Fault.Of(RhinoReason.Mismatched, (definition.Id, flag)))
            .Bind(row => row.Of(definition).Run(Native.Pipeline(pipeline), bounds)));
    }
}
