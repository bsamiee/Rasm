using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedEffect<TSelf, TState> : PostEffect
    where TSelf : DefinedEffect<TSelf, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull {

    // --- [STATE]

    private static readonly RenderChannel s_rgba = new RenderChannel.Standard(RenderWindow.StandardChannels.RGBA);

    private readonly Atom<TState> _held = Atom(TSelf.Definition.Default);

    protected DefinedEffect()
        => EffectList.Held(this, text => EffectList.Decoded(text, TSelf.Definition.Codec).Map(stored => Standing(_held.Value, stored)).IfFail(EffectStanding.Refused));

    private static EffectStanding Standing(TState held, TState stored)
        => (EqualityComparer<TState>.Default.Equals(stored, held), TSelf.Definition.CanSynchronize(held) && TSelf.Definition.CanSynchronize(stored)) switch {
            (true, _) => EffectStanding.Current,
            (false, true) => EffectStanding.Behind,
            (false, false) => EffectStanding.Refused,
        };

    // --- [EXECUTION]

    private const int RefusedRenderings = 64;

    private static readonly LanguageExt.Ref<Seq<Guid>> s_refused = Ref(Seq<Guid>());

    public sealed override Guid[] RequiredChannels => [.. s_rgba.Id.Cons(TSelf.Definition.Needs(_held.Value).Map(static channel => channel.Id)).Distinct()];

    public sealed override bool CanExecute(PostEffectPipeline pipeline)
        => base.CanExecute(pipeline) && TSelf.Definition.Runs(_held.Value)
        && ((OperatingSystem.IsMacOSVersionAtLeast(27) && pipeline.GPUAllowed && TSelf.Definition.Gpu.IsSome) || TSelf.Definition.Cpu.IsSome
            || Refused(pipeline.GPUAllowed, pipeline.RenderingId));

    private static bool Refused(bool gpuAllowed, Guid rendering)
        => Session.Run(s_refused.Exchange(held => held.Exists(id => id == rendering) ? held : rendering.Cons(held.Take(RefusedRenderings - 1)).Strict())
                .Bind(prior => IO.lift(Fault.Unless(prior.Exists(id => id == rendering), RhinoReason.Unsupported, (typeof(TSelf), gpuAllowed, rendering)).Map(static _ => false))))
            .IfFail(alternative: false);

    public sealed override bool Execute(PostEffectPipeline pipeline, Rectangle rect)
        => Session.Run(IO.lift(static () => Atom(value: true)).Bind(open =>
                (OperatingSystem.IsMacOSVersionAtLeast(27) && pipeline.GPUAllowed && TSelf.Definition.Gpu.IsSome
                    ? Gpu(pipeline, rect, _held.Value, open)
                    : Cpu(pipeline, rect, _held.Value, open))
                .Ensuring(IO.lift(() => ignore(open.Swap(static _ => false))))))
            .IsSucc;

    [SupportedOSPlatform("macos")]
    private static IO<Unit> Gpu(PostEffectPipeline pipeline, Rectangle rect, TState state, Atom<bool> open)
        => (from gpu in IO.lift(TSelf.Definition.Gpu.ToFin(Fault.Of(RhinoReason.Unsupported, typeof(TSelf))))
            from read in use(Products.Of(() => pipeline.GetChannelForRead(s_rgba.Id)))
            from write in use(Products.Of(() => pipeline.GetChannelForWrite(s_rgba.Id)))
            from source in use(IO.lift(() => Pipelines.Texture(read)))
            from target in use(IO.lift(() => Pipelines.Texture(write)))
            from writable in IO.lift(() => Fault.Unless(target.Usage.HasFlag(MTLTextureUsage.ShaderWrite), RhinoReason.Unsupported, (write.Id, target.Usage)))
            from guides in Guides(pipeline, Standards(state), static (opened, _) => use(IO.lift(() => Pipelines.Texture(opened))))
            from custom in Guides(pipeline, Customs(state), (opened, channel) => IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(opened, channel), rect)))
            from frame in Framed(pipeline, rect, source, target, guides, custom, Fills(rect, state), open)
            from buffer in use(gpu.Encode(state, frame))
            from completed in IO.lift(() => StackRun.Completed(buffer, typeof(TSelf)))
            from filled in Filled(pipeline, rect, state, frame.CustomWrites)
            from committed in IO.lift(write.Commit)
            select unit).Bracket();

    private static IO<Unit> Cpu(PostEffectPipeline pipeline, Rectangle rect, TState state, Atom<bool> open)
        => (from cpu in IO.lift(TSelf.Definition.Cpu.ToFin(Fault.Of(RhinoReason.Unsupported, (typeof(TSelf), pipeline.GPUAllowed))))
            from read in use(Products.Of(() => pipeline.GetChannelForRead(s_rgba.Id)))
            from write in use(Products.Of(() => pipeline.GetChannelForWrite(s_rgba.Id)))
            from source in use(Products.Of(read.CPU))
            from target in use(Products.Of(write.CPU))
            from samples in IO.lift(RenderChannel.Samples(source, rect))
            let output = new Memory2D<float>(samples.Span.ToArray())
            from guides in Guides(pipeline, Standards(state), (opened, _) => use(Products.Of(opened.CPU)).Bind(held => IO.lift(RenderChannel.Samples(held, rect))))
            from custom in Guides(pipeline, Customs(state), (opened, channel) => IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(opened, channel), rect)))
            from frame in Framed(pipeline, rect, samples, output, guides, custom, Fills(rect, state), open)
            from ran in cpu(state, frame)
            from written in IO.lift(() => RenderChannel.Written(target, rect, output))
            from filled in Filled(pipeline, rect, state, frame.CustomWrites)
            from committed in IO.lift(write.Commit)
            select unit).Bracket();

    private static Seq<RenderChannel.Standard> Standards(TState state)
        => TSelf.Definition.Needs(state).Choose(static channel => channel switch {
            RenderChannel.Standard standard when standard.Id != s_rgba.Id => Some(standard),
            RenderChannel.Standard or RenderChannel.Custom => None,
        }).Distinct();

    private static Seq<RenderChannel.Custom> Customs(TState state)
        => TSelf.Definition.Needs(state).Choose(static channel => channel switch {
            RenderChannel.Custom custom => Some(custom),
            RenderChannel.Standard => None,
        }).Distinct();

    private static HashMap<Guid, Memory2D<byte>> Fills(Rectangle rect, TState state)
        => toHashMap(TSelf.Definition.Writes(state).Distinct().Map(channel =>
            (channel.Id, new Memory2D<byte>(new byte[(long)rect.Height * rect.Width * channel.PixelSize], rect.Height, rect.Width * channel.PixelSize))));

    private static IO<Unit> Filled(PostEffectPipeline pipeline, Rectangle rect, TState state, HashMap<Guid, Memory2D<byte>> fills)
        => TSelf.Definition.Writes(state).Distinct().MapM(channel => fills.Find(channel.Id).Traverse(pixels =>
                (from written in use(Products.Of(() => pipeline.GetChannelForWrite(channel.Id)))
                 from sent in IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(written, channel), rect, pixels))
                 select unit).Bracket()).As())
            .Map(static _ => unit);

    private static IO<HashMap<Guid, T>> Guides<TChannel, T>(PostEffectPipeline pipeline, Seq<TChannel> channels, Func<PostEffectChannel, TChannel, IO<T>> read)
        where TChannel : RenderChannel
        => channels.MapM(channel =>
                from opened in Products.Acquired(Products.Maybe(() => pipeline.GetChannelForRead(channel.Id)))
                from held in opened.Traverse(guide => read(guide, channel)).As()
                select held.Map(value => (channel.Id, value)))
            .Map(static rows => toHashMap(rows.Somes()));

    private static IO<EffectFrame<TPixels>> Framed<TPixels>(
        PostEffectPipeline pipeline, Rectangle rect, TPixels read, TPixels write, HashMap<Guid, TPixels> guides, HashMap<Guid, Memory2D<byte>> custom,
        HashMap<Guid, Memory2D<byte>> fills, Atom<bool> open)
        => from session in RenderSession.Find(pipeline.RenderingId)
           let document = session.Bind(static found => found.Document)
           select new EffectFrame<TPixels>(rect, pipeline.Dimensions(), read, write) {
               Guides = guides,
               CustomGuides = custom,
               CustomWrites = fills,
               Rendering = pipeline.IsRendering,
               MaxLuminance = pipeline.GetMaxLuminance(),
               Session = pipeline.RenderingId,
               Document = document,
               Time = document.Bind(RenderJob.Running).Bind(static job => job.Time),
               Report = share => Reported(pipeline, open, (int)(share * rect.Height)),
           };

    private static unsafe IO<Unit> Reported(PostEffectPipeline pipeline, Atom<bool> open, int rows)
        => from live in IO.lift(() => open.Value)
           from resumed in (live, Native.Available) switch {
               (true, true) => IO.lift(() => Native.Value<bool>(
                   pipeline, proceed => HostNative.rasm_rhino_post_effect_report((void*)Pipelines.Pointer(pipeline), rows, proceed), pipeline)),
               (true, false) => IO.lift(() => ((IProgress<int>)pipeline).Report(rows)).Map(static _ => true),
               (false, _) => IO.pure(value: true),
           }
           from _ in guard<Error>(resumed, Errors.Cancelled)
           select unit;

    // --- [PARAMETERS]

    public sealed override bool GetParam(string param, ref object v) {
        bool found = string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal);
        v = found ? EffectList.Encoded(_held.Value, TSelf.Definition.Codec) : v;
        return found;
    }

    public sealed override bool SetParam(string param, object v)
        => v is string text && string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal)
        && Session.Run(Changing(IO.lift(() => EffectList.Decoded(text, TSelf.Definition.Codec)))).IsSucc;

    // --- [PERSISTENCE]

    public sealed override bool ReadState(PostEffectState state)
        => Session.Run(Conversions.Present(state.TryGetValue(EffectList.StateParameter, out string text), text)
                .Map(static stored => IO.lift(() => EffectList.Decoded(stored, TSelf.Definition.Codec)))
                .IfNone(static () => TSelf.Definition.Saved.Map(static saved => saved.Read).IfNone(static () => IO.pure(TSelf.Definition.Default)))
                .Bind(read => writeIO(_held, read)))
            .IsSucc;

    public sealed override bool WriteState(ref PostEffectState state) {
        PostEffectState target = state;
        return Session.Run(Products.Accepted(() => target.SetValue(EffectList.StateParameter, EffectList.Encoded(_held.Value, TSelf.Definition.Codec)))).IsSucc;
    }

    public sealed override void ResetToFactoryDefaults() => ignore(Session.Run(Changing(IO.pure(TSelf.Definition.Default))));

    private IO<Unit> Changing(IO<TState> next)
        => (from changing in Products.Acquired(IO.lift(() => BeginChange(RenderContent.ChangeContexts.Program)).Map(_ => this), static held => IO.lift(held.EndChange).Map(static _ => unit))
            from state in next
            from written in writeIO(_held, state)
            from changed in IO.lift(Changed)
            select unit).Bracket();

    // --- [INTERFACE]

    public sealed override void AddUISections(PostEffectUI ui)
        => ignore(Session.Run(TSelf.Definition.Sections.MapM(build => IO.lift(() => ui.AddSection(new EffectSection<TState>(this, TSelf.Definition.Codec, build))))));

    public sealed override bool DisplayHelp()
        => Session.Run(TSelf.Definition.Help.Map(static topic => topic.Show.Map(static _ => true)).IfNone(IO.pure(value: false))).IfFail(alternative: false);

    // --- [RELEASE]

    public sealed override void Dispose(bool bDisposing) {
        EffectList.Released(this);
        base.Dispose(bDisposing);
    }
}

