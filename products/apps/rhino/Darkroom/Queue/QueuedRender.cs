using System.ComponentModel.DataAnnotations;
using System.Text.Json.Serialization;
using Darkroom.Output;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Render.Sessions;
using Rasm.RhinoCommon.Render.Settings;
using Rasm.RhinoCommon.Viewport;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino;
using Rhino.Display;

namespace Darkroom.Queue;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Clay([property: Range(0f, 1f)] float Albedo = 0.8f, [property: Range(0f, 1f)] float Roughness = 0.5f) {
    public static Guid Provider { get; } = new("1E61FAC0-CB0C-4245-A299-03464E5F6EDC");
}

internal sealed record QueuedRender(Guid Id, RenderView View) : IDomains<QueuedRender> {
    public static Seq<DomainRule<QueuedRender>> Domains { get; } = [DomainRule.Of((QueuedRender entry) => entry.Overscan, static _ => Scale.Percent)];

    public bool Active { get; init; } = true;
    public RenderSize Size { get; init; } = new RenderSize.Viewport();
    public RenderRegion Region { get; init; } = new RenderRegion.Full();
    public double Overscan { get; init; }
    public Option<Clay> Clay { get; init; }
    public Option<SunWindow> Sun { get; init; }

    public string Label
        => View switch {
            RenderView.Active => nameof(RenderView.Active),
            RenderView.Specific { Viewport: var name } => name,
            RenderView.Named { View: var name } => name,
            RenderView.Snapshot { State: var name } => name,
        };

    public static QueuedRender Of(RenderView view) => new(Guid.CreateVersion7(), view);
}

internal sealed record RenderQueue(Seq<QueuedRender> Entries, OutputCapture Output) {

    // --- [STATE]

    private static readonly DictionaryCodec<RenderQueue> s_codec = DictionaryCodec<RenderQueue>.Json(nameof(RenderQueue), 1);
    private static readonly Seq<NamedTable> s_tables = [NamedViews.Table, Snapshots.Table];
    private static readonly ReadModel<Seq<NamedEntry>> s_named = NamedStates.Catalog(s_tables);

    [JsonIgnore] public Seq<RenderView> Offered { get; init; }

    public static RenderQueue Empty { get; } = new([], OutputCapture.Default);

    public static StateSource<RenderQueue> Of(RhinoDoc doc)
        => new(
            Read(doc).Map(static queue => Seq(queue)),
            (RenderingEvent.Events.Of<RenderingEvent>().In(doc).Signal
                + DocumentEvents.UndoRedone.In(doc).Signal
                + s_named.Marks.Choose(serial => Conversions.Present(serial == doc.RuntimeSerialNumber, unit))).Source,
            commit =>
                from held in Read(doc)
                from next in IO.lift(commit.Change(held))
                from committed in Commits.Commit(doc, commit.Name, RenderSettingsSource.Dictionary(doc).Save(s_codec, next))
                from dropped in KeptFrames.Drop(held.Entries.Filter(entry => !next.Entries.Exists(kept => kept.Id == entry.Id)).Map(static entry => entry.Id))
                select unit);

    private static IO<RenderQueue> Read(RhinoDoc doc)
        => from held in RenderSettingsSource.Dictionary(doc).Load(s_codec)
           from named in NamedStates.Read(doc, s_tables)
           from viewports in IO.lift(() => Conversions.Rows(doc.Views.GetViewList(ViewTypeFilter.Model)).Map(static view => view.ActiveViewport.Name).Strict())
           select held.IfNone(Empty) with {
               Offered = [
                   new RenderView.Active(),
                   .. viewports.Map(static RenderView (name) => new RenderView.Specific(name)),
                   .. named.Choose(static entry => entry.Table switch {
                       NamedViews => Some<RenderView>(new RenderView.Named(entry.Name)),
                       Snapshots => Some<RenderView>(new RenderView.Snapshot(entry.Name)),
                       _ => None,
                   }),
               ],
           };

    // --- [EDITS]

    public RenderQueue Added(params Seq<QueuedRender> entries)
        => entries.Fold(this, static (queue, entry) => queue.Entries.Exists(held => (held with { Id = entry.Id, Active = entry.Active }) == entry) switch {
            true => queue,
            false => queue with { Entries = queue.Entries.Add(entry) },
        });

    public RenderQueue Replaced(QueuedRender entry)
        => this with {
            Entries = Entries.Map(held => held switch {
                { Id: var id } when id == entry.Id => entry,
                _ => held,
            }),
        };

    public RenderQueue Removed(params Seq<Guid> entries) => this with { Entries = Entries.Filter(held => !entries.Exists(id => id == held.Id)) };
}
