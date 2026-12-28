using System.Collections.Concurrent;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RenderMeshChange {
    SingleObject = (int)rhino_render_mesh_change.single_object,
    WholeDocument = (int)rhino_render_mesh_change.whole_document,
    DocumentRenderMeshes = (int)rhino_render_mesh_change.document_render_meshes,
}

public sealed record ObjectRevision(Guid Id, uint RuntimeSerialNumber) {
    public IO<Option<RhinoObject>> Resolve => IO.lift(() => RaisedEvent.Found(RuntimeSerialNumber)).OnMainThread;

    internal static ObjectRevision Of(RhinoObject owner) => new(owner.Id, owner.RuntimeSerialNumber);
}

public closed record ObjectEvent {
    public sealed record MeshUpdated(RhinoObject Owner, MeshType Mesh) : ObjectEvent;

    public sealed record Replaced(uint DocumentSerial, ObjectRevision Deleted, ObjectRevision Added) : ObjectEvent;

    public sealed record SelectionChanged(uint DocumentSerial, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, Option<int> ClearedCount) : ObjectEvent {
        public bool Cleared => ClearedCount.IsSome;
    }

    public sealed record UserDataTransformed(RhinoObject Owner) : ObjectEvent;

    public sealed record CustomRenderMeshesChanged(RhinoDoc Document, Option<RhinoObject> Owner, RenderMeshChange Change) : ObjectEvent;

    public sealed record TextureMappingChanged(RhinoDoc Document, Guid Id, Option<RhinoObject> Owner) : ObjectEvent;

    public sealed record DecalChanged(RhinoObject Owner, Option<uint> Crc, Option<uint> Previous) : ObjectEvent;

    private static readonly HostEvent<ObjectEvent> s_replaced = new(nameof(Replaced), deliver => Scopes.Attached(
        from pending in IO.lift(static () => new ConcurrentDictionary<(uint Document, uint Serial), Replaced>())
        from before in DocumentEvents.ObjectReplacing.WithHeadless().Choose(static args =>
            from deleted in Optional(args.OldRhinoObject)
            from added in Optional(args.NewRhinoObject)
            select new Replaced(args.DocumentSerialNumber, ObjectRevision.Of(deleted), ObjectRevision.Of(added)))
            .Subscribe(raised => pending[(raised.DocumentSerial, raised.Added.RuntimeSerialNumber)] = raised)
        from after in (DocumentEvents.ObjectAdded.WithHeadless() + DocumentEvents.ObjectUndeleted.WithHeadless())
            .Choose(args => from added in Optional(args.TheObject)
                            from serial in Conversions.Serial(added.Document)
                            from replaced in pending.TryRemove((serial, added.RuntimeSerialNumber), out Replaced? matched) ? Some<ObjectEvent>(matched) : None
                            select replaced)
            .Subscribe(deliver)
        from idle in MainLoop.Idle.Choose(_ => Conversions.Present(!pending.IsEmpty, unit)).Subscribe(_ => pending.Clear())
        select unit));

    public static EventFamily<ObjectEvent> Events { get; } = new(nameof(ObjectEvent),
        static change => change switch {
            MeshUpdated { Owner: var owner } => Conversions.Serial(owner.Document),
            Replaced { DocumentSerial: var serial } => Conversions.Present(serial),
            SelectionChanged { DocumentSerial: var serial } => Conversions.Present(serial),
            UserDataTransformed { Owner: var owner } => Conversions.Serial(owner.Document),
            CustomRenderMeshesChanged { Document: var document } => Conversions.Serial(document),
            TextureMappingChanged { Document: var document } => Conversions.Serial(document),
            DecalChanged { Owner: var owner } => Conversions.Serial(owner.Document),
        },
        EventRow.Of<ObjectEvent, MeshUpdated>(rhino_event_kind.update_object_mesh,
            static raised => from owner in raised.Object select new MeshUpdated(owner, (MeshType)raised.Value)),
        EventRow.Of<ObjectEvent, Replaced>(rhino_event_kind.object_replaced,
            static raised => Some(new Replaced(raised.DocumentSerial,
                new ObjectRevision(raised.Ids.Head.IfNone(Guid.Empty), raised.Previous), new ObjectRevision(raised.Id, raised.ObjectSerial)))) with { Fallback = Some(s_replaced) },
        EventRow.Of<ObjectEvent, SelectionChanged>(rhino_event_kind.change_object_select_state,
            static raised => from serial in Conversions.Present(raised.DocumentSerial)
                             let changes = raised.Ids.Zip(raised.Numbers, static (id, revision) => new ObjectRevision(id, revision)).Strict()
                             where !changes.IsEmpty
                             select new SelectionChanged(serial, changes.Take(raised.Split).Strict(), changes.Skip(raised.Split).Strict(), None)) with {
            Fallback = Some((HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                        + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                    .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial =>
                        (args.Selected, Objects: Conversions.Rows(args.RhinoObjects).Map(ObjectRevision.Of).Strict()) switch {
                            (true, var objects) => new SelectionChanged(serial, objects, [], None),
                            (false, var objects) => new SelectionChanged(serial, [], objects, None),
                        }))),
        },
        EventRow.Of<ObjectEvent, SelectionChanged>(rhino_event_kind.clear_object_selection,
            static raised => Conversions.Present(raised.DocumentSerial).Map(serial => new SelectionChanged(serial, [], [], Some(raised.Index)))) with {
            Fallback = Some(HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial => new SelectionChanged(serial, [], [], Some(args.ObjectCount))))),
        },
        EventRow.Of<ObjectEvent, UserDataTransformed>(rhino_event_kind.user_data_transformed,
            static raised => from owner in raised.Object select new UserDataTransformed(owner)),
        EventRow.Of<ObjectEvent, CustomRenderMeshesChanged>(rhino_event_kind.custom_render_meshes_changed,
            static raised => from document in raised.Document select new CustomRenderMeshesChanged(document, raised.Object, (RenderMeshChange)raised.Value)),
        EventRow.Of<ObjectEvent, TextureMappingChanged>(rhino_event_kind.object_texture_mapping_changed,
            static raised => from document in raised.Document select new TextureMappingChanged(document, raised.Id, raised.Object)),
        EventRow.Of<ObjectEvent, DecalChanged>(rhino_event_kind.decal_changed,
            static raised => from owner in raised.Object select new DecalChanged(owner, Conversions.Present(raised.Value), Conversions.Present(raised.Previous))));
}
