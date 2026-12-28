using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Serialization;
using Darkroom.Grading;
using Darkroom.Output;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewList(Seq<QueuedRender> Entries, OutputCapture Output) {
    private static readonly DictionaryCodec<ViewList> s_codec = DictionaryCodec.Json<ViewList>("RenderQueue", 1);
    private static readonly ReadModel<Seq<NamedState>> s_named = NamedTable.Catalog(NamedViewState.Table, SnapshotState.Table);

    [JsonIgnore] internal Seq<(Option<Guid> Id, RenderView View)> Sources { get; init; }
    [JsonIgnore] public Seq<RenderView> Offered => Sources.Map(static source => source.View);
    [JsonIgnore] public Seq<RenderSize> Sizes { get; init; }
    [JsonIgnore] public RenderSize DocumentSize { get; init; } = new();
    public QueueTarget Target { get; init; } = new QueueTarget.Here();
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    public static ViewList Empty { get; } = new([], OutputCapture.Default);

    internal QueuedRender Draft(RenderView view) => QueuedRender.Of(view) with { Size = DocumentSize };

    internal static HostEvent<uint> Marks { get; } = RenderEvents.SettingsChanged.Marks() + RenderEvents.RhinoSettingsChanged.Marks()
        + RenderEvents.PostEffectSettingsChanged.Marks() + RenderEvents.TextureMappingsChanged.Marks() + RenderEvents.Finished.Marks()
        + DocumentEvents.UndoRedone.Choose(static change => Conversions.Present(change.Stepped, change.DocumentSerialNumber))
        + s_named.Marks
        + (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
            .Choose(static args => Conversions.Serial(args.View.Document));

    // --- [DOCUMENTS]

    public static StateSource<ViewList> Of(RhinoDoc doc)
        => StateSource.Of(
            Read(doc),
            Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit)).Feed,
            commit =>
                from held in Read(doc)
                from next in IO.lift(commit.Change(held))
                from label in held.Output == next.Output
                    ? IO.pure(Wording.Undo(held, next, None, commit.Name))
                    : EffectList.State<GradeEffect, EffectChain>(doc).Map(stack => Wording.Undo(held, next, Some(stack), commit.Name))
                from committed in Commits.Commit(doc, label, RenderSettingsSource.Dictionary(doc).Save(s_codec, next), echo: true)
                select unit);

    internal static IO<bool> Contains(RhinoDoc doc, Guid entry)
        => RenderSettingsSource.Dictionary(doc).Load(s_codec).Map(held => held.Exists(queue => queue.Entries.Exists(row => row.Id == entry)));

    internal static IO<Option<double>> Rate(RhinoDoc doc, Guid entry)
        => RenderSettingsSource.Dictionary(doc).Load(s_codec)
            .Map(held => held.Bind(queue => queue.Entries.Find(row => row.Id == entry)).Bind(static row => row.Series).Map(static series => series.Rate));

    public static IO<ViewList> Read(RhinoDoc doc)
        => from source in RenderSettingsSource.Read(doc, static settings =>
               RenderSettingsSource.Dictionary(settings).Load(s_codec)
                   .Map(held => (Queue: held.IfNone(Empty), Size: RenderSize.Of(settings)))).OnMainThread
           from named in s_named.Read(doc)
           from queue in IO.lift(() => {
               ViewList stored = source.Queue;
               Seq<(Option<Guid> Id, RenderView View)> sources = Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.Model))
                   .Map(static view => (Id: Conversions.Present(view.ActiveViewport.Id), View: RenderView.Viewport(view.ActiveViewport.Name)))
                   .Strict() + named.Map(static state => (state.Id, View: state is SnapshotState
                       ? RenderView.Snapshot(state.Name) : RenderView.Named(state.Name)));
               return stored with {
                   Entries = stored.Entries.Map(entry => sources.Find(source => entry.SourceId.Match(Some: id => source.Id == Some(id),
                           None: () => source.View == entry.View))
                       .Map(source => entry with { View = source.View, SourceId = source.Id }).IfNone(entry)).Strict(),
                   Sources = [(None, RenderView.Active), .. sources],
                   Sizes = RenderSize.Offered(doc.CustomRenderSizes),
                   DocumentSize = source.Size,
               };
           }).OnMainThread
           select queue;

    public static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationProperties.CaptureTypes kind, QueuedRender draft)
        => from found in AnimationSequence.Read(doc, Some(kind))
           from sequence in IO.lift(() => found.ToFin(Fault.Of(FinishingReason.NoAnimation, doc.Name))).OnMainThread
           from added in AddedAnimation(doc, sequence, draft)
           select added;

    internal static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationSequence sequence, QueuedRender draft)
        => from source in IO.pure(sequence.ViewportName.Map<RenderView>(static name => RenderView.Viewport(name)).IfNone(draft.View))
           from id in QueuedRender.Identify(doc, source)
           let entry = draft with { View = source, SourceId = id }
           let series = new AnimationSeries(sequence)
           from opening in series.Moves && source.Source is RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SpecificViewport
               ? entry.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
           from added in Add(doc, entry with { Series = Some(series with { Opening = opening }) })
           select added;

    internal static IO<QueuedRender> Add(RhinoDoc doc, QueuedRender entry)
        => from added in Of(doc).Write(new Commit<ViewList>(Wording.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry)))
           from current in Read(doc)
           select current.Equivalent(entry).IfNone(entry);

    // --- [EDITS]

    internal Option<QueuedRender> Equivalent(QueuedRender entry) => Entries.Find(held => held.Id == entry.Id || (held.RenderIdentity() with { Id = entry.Id, Active = entry.Active }) == entry.RenderIdentity());

    public ViewList Added(params Seq<QueuedRender> entries)
        => entries.Fold(this, static (queue, entry) => queue.Equivalent(entry).IsSome ? queue : queue with { Entries = queue.Entries.Add(entry) });

    public ViewList Duplicated(Guid id)
        => Entries.Find(entry => entry.Id == id).Map(entry => Inserted(id, entry with { Name = Some(Wording.Write(LocalText.Culture, "Views.Copy", ("view", entry.Label))) })).IfNone(this);

    public ViewList Inserted(Guid after, params Seq<QueuedRender> copies)
        => Entries.Find(entry => entry.Id == after).Map(source => {
            Seq<QueuedRender> added = copies.Fold(Seq<QueuedRender>(), (held, copy) => held.Add(copy with { Id = Guid.CreateVersion7(), Name = Some(Unused(copy.Label, source.Label, Entries + held)) }));
            return this with { Entries = Entries.Bind(held => held.Id == after ? held.Cons(added) : Seq(held)).Strict() };
        }).IfNone(this);

    private static string Unused(string wished, string basis, Seq<QueuedRender> taken)
        => Enumerable.InfiniteSequence(2, 1).Select(number => string.Create(CultureInfo.InvariantCulture, $"{basis} {number}")).Prepend(wished)
            .First(label => !taken.Exists(other => string.Equals(other.Label, label, StringComparison.OrdinalIgnoreCase)));

    public ViewList Replaced(QueuedRender entry)
        => this with { Entries = Entries.Map(held => held.Id == entry.Id ? entry : held) };

    public ViewList Removed(params Seq<Guid> entries) {
        HashSet<Guid> removed = toHashSet(entries);
        return this with { Entries = Entries.Filter(held => !removed.Contains(held.Id)) };
    }
}