internal sealed class EffectSection<TState> : EtoPostEffectCollapsibleSection, ICollapsibleSection, ICollapsibleSection2, ICollapsibleSection3 where TState : notnull {

    // --- [STATE]

    private readonly PostEffectType _stage;
    private readonly JsonTypeInfo<TState> _codec;
    private readonly Func<RhinoDoc, StateSource<TState>, HostView.Section> _build;
    private Option<(HostView.Section View, HostedSection Hosted)> _built;

    public EffectSection(PostEffect effect, JsonTypeInfo<TState> codec, Func<RhinoDoc, StateSource<TState>, HostView.Section> build)
        => (PostEffectId, _stage, _codec, _build) = (effect.Id, effect.PostEffectType, codec, build);

    private Option<(HostView.Section View, HostedSection Hosted)> Built => _built = _built || Resolved();

    private Option<(HostView.Section View, HostedSection Hosted)> Resolved()
        => Session.Run(IO.lift(() => Conversions.Required(
                Optional(ViewModel?.GetData(ProviderIds.RdkRendering, bForWrite: false, bAutoChangeBracket: false))
                    .Bind(static rendering => Optional(RhinoDoc.FromRuntimeSerialNumber(Pipelines.RhinoDocumentId(rendering)))),
                subject: (PostEffectId, typeof(RhinoDoc)))))
            .ToOption()
            .Map(doc => (Document: doc, View: _build(doc, State)))
            .Map(built => (built.View, new HostedSection(this, built.View.Actions, Some(ProviderIds.RdkRenderingPostEffects), () => Excluded, visible: true,
                HostedView.Opened(built.View, new RowScope(built.View.Identity, Some(built.Document), new CommitMode.Immediate())))));

