using System.Collections.Generic;
using System.Drawing;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;
using Rhino.Render;
using Rhino.Render.PostEffects;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [MODELS] --------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public sealed record EffectFrame(
    Rectangle Rect,
    Rectangle Extent,
    bool Rendering,
    IMTLTexture Read,
    IMTLTexture Write,
    HashMap<Guid, IMTLTexture> Guides,
    HashMap<Guid, Memory2D<byte>> CustomGuides,
    IProgress<int> Progress);

[method: SupportedOSPlatform("macos")]
public sealed record EffectDefinition<TState>(TState Default, [property: SupportedOSPlatform("macos")] Func<TState, EffectFrame, IO<IMTLCommandBuffer>> Encode) where TState : notnull {
    public Func<TState, Seq<RenderChannel>> Channels { get; init; } = static _ => [];
    public Func<TState, Seq<RenderChannel.Custom>> CustomChannels { get; init; } = static _ => [];
    public Func<TState, bool> Runs { get; init; } = static _ => true;
    public Func<TState, bool> CanSynchronize { get; init; } = static _ => true;
    public Seq<Func<Preference<TState>, View.Section>> Sections { get; init; }
    public Option<HelpTopic> Help { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class PipelineProgress(PostEffectPipeline pipeline) : IProgress<int>, IDisposable {
    private readonly Lock _gate = new();
    private Option<IProgress<int>> _open = Some<IProgress<int>>(pipeline);

    public void Report(int value) {
        lock (_gate)
            _open.Iter(host => host.Report(value));
    }

    public void Dispose() {
        lock (_gate)
            _open = None;
    }
}

public abstract class DefinedEffect<TSelf, TState> : PostEffect
    where TSelf : DefinedEffect<TSelf, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull {

    // --- [STATE]

    private readonly Atom<TState> _held = Atom(TSelf.Definition.Default);

    protected DefinedEffect()
        => EffectList.Held(this, text => EffectList.Decoded<TState>(text).Map(stored => Standing(_held.Value, stored)).IfFail(EffectStanding.Refused));

    private static EffectStanding Standing(TState held, TState stored)
        => (EqualityComparer<TState>.Default.Equals(stored, held), TSelf.Definition.CanSynchronize(held) && TSelf.Definition.CanSynchronize(stored)) switch {
            (true, _) => EffectStanding.Current,
            (_, true) => EffectStanding.Behind,
            _ => EffectStanding.Refused,
        };

    // --- [EXECUTION]

    private const int RefusedRenderings = 64;

    private static readonly LanguageExt.Ref<Seq<Guid>> s_refused = Ref(Seq<Guid>());

    public sealed override Guid[] RequiredChannels {
        get {
            TState state = _held.Value;
            return Channels.Required(TSelf.Definition.Channels(state).Map(static channel => channel.Id) + TSelf.Definition.CustomChannels(state).Map(static channel => channel.Id));
        }
    }

    public sealed override bool CanExecute(PostEffectPipeline pipeline)
        => base.CanExecute(pipeline) && TSelf.Definition.Runs(_held.Value)
        && ((pipeline.GPUAllowed && OperatingSystem.IsMacOSVersionAtLeast(27)) || Refused(pipeline.GPUAllowed, pipeline.RenderingId));

    private static bool Refused(bool gpuAllowed, Guid rendering)
        => Session.Run(
            s_refused.Exchange(held => held.Exists(id => id == rendering) ? held : rendering.Cons(held.Take(RefusedRenderings - 1)).Strict()).Bind(prior => IO.lift(
                Fault.Unless(prior.Exists(id => id == rendering), RhinoReason.Unsupported, (typeof(TSelf), gpuAllowed, rendering)).Map(static _ => false))),
            failed: false);

    public sealed override bool Execute(PostEffectPipeline pipeline, Rectangle rect)
        => Session.Run(EncodeFrame(pipeline, rect, _held.Value).Map(static _ => true), failed: false);

    [SupportedOSPlatform("macos")]
    private static IO<Unit> EncodeFrame(PostEffectPipeline pipeline, Rectangle rect, TState state)
        => (from read in use(Products.Of(() => pipeline.GetChannelForRead(Channels.Rgba)))
            from write in use(Products.Of(() => pipeline.GetChannelForWrite(Channels.Rgba)))
            from source in use(IO.lift(() => Channels.Texture(read)))
            from target in use(IO.lift(() => Channels.Texture(write)))
            from writable in IO.lift(() => Fault.Unless(target.Usage.HasFlag(MTLTextureUsage.ShaderWrite), RhinoReason.Unsupported, (write.Id, target.Usage)))
            from guides in Guides(pipeline, TSelf.Definition.Channels(state).Filter(static channel => channel.Id != Channels.Rgba), static (opened, _) => use(IO.lift(() => Channels.Texture(opened))))
            from opaque in Guides(pipeline, TSelf.Definition.CustomChannels(state), (opened, channel) => IO.lift(() => Channels.Read(opened, channel, rect)))
            from progress in use(() => new PipelineProgress(pipeline))
            from buffer in use(TSelf.Definition.Encode(state, new EffectFrame(
                rect, new Rectangle(default, pipeline.Dimensions()), pipeline.IsRendering, source, target, guides, opaque, progress)))
            from completed in IO.lift(() => Complete(buffer))
            from committed in IO.lift(write.Commit)
            select unit).Bracket();

    [SupportedOSPlatform("macos")]
    private static IO<HashMap<Guid, T>> Guides<TChannel, T>(PostEffectPipeline pipeline, Seq<TChannel> channels, Func<PostEffectChannel, TChannel, IO<T>> read) where TChannel : RenderChannel
        => toSeq(channels.DistinctBy(static channel => channel.Id)).MapM(channel =>
                from opened in Products.Acquired(Products.Maybe(() => pipeline.GetChannelForRead(channel.Id)))
                from held in opened.Traverse(guide => read(guide, channel)).As()
                select held.Map(value => (channel.Id, value)))
            .Map(static rows => toHashMap(rows.Somes()));

    [SupportedOSPlatform("macos")]
    private static Fin<Unit> Complete(IMTLCommandBuffer buffer) {
        buffer.Commit();
        buffer.WaitUntilCompleted();
        return buffer.Status is MTLCommandBufferStatus.Completed
            ? unit
            : Fault.Of(RhinoReason.Unfinished, (typeof(TSelf), buffer.Status), inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error))));
    }

    // --- [PARAMETERS]

    public sealed override bool GetParam(string param, ref object v) {
        bool found = string.Equals(param, EffectList.StateKey, StringComparison.Ordinal);
        v = found ? EffectList.Encoded(_held.Value) : v;
        return found;
    }

    public sealed override bool SetParam(string param, object v)
        => Session.Run(
            Optional(v as string).Filter(_ => string.Equals(param, EffectList.StateKey, StringComparison.Ordinal))
                .Map(text => Changing(IO.lift(() => EffectList.Decoded<TState>(text))).Map(static _ => true))
                .IfNone(IO.pure(value: false)),
            failed: false);

    // --- [PERSISTENCE]

    public sealed override bool ReadState(PostEffectState state)
        => Session.Run(
            Conversions.Present(state.TryGetValue(EffectList.StateKey, out string text), text)
                .Traverse(stored => IO.lift(() => EffectList.Decoded<TState>(stored)).Bind(read => writeIO(_held, read))).As().Map(static _ => true),
            failed: false);

    public sealed override bool WriteState(ref PostEffectState state) {
        PostEffectState target = state;
        return Session.Run(Products.Accepted(() => target.SetValue(EffectList.StateKey, EffectList.Encoded(_held.Value))).Map(static _ => true), failed: false);
    }

    public sealed override void ResetToFactoryDefaults() => Session.Run(Changing(IO.pure(TSelf.Definition.Default)));

    private IO<Unit> Changing(IO<TState> next)
        => (from effect in Products.Acquired(IO.lift(() => BeginChange(RenderContent.ChangeContexts.Program)).Map(this), static held => IO.lift(held.EndChange).Map(unit))
            from state in next
            from written in writeIO(effect._held, state)
            from changed in IO.lift(effect.Changed)
            select unit).Bracket();

    // --- [UI]

    public sealed override void AddUISections(PostEffectUI ui)
        => Session.Run(Products.Each(TSelf.Definition.Sections.Map(build => IO.lift(() => ui.AddSection(new DefinedEffectSection<TState>(this, TSelf.Definition.Default, build))))));

    public sealed override bool DisplayHelp()
        => Session.Run(TSelf.Definition.Help.Map(static topic => topic.Show.Map(static _ => true)).IfNone(IO.pure(value: false)), failed: false);

    // --- [RELEASE]

    public sealed override void Dispose(bool bDisposing) {
        EffectList.Released(this);
        base.Dispose(bDisposing);
    }
}