internal sealed record ViewSet(Seq<QueuedRender> Entries, OutputCapture Output) {
    public Option<FilePath> Document { get; init; }
    public Option<LocalDate> Date { get; init; }
    public HashMap<Guid, EncodedBytes> Grades { get; init; }
    public HashMap<Guid, HashSet<SequenceNumber>> Saved { get; init; }

    public static IO<ViewSet> Of(RhinoDoc doc, ViewList queue)
        => IO.lift(() => new ViewSet(queue.Entries.Filter(static entry => entry.Active).Strict(),
            queue.Output with { Delivers = queue.Output.Delivers || queue.Target is QueueTarget.JobFile }) {
            Document = doc.SavedFile,
            Date = Some(DarkroomPlugIn.Today),
        }).OnMainThread;
}

[Description("One view as it is queued. Its look is the one it had then, or none where that could not be read")]
internal sealed record ViewWork(Guid Run, QueuedRender Entry, Option<EncodedBytes> Grade, OutputCapture Output) {
    private static readonly StoreCodec<EffectChain> s_effects = EffectCatalog.Standard.Info;
    private static readonly StoreCodec<ViewWork> s_codec = RhinoJson.Info<ViewWork>();
    private static readonly StoreCodec<DocumentStamp> s_stamp = RhinoJson.Info<DocumentStamp>();

    public Option<FilePath> Document { get; init; }
    public Option<LocalDate> Date { get; init; }

    internal ViewSet Alone => new([Entry], Output) { Document = Document, Date = Date, Grades = toHashMap(Grade.Map(held => (Entry.Id, held)).ToSeq()) };

    internal Fin<string> Key(DocumentStamp stamp)
        => from work in s_codec.Encode(this with { Run = Guid.Empty, Entry = Entry.RenderIdentity(), Date = None })
           from model in s_stamp.Encode(stamp)
           select ContentKeys.Of(nameof(ViewWork), hash => {
               ContentKeys.Bytes(hash, work.Bytes.Span);
               return ContentKeys.Bytes(hash, model.Bytes.Span);
           }).Id.ToString("N");

    internal static Fin<EncodedBytes> Encoded(EffectChain grade) => s_effects.Encode(grade);

    internal static Fin<EffectChain> Decoded(EncodedBytes grade) => s_effects.Decode(grade);
}

internal sealed record ViewFrames(HashMap<int, KeptGeneration> Frames) {
    [Description("The look it rendered with, where the view was queued without one")]
    public Option<EncodedBytes> Grade { get; init; }

    [Description("Why effects were left out of a frame, for each frame that lacks one")]
    public HashMap<int, Seq<string>> Omissions { get; init; }

    internal ViewFrames With(KeptGeneration frame) => this with { Frames = Frames.AddOrUpdate(frame.Moment.To(), frame), Omissions = Omissions.Remove(frame.Moment.To()) };

    internal ViewFrames Without(SequenceNumber frame, string reason)
        => this with { Omissions = Omissions.AddOrUpdate(frame.To(), held => held.Add(reason).Distinct().Strict(), [reason]) };
}
