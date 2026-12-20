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
    internal StageContext(DisplayPipeline pipeline, PipelineStage stage, Option<BoundingBox> bounds)
        => (Pipeline, Stage, Bounds) = (pipeline, stage, bounds);

    public DisplayPipeline Pipeline { get; }
    public PipelineStage Stage { get; }
    public Option<BoundingBox> Bounds { get; }
}

public sealed record PipelineDefinition(Guid Id, string Name) {
    private sealed record StageHooks(Option<Func<StageContext, Fin<Option<BoundingBox>>>> Replacement, Seq<Func<StageContext, Fin<Option<BoundingBox>>>> Observers);

    private HashMap<PipelineStage, StageHooks> Stages { get; init; }
    public bool Wireframe { get; init; } = true;
    public bool Shaded { get; init; } = true;

    public PipelineDefinition Observe(PipelineStage stage, Func<StageContext, Fin<Unit>> observe)
        => With(stage, StageAction.Observe, context => observe(context).Map(static _ => Option<BoundingBox>.None));

    public PipelineDefinition Replace(PipelineStage stage, Func<StageContext, Fin<Unit>> draw)
        => With(stage, StageAction.Replace, context => draw(context).Map(static _ => Option<BoundingBox>.None));

    public PipelineDefinition Bounds(Func<StageContext, Fin<BoundingBox>> bounds, StageAction action = StageAction.Observe)
        => With(PipelineStage.BoundingBox, action, context => bounds(context).Map(Some));

    public PipelineDefinition Reset(PipelineStage stage, Option<StageAction> action = default)
        => this with {
            Stages = (from existing in Stages.Find(stage)
                      from phase in action
                      select phase switch {
                          StageAction.Observe => existing with { Observers = [] },
                          StageAction.Replace => existing with { Replacement = None },
                      })
                .Filter(static held => held.Replacement.IsSome || !held.Observers.IsEmpty)
                .Match(Some: held => Stages.AddOrUpdate(stage, held), None: () => Stages.Remove(stage)),
        };

    private PipelineDefinition With(PipelineStage stage, StageAction action, Func<StageContext, Fin<Option<BoundingBox>>> run) {
        StageHooks held = Stages.Find(stage).IfNone(new StageHooks(None, []));
        return this with {
            Stages = Stages.AddOrUpdate(stage, action switch {
                StageAction.Observe => held with { Observers = held.Observers.Add(run) },
                StageAction.Replace => held with { Replacement = Some(run) },
            }),
        };
    }

    // --- [REGISTRATION]

    public unsafe IO<Unit> Register()
        => Native.Register(this, this, (session, context, handle) => Native.Sent(Name, name => {
            (rhino_pipeline_stage_flags observed, rhino_pipeline_stage_flags replaced) = Stages.AsIterable().Fold(
                (Observed: rhino_pipeline_stage_flags.none, Replaced: rhino_pipeline_stage_flags.none),
                (flags, entry) => entry.Value.Replacement.IsSome
                    ? (flags.Observed, flags.Replaced | (rhino_pipeline_stage_flags)entry.Key.Key)
                    : (flags.Observed | (rhino_pipeline_stage_flags)entry.Key.Key, flags.Replaced));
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
                    .Bind(hooks => Draw(Native.Pipeline(pipeline), found, bounds, hooks))
                : Fault.Of(RhinoReason.Mismatched, bit));
    }

    private static unsafe Fin<rhino_status> Draw(DisplayPipeline pipeline, PipelineStage stage, nint bounds, StageHooks hooks) {
        Option<BoundingBox> initial = bounds == 0 ? None : Some(*(BoundingBox*)bounds);
        Fin<Option<BoundingBox>> replaced = hooks.Replacement.Match(
            Some: replace => Run(replace, None),
            None: static () => Option<BoundingBox>.None);
        return hooks.Observers.Fold(replaced, (held, observe) => held.Bind(change => Run(observe, change)))
            .Map(change => {
                change.Iter(box => *(BoundingBox*)bounds = box);
                return rhino_status.done;
            });

        Fin<Option<BoundingBox>> Run(Func<StageContext, Fin<Option<BoundingBox>>> hook, Option<BoundingBox> prior)
            => hook(new StageContext(pipeline, stage, prior || initial)).Bind(answer => answer.Match(
                Some: box => Fault.Unless(box.IsValid, RhinoReason.Invalid, box).Map(_ => Some(box)),
                None: () => prior));
    }
}
