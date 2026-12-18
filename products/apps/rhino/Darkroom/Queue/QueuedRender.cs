using System.Globalization;
using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Clay([property: Range(0f, 1f)] float Albedo = 0.8f, [property: Range(0f, 1f)] float Roughness = 0.5f) {
    public static Guid Provider { get; } = new(0x1E61FAC0, 0xCB0C, 0x4245, 0xA2, 0x99, 0x03, 0x46, 0x4E, 0x5F, 0x6E, 0xDC);

    public MaterialOverride Material => MaterialOverride.Clay(Provider, Albedo, Roughness);
}

internal sealed record Series(AnimationSequence Sequence, [property: Range(1d, 240d)] double Rate = 24d) {
    public Option<CameraView> Opening { get; init; }

    internal Duration Duration => NodaTime.Duration.FromSeconds(Count / Rate);

    internal bool Moves => Sequence.Kind is not AnimationKind.Sun;

    public int Count => Sequence.Kind is AnimationKind.Sun sun ? sun.Window.Frames.Count : Sequence.Frames;

    public Option<SunWindow> Sun => Sequence.Kind is AnimationKind.Sun sun ? Some(sun.Window) : None;

    public Series Sunned(SunWindow window)
        => Sequence.Kind is AnimationKind.Sun sun
            ? this with { Sequence = Sequence with { Kind = sun with { Window = window } } }
            : this;
}

internal closed record CameraFraming {
    internal sealed record FieldOfView(double Radians) : CameraFraming;

    internal sealed record Width(double Extent, LengthUnit Unit) : CameraFraming;

    internal bool Fits(CameraView camera) => (this is Width) == (camera.Pose.Lens is CameraLens.Parallel);

    internal Fin<CameraView> Apply(CameraView camera)
        => this switch {
            FieldOfView field => camera.WithHorizontalFieldOfView(field.Radians),
            Width width => camera.WithHorizontalWidth(width.Extent * LengthUnit.Scale(width.Unit, camera.Unit)),
        };
}

internal sealed record QueuedRender([property: Key] Guid Id, RenderView View) : IDomains<QueuedRender> {
    public static Seq<DomainRule<QueuedRender>> Domains { get; } = [DomainRule.Of(static (QueuedRender entry) => entry.Overscan, static _ => Scale.Percent)];

    public Option<string> Name { get; init; }
    public Option<Guid> Look { get; init; }
    public bool Active { get; init; } = true;
    public RenderSize Size { get; init; } = new RenderSize.Viewport();
    [JsonIgnore]
    public Option<double> PrintDensity => Size is RenderSize.Fixed fixedSize
        ? fixedSize.Print.Map(static print => print.Density).Filter(static density => density is > 0d and < double.PositiveInfinity) : None;
    public RenderRegion Region { get; init; } = new RenderRegion.Full();
    public double Overscan { get; init; }
    public Option<Clay> Clay { get; init; }
    public Option<Series> Series { get; init; }
    public Option<CameraFraming> Framing { get; init; }
    public Option<Guid> SourceId { get; init; }

    public int Frames => Series.Map(static series => series.Count).IfNone(1);

    internal Option<CameraView> Opening => Series.Filter(static series => series.Moves).Bind(static series => series.Opening);

    internal IO<CameraView> Camera(RhinoDoc doc)
        => from camera in Opening.Match(Some: IO.pure, None: () => SourceCamera(doc))
           from framed in IO.lift(Framed(camera))
           select framed;

    internal IO<CameraView> SourceCamera(RhinoDoc doc)
        => (View switch {
            RenderView.Named named => (CameraSource)new CameraSource.Named(named.View) { Identity = SourceId },
            RenderView.Specific => SourceId.Map<CameraSource>(id => new CameraSource.Port(new ViewportTarget.Id(id)))
                .IfNone(() => new CameraSource.Rendered(Some(View))),
            RenderView.Active or RenderView.Snapshot => new CameraSource.Rendered(Some(View)),
        }).Read(doc);

