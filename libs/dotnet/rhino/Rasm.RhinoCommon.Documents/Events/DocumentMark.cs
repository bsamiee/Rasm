using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;
using Rhino.Render;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SceneRefresh(HashSet<Guid> Objects, bool Rescan, bool Scene, bool BoundsChanged) {
    public static SceneRefresh Empty { get; } = new([], Rescan: false, Scene: false, BoundsChanged: false);
    public static SceneRefresh Full { get; } = new([], Rescan: true, Scene: true, BoundsChanged: true);
    public static SceneRefresh SceneOnly { get; } = new([], Rescan: false, Scene: true, BoundsChanged: false);

    public SceneRefresh Include(SceneRefresh next)
        => Rescan || next.Rescan
            ? Full
            : new(Objects.Union(next.Objects), Rescan: false, Scene: Scene || next.Scene, BoundsChanged: BoundsChanged || next.BoundsChanged);
}

public sealed class DocumentMark {
    private sealed record NativeTouch(uint Document, SceneRefresh Refresh);

    private static readonly FrozenSet<rhino_rendering_info> s_sceneSettings = [
        rhino_rendering_info.dithering,
        rhino_rendering_info.custom_reflective_environment,
        rhino_rendering_info.rhino_settings,
        rhino_rendering_info.background_environment,
        rhino_rendering_info.custom_skylight_environment,
        rhino_rendering_info.gamma_linear_workflow,
        rhino_rendering_info.safe_frame,
        rhino_rendering_info.sun,
        rhino_rendering_info.skylight,
        rhino_rendering_info.ground_plane,
    ];

    private static readonly WatchedEvent<NativeTouch> s_native = new EventFamily<NativeTouch>(nameof(DocumentMark), static touch => Some(touch.Document),
        Touching(rhino_event_flags.update_object_mesh, static raised => NativeObject(raised.Revision)),
        Touching(rhino_event_flags.user_data_transformed, static raised => NativeObject(raised.Revision)),
        Touching(rhino_event_flags.decal_changed, static raised => NativeObject(raised.Revision)),
        Touching(rhino_event_flags.object_texture_mapping_changed, static raised => Some(NativeObject(raised.Revision).IfNone(SceneRefresh.Full))),
        Touching(rhino_event_flags.custom_render_meshes_changed, static raised => Some(NativeObject(raised.Revision).IfNone(SceneRefresh.Full))),
        DocumentEvents.RenderSettingsChanged<NativeTouch, NativeTouch>(static (doc, _) => new(doc.RuntimeSerialNumber, SceneRefresh.SceneOnly), [.. s_sceneSettings])) {
        Inline = false,
    }.Of<NativeTouch>();

    private readonly RhinoDoc _document;
    private readonly Atom<(DocumentStamp Baseline, DocumentStamp Current, DocumentChanges Changes)> _marks;

    private DocumentMark(RhinoDoc document, DocumentStamp baseline, DocumentStamp current)
        => (_document, _marks) = (document, Atom((baseline, current, DocumentChanges.Between(baseline, current))));

    public IO<DocumentChanges> Read => _marks.ValueIO.Map(static mark => mark.Changes);

    public IO<DocumentStamp> Stamp => _marks.ValueIO.Map(static mark => mark.Current);

    public HostEvent<DocumentChanges> Changed => HostEvent.Of(_marks).Choose(static mark => Some(mark.Changes)).Distinct(static _ => unit, static changes => changes);

    public HostEvent<DocumentStamp> Stamped => HostEvent.Of(_marks).Choose(static mark => Some(mark.Current)).Distinct(static _ => unit, static stamp => stamp);

    // --- [BASELINE]

    public static IO<DocumentMark> Since(RhinoDoc doc, Option<DocumentStamp> baseline = default)
        => (from opened in DocumentStamp.Of(doc)
            let mark = new DocumentMark(doc, baseline.IfNone(opened), opened)
            from watched in Touches(doc).PerTurn(SceneRefresh.Empty, static (held, next) => held.Include(next))
                .Within(batch => when(IO.lift(() => doc.IsLive), mark.Apply(batch)).As())
            select mark).OnMainThread;

    public IO<Unit> Rebase(DocumentStamp baseline)
        => _marks.SwapIO(held => (baseline, held.Current, DocumentChanges.Between(baseline, held.Current))).Map(unit).OnMainThread;

    public IO<Unit> Reset
        => DocumentStamp.Of(_document).Bind(latest => _marks.SwapIO(_ => (latest, latest, DocumentChanges.Empty))).Map(unit).OnMainThread;

    public IO<Unit> Rescan
        => IO.lift(() => Fault.Unless(_document.IsLive, RhinoReason.Missing, _document.RuntimeSerialNumber)).OnMainThread >> Apply(SceneRefresh.Full);

    private IO<Unit> Apply(SceneRefresh batch)
        => IO.lift(() => {
            (DocumentStamp baseline, DocumentStamp previous, DocumentChanges edits) = _marks.Value;
            DocumentStamp current = batch.Rescan ? DocumentStamp.Captured(_document) : DocumentStamp.Revised(_document, previous, batch);
            DocumentChanges changes = ReferenceEquals(current, previous) ? edits
                : batch.Rescan ? DocumentChanges.Between(baseline, current)
                : DocumentChanges.Difference(baseline, current, batch.Objects, edits.Objects);
            return (baseline, current, changes);
        }).Bind(next => _marks.SwapIO(_ => next)).Map(unit).OnMainThread;

