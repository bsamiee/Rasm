using System.Globalization;
using System.Text.Json.Serialization;
using Darkroom.Grading;
using Darkroom.Output;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Effects;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Viewport;
using Rasm.Skia.Editing;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino;

namespace Darkroom.Queue.Planning;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record RenderQueue(Seq<QueuedRender> Entries, OutputCapture Output) {
    private static readonly DictionaryCodec<RenderQueue> s_codec = DictionaryCodec.Json<RenderQueue>(nameof(RenderQueue), 1);
    private static readonly Seq<NamedTable> s_named = [NamedViews.Table, Snapshots.Table];

    [JsonIgnore] internal Seq<(Option<Guid> Id, RenderView View)> Sources { get; init; }
    [JsonIgnore] public Seq<RenderView> Offered => Sources.Map(static source => source.View);
    [JsonIgnore] public Seq<RenderSize> Sizes { get; init; }
    [JsonIgnore] public RenderSize DocumentSize { get; init; } = new RenderSize.Viewport();
    public QueueTarget Target { get; init; } = new QueueTarget.Here();
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    public static RenderQueue Empty { get; } = new([], OutputCapture.Default);

    internal QueuedRender Draft(RenderView view) => QueuedRender.Of(view) with { Size = DocumentSize };

    internal static HostEvent<uint> Marks { get; } = RenderingEvent.Events.Of<RenderingEvent>().Marks()
        + DocumentEvents.UndoRedone.Choose(static args => args.IsEndUndo || args.IsEndRedo ? DocumentEvents.UndoRedone.Document(args) : None)
        + NamedStates.Catalog(s_named).Marks
        + (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
            .Choose(static args => Conversions.Serial(args.View.Document));

    // --- [DOCUMENTS]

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
        => from source in RenderSettingsSource.Read(doc, static settings =>
               RenderSettingsSource.Dictionary(new RenderSettingsSource.Detached(settings)).Load(s_codec)
                   .Map(held => (Queue: held.IfNone(Empty), Size: RenderSize.Of(settings)))).OnMainThread
           from named in NamedStates.Read(doc, s_named)
           from queue in IO.lift(() => {
               RenderQueue stored = source.Queue;
               Seq<(Option<Guid> Id, RenderView View)> sources = Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.Model))
                   .Map(static view => (Id: Conversions.Present(view.ActiveViewport.Id), View: (RenderView)new RenderView.Specific(view.ActiveViewport.Name)))
                   .Strict() + named.Map(static entry => (entry.Id, View: entry.Table == NamedViews.Table
                       ? (RenderView)new RenderView.Named(entry.Name) : new RenderView.Snapshot(entry.Name)));
               return stored with {
                   Entries = stored.Entries.Map(entry => sources.Find(source => entry.SourceId.Match(Some: id => source.Id == Some(id),
                           None: () => source.View == entry.View))
                       .Map(source => entry with { View = source.View, SourceId = source.Id }).IfNone(entry)).Strict(),
                   Sources = [(None, new RenderView.Active()), .. sources],
                   Sizes = RenderSize.Offered(doc.CustomRenderSizes),
                   DocumentSize = source.Size,
               };
           }).OnMainThread
           select queue;

    public static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationProperties.CaptureTypes kind, QueuedRender draft)
        => from found in AnimationSequence.Read(doc, Some(kind))
           from sequence in IO.lift(() => found.ToFin(Fault.Of(DarkroomReason.NoAnimation, doc.Name))).OnMainThread
           from added in AddedAnimation(doc, sequence, draft)
           select added;

    internal static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationSequence sequence, QueuedRender draft)
        => from source in IO.pure(sequence.ViewportName.Map<RenderView>(static name => new RenderView.Specific(name)).IfNone(draft.View))
           from id in QueuedRender.Identify(doc, source)
           let entry = draft with { View = source, SourceId = id }
           let series = new AnimationSeries(sequence)
           from opening in series.Moves && source is RenderView.Active or RenderView.Specific
               ? entry.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from added in Add(doc, entry with { Series = Some(series with { Opening = opening }) })
           select added;

    internal static IO<QueuedRender> Add(RhinoDoc doc, QueuedRender entry)
        => from added in Of(doc).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry)))
           from current in Read(doc)
           select current.Equivalent(entry).IfNone(entry);

    // --- [EDITS]

    internal Option<QueuedRender> Equivalent(QueuedRender entry) => Entries.Find(held => held.Id == entry.Id || (held.RenderIdentity() with { Id = entry.Id, Active = entry.Active }) == entry.RenderIdentity());

    public RenderQueue Added(params Seq<QueuedRender> entries)
        => entries.Fold(this, static (queue, entry) => queue.Equivalent(entry).IsSome ? queue : queue with { Entries = queue.Entries.Add(entry) });

    public RenderQueue Duplicated(Guid id)
        => Entries.Find(entry => entry.Id == id).Map(entry => {
            string name = Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{entry.Label} {number}"))
                .Prepend(DarkroomWords.Write(LocalText.Culture, "Views.Copy", ("view", entry.Label)))
                .First(label => !Entries.Exists(other => string.Equals(other.Label, label, StringComparison.OrdinalIgnoreCase)));
            QueuedRender copy = entry with { Id = Guid.CreateVersion7(), Name = Some(name) };
            return this with { Entries = Entries.Bind(held => held.Id == id ? Seq(held, copy) : Seq(held)) };
        }).IfNone(this);

    public RenderQueue Replaced(QueuedRender entry)
        => this with { Entries = Entries.Map(held => held.Id == entry.Id ? entry : held) };

    public RenderQueue Removed(params Seq<Guid> entries) {
        HashSet<Guid> removed = toHashSet(entries);
        return this with { Entries = Entries.Filter(held => !removed.Contains(held.Id)) };
    }
}