    private Fin<CameraView> Framed(CameraView camera)
        => Framing.Filter(framing => framing.Fits(camera))
            .Map(framing => OutputCamera(camera).Bind(framing.Apply)).IfNone(() => Fin.Succ(camera));

    internal IO<CameraView> Camera(RhinoDoc doc, int moment)
        => from opening in Camera(doc)
           from camera in Series.Filter(static series => series.Moves).Map(series =>
               Track(doc, series, opening).Bind(track => IO.lift(track.Frame(moment)))).IfNone(() => IO.pure(opening))
           from sized in IO.lift(OutputCamera(camera))
           select sized;

    internal Fin<CameraView> OutputCamera(CameraView camera)
        => Size is RenderSize.Fixed fixedSize ? camera.Sized(fixedSize.Pixels) : camera;

    internal IO<CameraTrack> Track(RhinoDoc doc, Series series, CameraView opening)
        => from origin in IO.lift(series.Opening.Map(Framed).IfNone(() => Fin.Succ(opening)))
           from track in series.Sequence.Resolve(doc, origin)
           select series.Sequence.Kind is AnimationKind.Keyframes && Framing.IsSome ? track.Map(Framed) : track;

    internal IO<Seq<RenderMoment>> Moments(RhinoDoc doc, Option<CameraView> opening = default)
        => Series.Match(
            Some: series => series.Moves
                ? opening.Match(Some: IO.pure, None: () => Camera(doc)).Bind(camera => Track(doc, series, camera))
                    .Bind(track => IO.lift(RenderMoment.Of(track.Map(OutputCamera), series.Rate)))
                : RenderMoment.Of(doc, series.Sequence, series.Rate),
            None: static () => IO.pure(Seq<RenderMoment>()));

    internal IO<(RenderMoment Moment, Option<CameraView> Previous)> PreviewMoment(RhinoDoc doc, int index, Option<CameraView> opening)
        => Series.Match(
            Some: series => series.Moves ?
                from camera in opening.Match(Some: IO.pure, None: () => Camera(doc))
                from track in Track(doc, series, camera)
                let sized = track.Map(OutputCamera)
                from frames in IO.lift((sized.Frame(index), sized.Frame(int.Max(0, index - 1))).Apply(static (frame, previous) => (frame, previous)).As())
                from number in IO.lift(SequenceNumber.From(index))
                from valid in IO.lift(Fault.Unless(series.Rate is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, series.Rate))
                select (new RenderMoment(Some(number), Some(NodaTime.Duration.FromSeconds(index / series.Rate))) { Camera = Some(frames.frame) }, Some(frames.previous))
                : from moments in RenderMoment.Of(doc, series.Sequence, series.Rate)
                  from selected in IO.lift(moments.At(index).ToFin(Fault.Of(RhinoReason.OutOfRange, index)))
                  select (selected, Option<CameraView>.None),
            None: () => IO.pure((new RenderMoment(None, None), Option<CameraView>.None)));

    internal IO<RenderJob> JobFor(RhinoDoc doc)
        => from source in Source(doc)
           let resolved = this with { SourceId = None, View = source }
           from camera in Framing.IsSome ? resolved.Camera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           select resolved.Job with { Camera = camera };

    internal IO<RenderView> Source(RhinoDoc doc)
        => SourceId.Match(Some: id => View switch {
            RenderView.Named named => NamedViews.Read(doc, id, named.View, static row => IO.pure<RenderView>(new RenderView.Named(row.Name))),
            RenderView.Specific => Viewports.With(doc, new ViewportTarget.Id(id), static row => IO.pure<RenderView>(new RenderView.Specific(row.Viewport.Name))).OnMainThread,
            RenderView.Active or RenderView.Snapshot => IO.pure(View),
        }, None: () => IO.pure(View));

    internal static IO<Option<Guid>> Identify(RhinoDoc doc, RenderView source)
        => (source switch {
            RenderView.Named named => NamedViews.Read(doc, named.View, static view => IO.pure(Conversions.Present(view.NamedViewId))),
            RenderView.Specific => Viewports.With(doc, source.Target, static view => IO.pure(Conversions.Present(view.Viewport.Id))),
            RenderView.Active or RenderView.Snapshot => IO.pure(Option<Guid>.None),
        }).OnMainThread;

