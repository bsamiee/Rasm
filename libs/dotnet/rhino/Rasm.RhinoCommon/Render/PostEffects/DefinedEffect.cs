using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance;
using Foundation;
using Metal;
using ObjCRuntime;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.UI.Views;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;
using Rhino.Render.PostEffects;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.PostEffects;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IEffectRegistration {
    public static abstract IO<Unit> Prepare();
}

public abstract class DefinedEffect<TSelf, TState> : PostEffect, IEffectRegistration
    where TSelf : DefinedEffect<TSelf, TState>, IDefined<EffectDefinition<TState>>, new() where TState : notnull {
    private static readonly Atom<Option<EffectDefinition<TState>>> s_prepared = Atom(Option<EffectDefinition<TState>>.None);

    private readonly EffectDefinition<TState> _definition;
    private readonly Atom<(TState State, bool Stored, Option<Guid> Rendering)> _held;

    protected DefinedEffect() {
        _definition = s_prepared.Value.ToFin(Fault.Of(RhinoReason.Unavailable, typeof(TSelf))).ThrowIfFail();
        _held = Atom((_definition.Default, false, Option<Guid>.None));
        EffectList.Held(this, () => _held.Value.Rendering, (rendering, text) => _definition.Restored(text)
            .Bind(next => _held.SwapIO(held => held.Rendering == Some(rendering)
                && !EqualityComparer<TState>.Default.Equals(held.State, next) && _definition.CanSynchronize(held.State) && _definition.CanSynchronize(next)
                    ? (next, text.IsSome, held.Rendering)
                    : held)).Map(unit));
    }

    static IO<Unit> IEffectRegistration.Prepare() => IO.lift(PreparedDefinition).Map(unit);

    internal static Fin<EffectDefinition<TState>> PreparedDefinition() => s_prepared.Value.Match(Some: Fin.Succ, None: ValidateDefinition);

    private static Fin<EffectDefinition<TState>> ValidateDefinition()
        => from declared in Try.lift(static () => TSelf.Definition).Run()
           from built in Try.lift(() => declared with { Codec = declared.Codec }).Run()
           from read in Seq(built.Default, built.Start).Traverse(state => Try.lift(() => built.Encoded(state)).Run().Bind(built.Decoded)).As()
           select s_prepared.Swap(prior => prior || Some(built)).IfNone(built);

    // --- [EXECUTION]

    private static readonly LanguageExt.Ref<Seq<Guid>> s_refused = Ref(Seq<Guid>());

    public sealed override Guid[] RequiredChannels => [.. RenderChannel.Rgba.Id.Cons(_definition.Needs(_held.Value.State).Map(static channel => channel.Id)).Distinct()];

    public sealed override bool CanExecute(PostEffectPipeline pipeline) {
        Guid rendering = pipeline.RenderingId;
        TState state = Tracking(rendering);
        return base.CanExecute(pipeline) && _definition.Runs(state)
            && (Accelerated(pipeline) || _definition.Cpu.IsSome || Refused(pipeline.GPUAllowed, rendering));
    }

    [SupportedOSPlatformGuard("macos")]
    private bool Accelerated(PostEffectPipeline pipeline) => OperatingSystem.IsMacOS() && pipeline.GPUAllowed && _definition.Gpu.IsSucc;

    private static bool Refused(bool gpuAllowed, Guid rendering)
        => Session.Run(s_refused.Exchange(held => held.Exists(id => id == rendering) ? held : rendering.Cons(held.Take(63)).Strict())
                .Bind(prior => IO.lift(Fault.Unless(prior.Exists(id => id == rendering), RhinoReason.Unsupported, (typeof(TSelf), gpuAllowed, rendering)).Map(static _ => false))))
            .IfFail(alternative: false);

    public sealed override bool Execute(PostEffectPipeline pipeline, Rectangle rect) => Session.Run(Processed(pipeline, rect, Tracking(pipeline.RenderingId))).IsSucc;

    private TState Tracking(Guid rendering) => _held.Swap(held => (held.State, held.Stored, Conversions.Present(rendering))).State;

    private IO<Unit> Processed(PostEffectPipeline pipeline, Rectangle rect, TState state) {
        Guid rgba = RenderChannel.Rgba.Id;
        Seq<RenderChannel> needs = _definition.Needs(state).Filter(channel => channel.Id != rgba).Distinct().Strict();
        Seq<RenderChannel.Standard> standards = needs.Choose(static channel => Optional(channel as RenderChannel.Standard));
        Seq<RenderChannel.Custom> customs = needs.Choose(static channel => Optional(channel as RenderChannel.Custom));
        Seq<RenderChannel.Custom> writes = _definition.Writes(state).Distinct().Strict();
        EffectProgress progress = new(pipeline, rect.Height);
        return (from valid in IO.lift(() => RenderRegion.Within(pipeline.Dimensions(), rect))
                from native in IO.lift(() => Fault.Unless((customs.IsEmpty && writes.IsEmpty) || Native.Available, RhinoReason.Unsupported, typeof(TSelf)))
                from unique in IO.lift(Fault.Unless(writes.Map(static channel => channel.Id).Distinct().Count == writes.Count
                    && writes.ForAll(channel => channel.Id != rgba && channel.Id != Guid.Empty), RhinoReason.Invalid, writes))
                from started in progress.Report(0d)
                from frame in Frame(pipeline, rect, progress.Report)
                from read in use(Calls.Of(() => pipeline.GetChannelForRead(rgba)))
                from write in use(Calls.Of(() => pipeline.GetChannelForWrite(rgba)))
                from custom in Guides(pipeline, customs, (opened, channel) => IO.lift(() => RenderChannel.Pixels(channel, Pipelines.Source(opened), rect)))
                from fills in IO.lift(writes.Traverse(channel => RenderChannel.Blank(channel, rect).Map(pixels => (channel.Id, pixels)))
                    .As().Map(static rows => toHashMap(rows)))
                from ran in Accelerated(pipeline)
                    ? Gpu(pipeline, state, standards, frame, read, write, custom, fills)
                    : Cpu(frame, read, write, custom, fills)
                from outputs in ran ? writes.MapM(channel => Filled(channel, fills[channel.Id])) : IO.pure(Seq<PostEffectChannel>())
                from accepted in progress.Accepted
                from committed in when(ran, IO.lift(() => write.Cons(outputs).Iter(static channel => channel.Commit()))).As()
                select unit).Ensuring(IO.lift(progress.Close)).Bracket();

        IO<bool> Cpu(EffectFrame frame, PostEffectChannel read, PostEffectChannel write, HashMap<Guid, Memory2D<byte>> custom, HashMap<Guid, Memory2D<byte>> fills)
            => from cpu in IO.lift(_definition.Cpu.ToFin(Fault.Of(RhinoReason.Unsupported, (typeof(TSelf), pipeline.GPUAllowed))))
               from samples in Rgba(read, RenderChannel.Rgba)
               let output = new Memory2D<float>(samples.Span.ToArray())
               from guides in Guides(pipeline, standards, Rgba)
               from ran in cpu(state, frame, new(samples, output, guides, custom, fills))
               from written in Native.Available
                   ? IO.lift(() => RenderChannel.Pixels<float>(RenderChannel.Rgba, Pipelines.Source(write), rect, output))
                   : Calls.Of(write.CPU).Bind(target => IO.lift(() => RenderChannel.Written(target, rect, output)))
               select true;

        IO<Memory2D<float>> Rgba(PostEffectChannel channel, RenderChannel.Standard standard)
            => (Native.Available ? IO.lift(() => RenderChannel.Exact(standard, Pipelines.Source(channel), rect))
                    : Calls.Of(channel.CPU).Bind(held => IO.lift(() => RenderChannel.Exact(held, rect))))
                .Bind(samples => IO.lift(RenderChannel.Interleaved(rect.Width, [samples])));

        IO<PostEffectChannel> Filled(RenderChannel.Custom channel, Memory2D<byte> pixels)
            => from written in use(Calls.Of(() => pipeline.GetChannelForWrite(channel.Id)))
               from sent in IO.lift(() => RenderChannel.Pixels<byte>(channel, Pipelines.Source(written), rect, pixels))
               select written;
    }

    [SupportedOSPlatform("macos")]
    private IO<bool> Gpu(PostEffectPipeline pipeline, TState state, Seq<RenderChannel.Standard> standards, EffectFrame frame,
        PostEffectChannel read, PostEffectChannel write, HashMap<Guid, Memory2D<byte>> custom, HashMap<Guid, Memory2D<byte>> fills)
        => from gpu in IO.lift(_definition.Gpu)
           from source in use(IO.lift(() => Pipelines.Texture(read)))
           from target in use(IO.lift(() => Pipelines.Texture(write)))
           from guides in Guides(pipeline, standards, static (opened, _) => use(IO.lift(() => Pipelines.Texture(opened))))
           from buffer in Scopes.Acquired(gpu(state, frame, new(source, target, guides, custom, fills)))
           from completed in IO.lift(() => buffer.Traverse(Finished).As())
           select buffer.IsSome;

    [SupportedOSPlatform("macos")]
    private static Fin<Unit> Finished(IMTLCommandBuffer command) {
        using NSAutoreleasePool pool = new();
        ignore(command.Status is MTLCommandBufferStatus.NotEnqueued or MTLCommandBufferStatus.Enqueued ? fun(command.Commit)() : unit);
        command.WaitUntilCompleted();
        return Fault.Unless(command.Status is MTLCommandBufferStatus.Completed, RhinoReason.Unfinished,
            (typeof(TSelf), command.Status, Optional(command.Error).Map(static error => error.LocalizedDescription)));
    }

    private static IO<HashMap<Guid, T>> Guides<TChannel, T>(PostEffectPipeline pipeline, Seq<TChannel> channels, Func<PostEffectChannel, TChannel, IO<T>> read)
        where TChannel : RenderChannel {
        return channels.ChooseM(Opened).Map(static rows => toHashMap(rows));

        IO<Option<(Guid, T)>> Opened(TChannel channel)
            => from opened in Scopes.Acquired(Calls.Maybe(() => pipeline.GetChannelForRead(channel.Id)))
               from held in opened.Traverse(guide => read(guide, channel)).As()
               select held.Map(value => (channel.Id, value));
    }

    private IO<EffectFrame> Frame(PostEffectPipeline pipeline, Rectangle region, Func<double, IO<Unit>> report)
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
           select new EffectFrame(region, pipeline.Dimensions(), position) {
               Rendering = pipeline.IsRendering,
               MaxLuminance = pipeline.GetMaxLuminance(),
               Session = id,
               Document = document,
               Camera = camera,
               PreviousCamera = previous.Flatten(),
               Time = observed.Bind(static run => run.Job.Time),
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
                return _closed ? unit : (_result =
                    from accepted in _result
                    from valid in guard<Error>(fraction is >= 0d and <= 1d, () => Fault.Of(RhinoReason.OutOfRange, fraction))
                    let rows = (int)(fraction * height)
                    from reported in final || rows > _rows ? Reported(_rows = rows) : unit
                    select unit);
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
        (TState state, bool stored, _) = _held.Value;
        bool found = stored && string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal);
        v = found ? _definition.Encoded(state) : v;
        return found;
    }

    public sealed override bool SetParam(string param, object v)
        => v is string text && string.Equals(param, EffectList.StateParameter, StringComparison.Ordinal)
        && Session.Run(Changing(IO.lift(() => _definition.Decoded(text)))).IsSucc;

    // --- [PERSISTENCE]

    public sealed override bool ReadState(PostEffectState state)
        => Session.Run(IO.lift(() => Conversions.Present(state.TryGetValue(EffectList.StateParameter, out string text), text))
            .Bind(stored => _definition.Restored(stored).Bind(read => _held.SwapIO(held => (read, stored.IsSome, held.Rendering))))).IsSucc;

    public sealed override bool WriteState(ref PostEffectState state) {
        PostEffectState target = state;
        (TState current, bool stored, _) = _held.Value;
        return !stored || Session.Run(Calls.Accepted(() => target.SetValue(EffectList.StateParameter, _definition.Encoded(current)))).IsSucc;
    }

    public sealed override void ResetToFactoryDefaults() => ignore(Session.Run(Changing(IO.pure(_definition.Default))));

    private IO<Unit> Changing(IO<TState> next)
        => (from changing in Scopes.Acquired(IO.lift(() => BeginChange(RenderContent.ChangeContexts.Program)), _ => IO.lift(EndChange).Map(static _ => unit))
            from state in next
            from written in _held.SwapIO(held => (state, true, held.Rendering))
            from changed in IO.lift(Changed)
            select unit).Bracket();

    // --- [INTERFACE]

    public sealed override void AddUISections(PostEffectUI ui)
        => ignore(Session.Run(_definition.Sections.IterM(build => IO.lift(() => ui.AddSection(new EffectSection<TState>(this, _definition, build))))));

    public sealed override bool DisplayHelp() => Session.Run(_definition.Help.Map(static topic => topic.Show.Map(static _ => true)).IfNone(IO.pure(value: false))).IfFail(alternative: false);

    // --- [CLEANUP]

    public sealed override void Dispose(bool bDisposing) {
        EffectList.Released(this);
        base.Dispose(bDisposing);
    }
}