    private StateSource<TState> State
        => new(
            Read: IO.lift(() => Optional(GetParameter(EffectList.StateParameter, defaultValue: null))
                    .Traverse(value => Conversions.Cast<string>(value, PostEffectId).Bind(text => EffectList.Decoded(text, _codec))).As())
                .Map(static held => held.ToSeq()),
            Changed: SectionModels.DataChanged(this).Choose(static type => Conversions.Present(type == ProviderIds.RdkRenderingPostEffects, unit)).Feed,
            Write: commit => from values in State.Read
                             from next in IO.lift(values.Traverse(commit.Change).As())
                             from written in next.Head.Traverse(value => Products.Accepted(() => SetParameter(EffectList.StateParameter, EffectList.Encoded(value, _codec)))).As()
                             select unit);

    // --- [IDENTITY]

    public override Guid PostEffectId { get; }

    public override string SettingsTag => Identity.ToString("D", CultureInfo.InvariantCulture);

    Guid ICollapsibleSection.Id => Identity;

    public override Guid PlugInId => Conversions.Unset(Session.PlugIn.ToOption().Map(static plugIn => plugIn.Id));

    public override LocalizeStringPair Caption => Built.Map(static built => built.View.Title).IfNone(static () => new LocalizeStringPair("", ""));

    public override int SectionHeight => Built.Map(static built => built.Hosted.Height).IfNone(0);