    public RenderJob Job
        => new() {
            View = Some(View),
            Size = Some(Size),
            Start = (Region, Size) switch {
                (RenderRegion.Full, _) => new RenderStart.Full(),
                (RenderRegion.Share crop, RenderSize.Fixed) => new RenderStart.Region(View.Target, crop, RegionOutput.Enlarged),
                (RenderRegion.Action or RenderRegion.Title or RenderRegion.Share or RenderRegion.Pixels, _) => new RenderStart.Region(View.Target, Region),
            },
            Overscan = Overscan,
            Settings = [ChannelRequest.Including(GradedFrame.CaptureChannels)],
            Material = Clay.Map(static clay => clay.Material),
        };

    public string Label
        => Name.IfNone(() => View switch {
            RenderView.Active => nameof(RenderView.Active),
            RenderView.Specific { Viewport: var name } => name,
            RenderView.Named { View: var name } => name,
            RenderView.Snapshot { State: var name } => name,
        });

    public Fin<EffectChain> Stack(LookLibrary looks, EffectChain documentStack) => looks.Resolve(Look, documentStack);

    public Option<string> LookName(LookLibrary looks, Option<Guid> activeLook, EffectChain documentStack)
        => (Look.Bind(looks.Find) || activeLook.Bind(looks.Find)).Map(static look => look.Name)
            || looks.Matching(documentStack).Map(static look => look.Name);

    public static QueuedRender Of(RenderView view) => new(Guid.CreateVersion7(), view);
}

internal sealed record RenderQueue(Seq<QueuedRender> Entries, OutputCapture Output) {

    // --- [STATE]

    private static readonly DictionaryCodec<RenderQueue> s_codec = DictionaryCodec.Json<RenderQueue>(nameof(RenderQueue), 1);
    private static readonly Seq<(NamedTable Table, Func<string, RenderView> View)> s_named = [
        (NamedViews.Table, static name => new RenderView.Named(name)),
        (Snapshots.Table, static name => new RenderView.Snapshot(name)),
    ];

    [JsonIgnore] internal Seq<(Option<Guid> Id, RenderView View)> Sources { get; init; }
    [JsonIgnore] public Seq<RenderView> Offered => Sources.Map(static source => source.View);
    [JsonIgnore] public Seq<RenderSize> Sizes { get; init; }
    [JsonIgnore] public RenderSize DocumentSize { get; init; } = new RenderSize.Viewport();
    public QueueTarget Target { get; init; } = new QueueTarget.Here();
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    public static RenderQueue Empty { get; } = new([], OutputCapture.Default);

    internal static HostEvent<uint> Marks { get; } = RenderingEvent.Events.Of<RenderingEvent>().Marks()
        + DocumentEvents.UndoRedone.Choose(static args => args.IsEndUndo || args.IsEndRedo ? DocumentEvents.UndoRedone.Document(args) : None)
        + NamedStates.Catalog(s_named.Map(static row => row.Table)).Marks
        + (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
            .Choose(static args => Conversions.Serial(args.View.Document));

    public static StateSource<RenderQueue> Of(RhinoDoc doc)
        => new(
            Read(doc).Map(static queue => Seq(queue)),
            Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).Feed,
            commit =>
                from held in Read(doc)
                from next in IO.lift(commit.Change(held))
                from label in held.Output == next.Output
                    ? IO.pure(DarkroomWords.Undo(held, next, None, commit.Name))
                    : EffectList.State<DarkroomEffect, EffectChain>(doc).Map(stack => DarkroomWords.Undo(held, next, Some(stack), commit.Name))
                from committed in Commits.Commit(doc, label, RenderSettingsSource.Dictionary(doc).Save(s_codec, next), echo: true)
                select unit);

