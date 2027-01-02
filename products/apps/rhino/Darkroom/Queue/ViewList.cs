using System.Globalization;
using System.Text.Json.Serialization;
using Darkroom.Grading;
using Darkroom.Output;
using NodaTime;
using Rasm.Editing;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Viewport;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Storage.Serialization;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;

namespace Darkroom.Queue;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ViewList(Seq<QueuedRender> Entries, OutputCapture Output) {
    private static readonly DictionaryCodec<ViewList> s_codec = DictionaryCodec.Json<ViewList>("RenderQueue", 1);
    private static readonly ReadModel<Seq<NamedState>> s_named = NamedTable.Catalog(NamedViewState.Table, SnapshotState.Table);

    public static ViewList Empty { get; } = new([], OutputCapture.Default);

    internal static HostEvent<uint> Marks { get; } = RenderEvents.SettingsChanged.Marks() + RenderEvents.RhinoSettingsChanged.Marks()
        + RenderEvents.PostEffectSettingsChanged.Marks() + RenderEvents.TextureMappingsChanged.Marks() + RenderEvents.Finished.Marks()
        + DocumentEvents.UndoRedone.Choose(static change => Conversions.Present(change.Stepped, change.DocumentSerialNumber))
        + s_named.Marks
        + (HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
            + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler))
            .Choose(static args => Conversions.Serial(args.View.Document));

    [JsonIgnore] internal Seq<(Option<Guid> Id, RenderView View)> Sources { get; init; }
    [JsonIgnore] public Seq<RenderSize> Sizes { get; init; }
    [JsonIgnore] public RenderSize DocumentSize { get; init; } = new();
    public QueueTarget Target { get; init; } = new QueueTarget.Here();
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    [JsonIgnore] public Seq<RenderView> Offered => Sources.Map(static source => source.View);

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

    internal static IO<QueuedRender> AddedAnimation(RhinoDoc doc, AnimationSequence sequence, QueuedRender draft) {
        RenderView source = sequence.ViewportName.Map(static name => RenderView.Viewport(name)).IfNone(draft.View);
        AnimationSeries series = new(sequence);
        return from id in QueuedRender.Identify(doc, source)
               let entry = draft with { View = source, SourceId = id }
               from opening in series.Moves && source.Source is RenderSettings.RenderingSources.ActiveViewport or RenderSettings.RenderingSources.SpecificViewport
                   ? entry.SourceCamera(doc).Map(Some) : IO.pure(Option<CameraView>.None)
               from added in Add(doc, entry with { Series = Some(series with { Opening = opening }) })
               select added;
    }

    internal static IO<QueuedRender> Add(RhinoDoc doc, QueuedRender entry)
        => from added in Of(doc).Write(Addition(entry, LocalText.Culture))
           from current in Read(doc)
           select current.Equivalent(entry).IfNone(entry);

    internal IO<Unit> Include(RhinoDoc doc, QueuedRender entry, CultureInfo culture)
        => when(Find(entry.Id).IsNone, Of(doc).Write(Addition(entry, culture))).As();

    private static Commit<ViewList> Addition(QueuedRender entry, CultureInfo culture)
        => new(Wording.Write(culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry));

    internal static IO<Option<QueuedRender>> Find(RhinoDoc doc, Guid id)
        => RenderSettingsSource.Dictionary(doc).Load(s_codec).Map(held => held.Bind(queue => queue.Find(id)));

    // --- [ENTRIES]

    internal Option<QueuedRender> Find(Guid id) => Entries.Find(entry => entry.Id == id);

    public ViewList Added(params Seq<QueuedRender> entries)
        => entries.Fold(this, static (queue, entry) => queue.Equivalent(entry).IsSome ? queue : queue with { Entries = queue.Entries.Add(entry) });

    public ViewList Duplicated(Guid id)
        => Find(id).Map(entry => Inserted(id, entry with { Name = Some(Wording.Write(LocalText.Culture, "Views.Copy", ("view", entry.Label))) })).IfNone(this);

    public ViewList Inserted(Guid after, params Seq<QueuedRender> copies)
        => Find(after).Map(source => {
            FrozenSet<string> names = Entries.Select(static entry => entry.Label).ToFrozenSet(StringComparer.OrdinalIgnoreCase);
            Seq<QueuedRender> added = copies.Fold(Seq<QueuedRender>(), (held, copy) => held.Add(copy with {
                Id = Guid.CreateVersion7(),
                Name = Some(copy.Label.Unused(label => names.Contains(label) || held.Exists(other => string.Equals(other.Label, label, StringComparison.OrdinalIgnoreCase)), source.Label)),
            }));
            return this with { Entries = Entries.Bind(held => held.Id == after ? held.Cons(added) : Seq(held)).Strict() };
        }).IfNone(this);

    public ViewList Replaced(QueuedRender entry)
        => this with { Entries = Entries.Map(held => held.Id == entry.Id ? entry : held) };

    public ViewList Removed(params Seq<Guid> entries) {
        HashSet<Guid> removed = toHashSet(entries);
        return this with { Entries = Entries.Filter(held => !removed.Contains(held.Id)) };
    }

    internal QueuedRender Draft(RenderView view) => QueuedRender.Of(view) with { Size = DocumentSize };

    internal Option<QueuedRender> Equivalent(QueuedRender entry) {
        QueuedRender requested = entry.RenderIdentity();
        return Entries.Find(held => held.Id == requested.Id || (held.RenderIdentity() with { Id = requested.Id, Active = requested.Active }) == requested);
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

internal sealed record ViewWork(Guid Run, QueuedRender Entry, Option<EncodedBytes> Grade, OutputCapture Output) {
    private static readonly StoreCodec<ViewWork> s_codec = RhinoJson.Info<ViewWork>();
    private static readonly StoreCodec<DocumentStamp> s_stamp = RhinoJson.Info<DocumentStamp>();

    internal static StoreCodec<EffectChain> Effects { get; } = EffectCatalog.Standard.Info;
    internal static StoreCodec<CameraView> Cameras { get; } = RhinoJson.Info<CameraView>();

    public Option<FilePath> Document { get; init; }
    public Option<LocalDate> Date { get; init; }

    internal ViewSet Alone => new([Entry], Output) { Document = Document, Date = Date, Grades = toHashMap(Grade.Map(held => (Entry.Id, held)).ToSeq()) };

    internal ViewWork Frozen(Option<ViewFrames> kept) => Grade.IsSome ? this : this with { Grade = kept.Bind(static frames => frames.Grade) };

    internal static string Name(FileOutput file, Option<FilePath> document)
        => file.Convention.IfNone(OutputConvention.Default).Join(file.Stem.Of(document).ToSeq() + file.Scope);

    internal Fin<string> Key(DocumentStamp stamp, CameraView camera, Option<FileOutput> files, Seq<string> caption)
        => from work in s_codec.Encode(this with {
            Run = Guid.Empty,
            Entry = Entry.RenderIdentity() with { Name = None },
            Date = None,
            Output = Output.Delivers ? Output : OutputCapture.Default,
        })
           from model in s_stamp.Encode(stamp)
           from view in Cameras.Encode(camera)
           select ContentKeys.Of(nameof(ViewWork), hash => hash.Bytes(work.Bytes.Span).Bytes(model.Bytes.Span).Bytes(view.Bytes.Span)
               .Optional(files, (held, output) => held.Text(Name(output, Document)))
               .Rows(Output.Delivers && Output.Proof.IsSome ? caption : [], static (held, text) => held.Text(text))).Id.ToString("N");
}

internal sealed record ViewFrames(HashMap<int, KeptGeneration> Frames) {
    internal static ViewFrames Empty { get; } = new([]);

    public Option<EncodedBytes> Grade { get; init; }
    public HashMap<int, Seq<string>> Omissions { get; init; }

    internal ViewFrames With(KeptGeneration frame) => this with { Frames = Frames.AddOrUpdate(frame.Moment.To(), frame), Omissions = Omissions.Remove(frame.Moment.To()) };

    internal ViewFrames Without(SequenceNumber frame, string reason)
        => this with { Omissions = Omissions.AddOrUpdate(frame.To(), held => held.Add(reason).Distinct().Strict(), [reason]) };
}