    // --- [TOUCHES]

    internal static HostEvent<SceneRefresh> Touches(RhinoDoc doc) {
        HostEvent<SceneRefresh> objects =
            (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectUndeleted.In(doc) + DocumentEvents.ObjectDeleted.In(doc) + DocumentEvents.ObjectPurged.In(doc))
                .Choose(static args => Touched(args.TheObject, args.ObjectId, boundsChanged: true))
            + DocumentEvents.ObjectReplacing.In(doc).Choose(static args =>
                Touched(args.OldRhinoObject, args.ObjectId, boundsChanged: true)
                    .Bind(prior => Touched(args.NewRhinoObject, args.ObjectId, boundsChanged: true).Map(prior.Include)))
            + DocumentEvents.ObjectsTransformed.In(doc)
                .Choose(static args => Some(SceneRefresh.Empty with { Objects = toHashSet(args.ObjectIds + args.GripOwnerIds), BoundsChanged = true }))
            + DocumentEvents.AttributesChanged.In(doc)
                .Choose(static args => Touched(args.RhinoObject, args.RhinoObject.Id, VisibilityChanged(args.OldAttributes, args.NewAttributes)))
            + s_native.In(doc).Choose(static touch => Some(touch.Refresh));
        HostEvent<SceneRefresh> contents =
            DocumentEvents.ContentsChanged.In(doc).Choose(static args => Some(args.Kind is RenderContentKind.Environment ? SceneRefresh.SceneOnly : SceneRefresh.Full))
            + HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h)
                .Choose(args => Conversions.Present(
                    (args.Document ?? args.Content?.DocumentOwner)?.RuntimeSerialNumber == doc.RuntimeSerialNumber,
                    args.Content is RenderEnvironment ? SceneRefresh.SceneOnly : SceneRefresh.Full));
        HostEvent<Unit> model = Monoid.combine(Seq(
            DocumentEvents.LayersChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not (LayerTableEventType.Current or LayerTableEventType.Sorted), unit)),
            DocumentEvents.MaterialsChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not (MaterialTableEventType.Current or MaterialTableEventType.Sorted), unit)),
            DocumentEvents.BlocksChanged.In(doc)
                .Choose(static change => Conversions.Present(change.EventType is not InstanceDefinitionTableEventType.Sorted, unit)),
            DocumentEvents.UndoRedone.In(doc).Choose(static change => Conversions.Present(change.IsEndUndo || change.IsEndRedo, unit)),
            DocumentEvents.MappingChanged.In(doc).Signal(),
            DocumentEvents.WorksessionChanged.In(doc).Signal(),
            DocumentEvents.LinetypesChanged.In(doc).Signal(),
            DocumentEvents.HatchPatternsChanged.In(doc).Signal(),
            DocumentEvents.DimensionStylesChanged.In(doc).Signal(),
            DocumentEvents.SectionStylesChanged.In(doc).Signal()));
        HostEvent<Unit> scene = DocumentEvents.LightsChanged.In(doc).Signal() + DocumentEvents.PropertiesChanged.In(doc).Signal()
            + HostEvent.Of<RenderContentEventArgs>(static h => RenderContent.CurrentEnvironmentChanged += h, static h => RenderContent.CurrentEnvironmentChanged -= h)
                .Choose(args => Conversions.Present(args.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, unit));
        return objects + contents + model.Choose(static _ => Some(SceneRefresh.Full)) + scene.Choose(static _ => Some(SceneRefresh.SceneOnly));
    }

    private static bool VisibilityChanged(ObjectAttributes? prior, ObjectAttributes? current)
        => prior is null || current is null || prior.Visible != current.Visible || prior.LayerIndex != current.LayerIndex || prior.Mode != current.Mode;

    private static EventRow<NativeTouch> Touching(rhino_event_flags kind, Func<RaisedEvent.OfObject, Option<SceneRefresh>> read)
        => EventRow.Of<NativeTouch, RaisedEvent.OfObject, NativeTouch>(kind, raised => read(raised).Map(refresh => new NativeTouch(raised.DocumentSerial, refresh))) with {
            Fallback = Some(HostEvent.Empty<NativeTouch>()),
        };

    private static Option<SceneRefresh> NativeObject(ObjectRevision revision)
        => revision.Find().Bind(static owner => Touched(owner, owner.Id, boundsChanged: false));

    private static Option<SceneRefresh> Touched(RhinoObject? item, Guid id, bool boundsChanged) => item switch {
        LightObject => SceneRefresh.SceneOnly,
        { IsInstanceDefinitionGeometry: true } => SceneRefresh.Full,
        _ => Conversions.Present(id).Map(key => new SceneRefresh(HashSet(key), Rescan: false, Scene: item is ClippingPlaneObject, BoundsChanged: boundsChanged)),
    };
}