    internal static IO<bool> Contains(RhinoDoc doc, Guid entry)
        => RenderSettingsSource.Dictionary(doc).Load(s_codec).Map(held => held.Exists(queue => queue.Entries.Exists(row => row.Id == entry)));

    public static IO<RenderQueue> Read(RhinoDoc doc)
        => from held in RenderSettingsSource.Dictionary(doc).Load(s_codec)
           from size in RenderSettingsSource.Read(doc, static settings => IO.lift(() => RenderSize.Of(settings))).OnMainThread
           from named in s_named.MapM(row => NamedStates.Read(doc, [row.Table]).Map(entries => entries.Map(entry => (entry.Id, View: row.View(entry.Name)))))
           from queue in IO.lift(() => {
               RenderQueue stored = held.IfNone(Empty);
               Seq<(Option<Guid> Id, RenderView View)> sources = Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.Model))
                   .Map(static view => (Conversions.Present(view.ActiveViewport.Id), (RenderView)new RenderView.Specific(view.ActiveViewport.Name))).Strict() + named.Flatten();
               return stored with {
                   Entries = stored.Entries.Map(entry => sources.Find(source => entry.SourceId.Match(Some: id => source.Id == Some(id),
                           None: () => source.View == entry.View))
                       .Map(source => entry with { View = source.View, SourceId = source.Id }).IfNone(entry)).Strict(),
                   Sources = [(None, new RenderView.Active()), .. sources],
                   Sizes = RenderSize.Offered(doc.CustomRenderSizes),
                   DocumentSize = size,
               };
           }).OnMainThread
           select queue;

    public static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationProperties.CaptureTypes kind, QueuedRender draft)
        => from found in AnimationSequence.Read(doc, Some(kind))
           from sequence in IO.lift(() => found.ToFin(Fault.Of(DarkroomReason.NoAnimation, doc.Name))).OnMainThread
           from added in AddedAnimation(doc, sequence, draft)
           select added;

    internal static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationSequence sequence, QueuedRender draft)
        => from source in IO.pure(string.IsNullOrWhiteSpace(sequence.ViewportName) ? draft.View : new RenderView.Specific(sequence.ViewportName))
           from id in QueuedRender.Identify(doc, source)
           let entry = draft with { View = source, SourceId = id }
           let series = new Series(sequence)
           from opening in series.Moves && source is RenderView.Active or RenderView.Specific
               ? entry.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from added in Add(doc, entry with { Series = Some(series with { Opening = opening }) })
           select added;

    internal static IO<QueuedRender> Add(RhinoDoc doc, QueuedRender entry)
        => from added in Of(doc).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry)))
           from current in Read(doc)
           select current.Equivalent(entry).IfNone(entry);

    // --- [EDITS]

    internal Option<QueuedRender> Equivalent(QueuedRender entry) => Entries.Find(held => held.Id == entry.Id || (held with { Id = entry.Id, Active = entry.Active }) == entry);

    public RenderQueue Added(params Seq<QueuedRender> entries)
        => entries.Fold(this, static (queue, entry) => queue.Equivalent(entry).IsSome switch {
            true => queue,
            false => queue with { Entries = queue.Entries.Add(entry) },
        });

    public RenderQueue Duplicated(Guid id)
        => Entries.Find(entry => entry.Id == id).Map(entry => {
            string name = Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{entry.Label} {number}"))
                .First(label => !Entries.Exists(other => string.Equals(other.Label, label, StringComparison.OrdinalIgnoreCase)));
            QueuedRender copy = entry with { Id = Guid.CreateVersion7(), Name = Some(name) };
            return this with { Entries = Entries.Bind(held => held.Id == id ? Seq(held, copy) : Seq(held)) };
        }).IfNone(this);

    public RenderQueue Replaced(QueuedRender entry)
        => this with {
            Entries = Entries.Map(held => (held.Id == entry.Id) switch {
                true => entry,
                false => held,
            }),
        };

    public RenderQueue Removed(params Seq<Guid> entries) => this with { Entries = Entries.Filter(held => !entries.Exists(id => id == held.Id)) };
}
