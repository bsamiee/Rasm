using System.Globalization;
using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Darkroom.Looks;
using Darkroom.Output;
using NodaTime;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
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
    public int Count
        => Sequence.Kind switch {
            AnimationKind.Sun { Window.Frames.Count: var count } => count,
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough => Sequence.Frames,
        };

    public Option<SunWindow> Sun
        => Sequence.Kind switch {
            AnimationKind.Sun { Window: var window } => Some(window),
            AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough => None,
        };

    public Series Sunned(SunWindow window)
        => this with {
            Sequence = Sequence with {
                Kind = Sequence.Kind switch {
                    AnimationKind.Sun sun => sun with { Window = window },
                    AnimationKind.Turntable or AnimationKind.CameraAndTarget or AnimationKind.Flythrough => Sequence.Kind,
                },
            },
        };
}

internal sealed record QueuedRender([property: Key] Guid Id, RenderView View) : IDomains<QueuedRender> {
    public static Seq<DomainRule<QueuedRender>> Domains { get; } = [DomainRule.Of(static (QueuedRender entry) => entry.Overscan, static _ => Scale.Percent)];

    public Option<string> Name { get; init; }
    public Option<Guid> Look { get; init; }
    public bool Active { get; init; } = true;
    public RenderSize Size { get; init; } = new RenderSize.Viewport();
    public RenderRegion Region { get; init; } = new RenderRegion.Full();
    public double Overscan { get; init; }
    public Option<Clay> Clay { get; init; }
    public Option<Series> Series { get; init; }

    public int Frames => Series.Map(static series => series.Count).IfNone(1);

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
            Settings = [ChannelRequest.Including(toSeq(GuideRole.Items).Map<RenderChannel>(static role => role.Channel))],
            Material = Clay.Map(static clay => clay.Material),
        };

    public string Label
        => Name.IfNone(() => View switch {
            RenderView.Active => nameof(RenderView.Active),
            RenderView.Specific { Viewport: var name } => name,
            RenderView.Named { View: var name } => name,
            RenderView.Snapshot { State: var name } => name,
        });

    public EffectChain Stack(LookLibrary looks, EffectChain documentStack) => looks.Resolve(Look, documentStack);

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

    [JsonIgnore] public Seq<RenderView> Offered { get; init; }
    [JsonIgnore] public Seq<RenderSize> Sizes { get; init; }
    [JsonIgnore] public RenderSize DocumentSize { get; init; } = new RenderSize.Viewport();
    public QueueTarget Target { get; init; } = new QueueTarget.Here();
    public int Priority { get; init; }
    public Option<LocalTime> Starts { get; init; }

    public static RenderQueue Empty { get; } = new([], OutputCapture.Default);

    internal static HostEvent<uint> Marks { get; } = RenderingEvent.Events.Of<RenderingEvent>().Marks() + NamedStates.Catalog(s_named.Map(static row => row.Table)).Marks;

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
                from dropped in KeptFrames.Drop(held.Entries.Filter(entry => !next.Entries.Exists(kept => kept.Id == entry.Id)).Map(static entry => entry.Id))
                select unit);

    public static IO<RenderQueue> Read(RhinoDoc doc)
        => from held in RenderSettingsSource.Dictionary(doc).Load(s_codec)
           from size in RenderSettingsSource.Read(doc, static settings => IO.lift(() => RenderSize.Of(settings))).OnMainThread
           from named in s_named.MapM(row => NamedStates.Read(doc, [row.Table]).Map(entries => entries.Map(entry => row.View(entry.Name))))
           from queue in IO.lift(() => held.IfNone(Empty) with {
               Offered = [new RenderView.Active(), .. Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.Model))
                   .Map(static RenderView (view) => new RenderView.Specific(view.ActiveViewport.Name)).Strict(), .. named.Flatten()],
               Sizes = RenderSize.Offered(doc.CustomRenderSizes),
               DocumentSize = size,
           }).OnMainThread
           select queue;

    public static IO<Unit> AddedAnimation(RhinoDoc doc, AnimationProperties.CaptureTypes kind, QueuedRender draft)
        => from found in AnimationSequence.Read(doc, Some(kind))
           from sequence in IO.lift(() => found.ToFin(Fault.Of(DarkroomReason.NoAnimation, doc.Name))).OnMainThread
           let entry = draft with { Id = Guid.CreateVersion7(), View = new RenderView.Specific(sequence.ViewportName), Series = Some(new Series(sequence)) }
           from added in Of(doc).Write(new Commit<RenderQueue>(DarkroomWords.Write(LocalText.Culture, "Undo.View.Added", ("view", entry.Label)), queue => queue.Added(entry)))
           select unit;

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