internal sealed class EffectSection<TState> : EtoPostEffectCollapsibleSection, ICollapsibleSection, ICollapsibleSection2, ICollapsibleSection3 where TState : notnull {
    private readonly PostEffectType _stage;
    private readonly EffectDefinition<TState> _definition;
    private readonly Func<RhinoDoc, StateSource<TState>, HostView.Section> _build;
    private Option<(HostView.Section View, HostedSection Hosted)> _built;
    private Option<ICollapsibleSectionHolder2> _holder;

    public EffectSection(PostEffect effect, EffectDefinition<TState> definition, Func<RhinoDoc, StateSource<TState>, HostView.Section> build)
        => (PostEffectId, _stage, _definition, _build) = (effect.Id, effect.PostEffectType, definition, build);

    private Option<(HostView.Section View, HostedSection Hosted)> Built => _built = _built || Resolved();

    private Option<(HostView.Section View, HostedSection Hosted)> Resolved()
        => Session.Run(IO.lift(() => Conversions.Required(
                Optional(ViewModel?.GetData(ProviderIds.RdkRendering, bForWrite: false, bAutoChangeBracket: false))
                    .Bind(static rendering => Optional(RhinoDoc.FromRuntimeSerialNumber(Pipelines.RhinoDocumentId(rendering)))),
                subject: (PostEffectId, typeof(RhinoDoc)))))
            .ToOption()
            .Map(doc => (Document: doc, View: _build(doc, State)))
            .Map(built => (built.View, new HostedSection(this, built.View.Actions, Some(Edited), () => Excluded, visible: true,
                built.View.Open(new RowScope(built.View.Identity, Some(built.Document), new CommitMode.Immediate())))));