    public override bool Hidden => Excluded || Built.ForAll(static built => built.Hosted.Hidden);

    private Guid Identity => Conversions.Unset(Built.Map(static built => built.View.Identity.GUID));

    private bool Excluded => !GetPostEffects(_stage).Any(listed => listed.Id == PostEffectId && listed.IsSelected && (_stage is PostEffectType.ToneMapping || listed.Shown));

    // --- [HEADER]

    IHeaderButtonHandler? ICollapsibleSection2.NewHeaderButtonHandler() => Built.Bind(static built => built.Hosted.Header).ValueUnsafe();

    void ICollapsibleSection2.OnAttachingToHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnAttachedToHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnDetachingFromHolder(ICollapsibleSectionHolder2 holder) { }

    void ICollapsibleSection2.OnDetachedFromHolder(ICollapsibleSectionHolder2 holder) { }

    bool ICollapsibleSection2.EnableHeaderButton(int index, bool bEnable) => false;

    bool ICollapsibleSection2.ShowHeaderButton(int index, bool bShow) => false;

    void ICollapsibleSection3.UpdateView(uint flags) => Built.Iter(static built => built.Hosted.Reread());

    // --- [RELEASE]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _built).Flatten().Iter(static built => built.Hosted.Dispose());
        base.Dispose(disposing);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class Pipelines {
    [SupportedOSPlatform("macos")]
    public static Fin<IMTLTexture> Texture(PostEffectChannel channel) {
        using RenderWindow.ChannelGPU? gpu = channel.GPU();
        return from held in Conversions.Required(gpu, subject: channel.Id)
               from metal in Fault.Unless(held.DisplayTechnology is DisplayTechnology.Metal, RhinoReason.Unsupported, (channel.Id, held.DisplayTechnology))
               from texture in Conversions.Required(Runtime.GetINativeObject<IMTLTexture>(held.TextureHandleMetal(), owns: true), subject: channel.Id)
               select texture;
    }

    public static unsafe rasm_rhino_channel_source Source(PostEffectChannel channel, RenderChannel.Custom custom)
        => new() { source = (void*)ChannelPointer(channel), channel = custom.Id, kind = rasm_rhino_channel_source_kind.effect };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    public static extern nint Pointer(PostEffectPipeline pipeline);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint ChannelPointer(PostEffectChannel channel);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern uint RhinoDocumentId([UnsafeAccessorType("Rhino.Render.Rendering, RhinoCommon")] object rendering);
}
