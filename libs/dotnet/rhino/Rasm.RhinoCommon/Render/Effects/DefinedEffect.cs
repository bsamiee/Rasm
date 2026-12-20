using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using System.Text.Json.Serialization.Metadata;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Metal;
using ObjCRuntime;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Render.Views;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.Presentation.Editing;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffectRegistration {
    public static abstract IO<Unit> Prepare();
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedEffect<TSelf, TState> : PostEffect, IEffectRegistration
    where TSelf : DefinedEffect<TSelf, TState>, IDefinesEffect<TState>, new() where TState : notnull {

    // --- [STATE]

    private static readonly RenderChannel s_rgba = new RenderChannel.Standard(RenderWindow.StandardChannels.RGBA);

    private static readonly Atom<Option<EffectDefinition<TState>>> s_prepared = Atom(Option<EffectDefinition<TState>>.None);

    private readonly EffectDefinition<TState> _definition;
    private readonly Atom<(TState State, Option<Guid> Rendering)> _held;

    protected DefinedEffect() {
        _definition = s_prepared.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(TSelf))).ThrowIfFail();
        _held = Atom((_definition.Default, Option<Guid>.None));
        EffectList.Held(this, () => _held.Value.Rendering, (rendering, text) => Restored(text)
            .Bind(next => _held.SwapIO(held => held.Rendering == Some(rendering)
                && !EqualityComparer<TState>.Default.Equals(held.State, next) && _definition.CanSynchronize(held.State) && _definition.CanSynchronize(next)
                    ? (next, held.Rendering)
                    : held)).Map(unit));
    }

    static IO<Unit> IEffectRegistration.Prepare() => IO.lift(PreparedDefinition).Map(unit);

    internal static Fin<EffectDefinition<TState>> PreparedDefinition() => s_prepared.Value.Match(Some: Fin.Succ, None: ValidateDefinition);

    private static Fin<EffectDefinition<TState>> ValidateDefinition()
        => from declared in Try.lift(TSelf.DefineEffect).Run()
           from built in Try.lift(() => declared with { Codec = declared.Codec }).Run()
           from written in Try.lift(() => EffectList.Encoded(built.Default, built.Codec)).Run()
           from read in EffectList.Decoded(written, built.Codec)
           select s_prepared.Swap(prior => prior || Some(built)).IfNone(built);

    // --- [EXECUTION]

    private static readonly LanguageExt.Ref<Seq<Guid>> s_refused = Ref(Seq<Guid>());

    public sealed override Guid[] RequiredChannels => [.. s_rgba.Id.Cons(_definition.Needs(_held.Value.State).Map(static channel => channel.Id)).Distinct()];

    public sealed override bool CanExecute(PostEffectPipeline pipeline) {
        Guid rendering = pipeline.RenderingId;
        TState state = Tracking(rendering);
        return base.CanExecute(pipeline) && _definition.Runs(state)
            && ((OperatingSystem.IsMacOS() && pipeline.GPUAllowed && _definition.Gpu.IsSucc) || _definition.Cpu.IsSome
                || Refused(pipeline.GPUAllowed, rendering));
    }

    private static bool Refused(bool gpuAllowed, Guid rendering)
        => Session.Run(s_refused.Exchange(held => held.Exists(id => id == rendering) ? held : rendering.Cons(held.Take(63)).Strict())
                .Bind(prior => IO.lift(Fault.Unless(prior.Exists(id => id == rendering), RhinoReason.Unsupported, (typeof(TSelf), gpuAllowed, rendering)).Map(static _ => false))))
            .IfFail(alternative: false);

    public sealed override bool Execute(PostEffectPipeline pipeline, Rectangle rect) => Session.Run(Processed(pipeline, rect, Tracking(pipeline.RenderingId))).IsSucc;

    private TState Tracking(Guid rendering) => _held.Swap(held => (held.State, Conversions.Present(rendering))).State;

    private IO<Unit> Processed(PostEffectPipeline pipeline, Rectangle rect, TState state) {
        Seq<RenderChannel> needs = _definition.Needs(state).Distinct().Strict();
        Seq<RenderChannel.Standard> standards = needs.Choose(static channel =>
            channel is RenderChannel.Standard standard && standard.Id != s_rgba.Id ? Some(standard) : None);
        Seq<RenderChannel.Custom> customs = needs.Choose(static channel => channel is RenderChannel.Custom custom ? Some(custom) : None);
        Seq<RenderChannel.Custom> writes = _definition.Writes(state).Distinct().Strict();
        EffectProgress progress = new(pipeline, rect.Height);
        return (from valid in IO.lift(() => Fault.Unless(RenderRegion.Fits(rect, pipeline.Dimensions()), RhinoReason.OutOfRange, rect))
                from native in IO.lift(() => Fault.Unless((customs.IsEmpty && writes.IsEmpty) || Native.Available, RhinoReason.Unsupported, typeof(TSelf)))
                from unique in IO.lift(Fault.Unless(writes.Map(static channel => channel.Id).Distinct().Count == writes.Count
                    && writes.ForAll(static channel => channel.Id != s_rgba.Id && channel.Id != Guid.Empty), RhinoReason.Invalid, writes))
                from started in progress.Report(0d)
                from staging in Staged(pipeline)
                from read in use(Calls.Of(() => pipeline.GetChannelForRead(s_rgba.Id)))
                from write in use(Calls.Of(() => pipeline.GetChannelForWrite(s_rgba.Id)))
                from custom in Guides(pipeline, customs, (opened, channel) => IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(opened, channel), rect)))
                from fills in IO.lift(writes.Traverse(channel => RenderChannel.Blank(channel, rect).Map(pixels => (channel.Id, pixels)))
                    .As().Map(static rows => toHashMap(rows)))
                from ran in OperatingSystem.IsMacOS() && pipeline.GPUAllowed && _definition.Gpu.IsSucc
                    ? Gpu(staging, read, write, custom, fills)
                    : Cpu(staging, read, write, custom, fills)
                from outputs in ran ? writes.MapM(channel => Filled(channel, fills[channel.Id])) : IO.pure(Seq<PostEffectChannel>())
                from accepted in progress.Accepted
                from committed in when(ran, IO.lift(() => write.Cons(outputs).Iter(static channel => channel.Commit()))).As()
                select unit).Ensuring(IO.lift(progress.Close)).Bracket();

        [SupportedOSPlatform("macos")]
        IO<bool> Gpu(Staging staging, PostEffectChannel read, PostEffectChannel write, HashMap<Guid, Memory2D<byte>> custom, HashMap<Guid, Memory2D<byte>> fills)
            => from gpu in IO.lift(_definition.Gpu)
               from source in use(IO.lift(() => Pipelines.Texture(read)))
               from target in use(IO.lift(() => Pipelines.Texture(write)))
               from guides in Guides(pipeline, standards, static (opened, _) => use(IO.lift(() => Pipelines.Texture(opened))))
               from buffer in Scopes.Acquired(gpu(state, Framed(pipeline, rect, staging, source, target, guides, custom, fills, progress.Report)))
               from completed in buffer.Traverse(static held => PassEncoder.Completed(held).Uninterrupted).As()
               select buffer.IsSome;

        IO<bool> Cpu(Staging staging, PostEffectChannel read, PostEffectChannel write, HashMap<Guid, Memory2D<byte>> custom, HashMap<Guid, Memory2D<byte>> fills)
            => from cpu in IO.lift(_definition.Cpu.ToFin(Fault.Of(RhinoReason.Unsupported, (typeof(TSelf), pipeline.GPUAllowed))))
               from target in Calls.Of(write.CPU)
               from samples in Rgba(read)
               let output = new Memory2D<float>(samples.Span.ToArray())
               from guides in Guides(pipeline, standards, (opened, _) => Rgba(opened))
               from ran in cpu(state, Framed(pipeline, rect, staging, samples, output, guides, custom, fills, progress.Report))
               from written in IO.lift(() => RenderChannel.Written(target, rect, output))
               select true;

        IO<Memory2D<float>> Rgba(PostEffectChannel channel)
            => Calls.Of(channel.CPU).Bind(held => IO.lift(() => RenderChannel.Exact(held, rect).Bind(samples => RenderChannel.Interleaved(rect.Width, [samples]))));

        IO<PostEffectChannel> Filled(RenderChannel.Custom channel, Memory2D<byte> pixels)
            => from written in use(Calls.Of(() => pipeline.GetChannelForWrite(channel.Id)))
               from sent in IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(written, channel), rect, pixels))
               select written;
    }

    private static IO<HashMap<Guid, T>> Guides<TChannel, T>(PostEffectPipeline pipeline, Seq<TChannel> channels, Func<PostEffectChannel, TChannel, IO<T>> read)
        where TChannel : RenderChannel {
        return channels.MapM(Opened).Map(static rows => toHashMap(rows.Somes()));

        IO<Option<(Guid, T)>> Opened(TChannel channel)
            => from opened in Scopes.Acquired(Calls.Maybe(() => pipeline.GetChannelForRead(channel.Id)))
               from held in opened.Traverse(guide => read(guide, channel)).As()
               select held.Map(value => (channel.Id, value));
    }

    private sealed record Staging(Option<RhinoDoc> Document, Option<CameraView> Camera, Option<CameraView> PreviousCamera,
        Option<NodaTime.Duration> Time, PipelinePosition Position);

    private IO<Staging> Staged(PostEffectPipeline pipeline)
        => from id in IO.lift(() => pipeline.RenderingId)
           from native in RenderSession.Find(id)
           let document = native.Bind(static found => found.Document)
           from observed in (from doc in document from located in native select (doc, located))
               .Traverse(row => RenderJob.Observed(row.doc, row.located)).As().Map(static found => found.Flatten())
           let session = observed.Map(static run => run.Session) || native
           from camera in session.Traverse(static found => found.Camera).As()
               | @catch(static error => error.IsExpected && !error.Is(Errors.Cancelled), static _ => IO.pure(Option<CameraView>.None))
           from previous in observed.Traverse(run => run.Job.PreviousCamera.Traverse(run.Session.Reframe).As()).As()
           from workflow in document.Traverse(static doc => EffectList.Workflow(doc)).As()
           from position in IO.lift(PipelinePosition.Of(PostEffectType, Id, toSeq(pipeline.ExecutionOrder()),
               workflow.Bind(static held => held.Gamma), workflow.Map(static held => held.ToneMapper)))
           select new Staging(document, camera, previous.Flatten(), observed.Bind(static run => run.Job.Time), position);

    private static EffectFrame<TPixels> Framed<TPixels>(
        PostEffectPipeline pipeline, Rectangle rect, Staging staging, TPixels read, TPixels write, HashMap<Guid, TPixels> guides, HashMap<Guid, Memory2D<byte>> custom,
        HashMap<Guid, Memory2D<byte>> fills, Func<double, IO<Unit>> report)
        => new(rect, pipeline.Dimensions(), read, write, staging.Position) {
            Guides = guides,
            CustomGuides = custom,
            CustomWrites = fills,
            Rendering = pipeline.IsRendering,
            MaxLuminance = pipeline.GetMaxLuminance(),
            Session = pipeline.RenderingId,
            Document = staging.Document,
            Camera = staging.Camera,
            PreviousCamera = staging.PreviousCamera,
            Time = staging.Time,
            Report = report,
        };

    private sealed class EffectProgress(PostEffectPipeline pipeline, int height) {
        private readonly Lock _gate = new();
        private Fin<Unit> _result = unit;
        private int _rows = -1;
        private bool _closed;

        internal IO<Unit> Accepted => Report(1d, final: true);

        internal IO<Unit> Report(double fraction) => Report(fraction, final: false);

        private IO<Unit> Report(double fraction, bool final) => IO.lift(() => {
            lock (_gate)
                return (_closed, _result.IsFail) switch {
                    (true, _) => unit,
                    (_, true) => _result,
                    _ => _result = Fault.Unless(fraction is >= 0d and <= 1d, RhinoReason.OutOfRange, fraction)
                        .Bind(_ => (int)(fraction * height) is var rows && (final || rows > _rows) ? Reported(_rows = rows) : unit),
                };
        });

        internal void Close() {
            lock (_gate) _closed = true;
        }

        private unsafe Fin<Unit> Reported(int rows)
            => Native.Available
                ? Native.Value<bool>(pipeline, proceed => HostNative.rhino_post_effect_report((void*)Pipelines.Pointer(pipeline), rows, proceed), pipeline)
                    .Bind(static resumed => resumed ? Fin.Succ(unit) : Errors.Cancelled)
                : Try.lift(() => ((IProgress<int>)pipeline).Report(rows)).Run();
    }

    // --- [PARAMETERS]

    public sealed override bool GetParam(string param, ref object v) {
        bool found = string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal);
        v = found ? EffectList.Encoded(_held.Value.State, _definition.Codec) : v;
        return found;
    }

    public sealed override bool SetParam(string param, object v)
        => v is string text && string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal)
        && Session.Run(Changing(IO.lift(() => EffectList.Decoded(text, _definition.Codec)))).IsSucc;

    // --- [PERSISTENCE]

    public sealed override bool ReadState(PostEffectState state)
        => Session.Run(Restored(Conversions.Present(state.TryGetValue(EffectList.StateParameter, out string text), text))
            .Bind(read => _held.SwapIO(held => (read, held.Rendering)))).IsSucc;

    private IO<TState> Restored(Option<string> text)
        => text.Map(stored => IO.lift(() => EffectList.Decoded(stored, _definition.Codec)))
            .IfNone(() => _definition.Saved.Map(static saved => saved.Read).IfNone(() => IO.pure(_definition.Default)));

    public sealed override bool WriteState(ref PostEffectState state) {
        PostEffectState target = state;
        return Session.Run(Calls.Accepted(() => target.SetValue(EffectList.StateParameter, EffectList.Encoded(_held.Value.State, _definition.Codec)))).IsSucc;
    }

    public sealed override void ResetToFactoryDefaults() => ignore(Session.Run(Changing(IO.pure(_definition.Default))));

    private IO<Unit> Changing(IO<TState> next)
        => (from changing in Scopes.Acquired(IO.lift(() => BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(EndChange).Map(static _ => unit))
            from state in next
            from written in _held.SwapIO(held => (state, held.Rendering))
            from changed in IO.lift(Changed)
            select unit).Bracket();

    // --- [INTERFACE]

    public sealed override void AddUISections(PostEffectUI ui)
        => ignore(Session.Run(_definition.Sections.MapM(build => IO.lift(() => ui.AddSection(new EffectSection<TState>(this, _definition.Codec, build))))));

    public sealed override bool DisplayHelp() => Session.Run(_definition.Help.Map(static topic => topic.Show.Map(static _ => true)).IfNone(IO.pure(value: false))).IfFail(alternative: false);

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
                             from written in next.Head.Traverse(value => Calls.Accepted(() => SetParameter(EffectList.StateParameter, EffectList.Encoded(value, _codec)))).As()
                             select unit);

    // --- [IDENTITY]

    public override Guid PostEffectId { get; }

    public override string SettingsTag => Identity.ToString("D", CultureInfo.InvariantCulture);

    Guid ICollapsibleSection.Id => Identity;

    public override Guid PlugInId => Session.Product.IfFail(Guid.Empty);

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

    public static unsafe rhino_channel_source Source(PostEffectChannel channel, RenderChannel.Custom custom)
        => new() { source = (void*)ChannelPointer(channel), channel = custom.Id, kind = rhino_channel_source_kind.effect };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    public static extern nint Pointer(PostEffectPipeline pipeline);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint ChannelPointer(PostEffectChannel channel);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern uint RhinoDocumentId([UnsafeAccessorType("Rhino.Render.Rendering, RhinoCommon")] object rendering);
}