    private HostEvent<Unit> Edited => SectionModels.DataChanged(this, ProviderIds.RdkRenderingPostEffects);

    private IO<Seq<TState>> Read => IO.lift(() => Optional(GetParameter(EffectList.StateParameter, defaultValue: null))
        .Map(value => Conversions.Cast<string>(value, PostEffectId).Bind(_definition.Decoded)).IfNone(() => _definition.Start)).Map(static held => Seq(held));

    private StateSource<TState> State
        => StateSource.Of(
            Read,
            Edited.Feed,
            commit => from values in Read
                      from next in IO.lift(values.Traverse(commit.Change).As())
                      from written in next.Head.Traverse(value => Calls.Accepted(() => SetParameter(EffectList.StateParameter, _definition.Encoded(value)))).As()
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

    void ICollapsibleSection2.OnAttachingToHolder(ICollapsibleSectionHolder2 holder) => _holder = Some(holder);

    void ICollapsibleSection2.OnAttachedToHolder(ICollapsibleSectionHolder2 holder) {
        _holder = Some(holder);
        _built.Iter(static built => built.Hosted.Visible(shown: true));
    }

    void ICollapsibleSection2.OnDetachingFromHolder(ICollapsibleSectionHolder2 holder) => _built.Iter(static built => built.Hosted.Visible(shown: false));

    void ICollapsibleSection2.OnDetachedFromHolder(ICollapsibleSectionHolder2 holder) => ReleaseHolder();

    bool ICollapsibleSection2.EnableHeaderButton(int index, bool bEnable) => _holder.Exists(holder => holder.EnableHeaderButton(this, index, bEnable));

    bool ICollapsibleSection2.ShowHeaderButton(int index, bool bShow) => _holder.Exists(holder => holder.ShowHeaderButton(this, index, bShow));

    void ICollapsibleSection3.UpdateView(uint flags) => Built.Iter(static built => built.Hosted.Reread());

    // --- [CLEANUP]

    private void ReleaseHolder() {
        Option<(HostView.Section View, HostedSection Hosted)> prior = _built;
        (_holder, _built) = (None, None);
        prior.Iter(static built => built.Hosted.Dispose());
    }

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, this).Iter(static section => section.ReleaseHolder());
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

    public static unsafe rhino_channel_source Source(PostEffectChannel channel)
        => new() { source = (void*)ChannelPointer(channel), channel = channel.Id, kind = rhino_channel_source_kind.effect };

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    public static extern nint Pointer(PostEffectPipeline pipeline);

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "get_CppPointer")]
    private static extern nint ChannelPointer(PostEffectChannel channel);

    [UnsafeAccessor(UnsafeAccessorKind.Method)]
    public static extern uint RhinoDocumentId([UnsafeAccessorType("Rhino.Render.Rendering, RhinoCommon")] object rendering);
}
