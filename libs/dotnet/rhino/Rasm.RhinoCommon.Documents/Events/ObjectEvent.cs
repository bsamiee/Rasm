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

    private static readonly HostEvent<ObjectEvent> s_replaced = new(nameof(Replaced), static deliver => DocumentEvents.Paired(
        DocumentEvents.ObjectReplacing.WithHeadless().Choose(static change => Some((
            Key: (change.DocumentSerialNumber, change.Added.RuntimeSerialNumber), Value: new Replaced(change.DocumentSerialNumber, change.Deleted, change.Added)))),
        (DocumentEvents.ObjectAdded.WithHeadless() + DocumentEvents.ObjectUndeleted.WithHeadless())
            .Choose(static change => change.Document.Map(serial => (serial, change.Revision.RuntimeSerialNumber))),
        static replaced => Some(replaced.DocumentSerial), nameof(Replaced)).Subscribe(deliver));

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
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, MeshUpdated>(rhino_event_flags.update_object_mesh,
            static raised => from owner in raised.Revision.Find() select new MeshUpdated(owner, (MeshType)raised.MeshType)),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, Replaced>(rhino_event_flags.object_replaced,
            static raised => Some(new Replaced(raised.DocumentSerial, raised.Previous, raised.Revision))) with { Fallback = Some(s_replaced) },
        EventRow.Of<ObjectEvent, RaisedEvent.OfSelection, SelectionChanged>(rhino_event_flags.change_object_select_state,
            static raised => from serial in Conversions.Present(raised.DocumentSerial)
                             where !raised.Selected.IsEmpty || !raised.Deselected.IsEmpty
                             select new SelectionChanged(serial, raised.Selected, raised.Deselected, None)) with {
            Fallback = Some((HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.SelectObjects += h, static h => RhinoDoc.SelectObjects -= h)
                        + HostEvent.Of<RhinoObjectSelectionEventArgs>(static h => RhinoDoc.DeselectObjects += h, static h => RhinoDoc.DeselectObjects -= h))
                    .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial =>
                        (args.Selected, Objects: Conversions.Rows(args.RhinoObjects).Map(ObjectRevision.Of).Strict()) switch {
                            (true, var objects) => new SelectionChanged(serial, objects, [], None),
                            (false, var objects) => new SelectionChanged(serial, [], objects, None),
                        }))),
        },
        EventRow.Of<ObjectEvent, RaisedEvent.OfSelection, SelectionChanged>(rhino_event_flags.clear_object_selection,
            static raised => Conversions.Present(raised.DocumentSerial).Map(serial => new SelectionChanged(serial, [], [], Some(raised.Cleared)))) with {
            Fallback = Some(HostEvent.Of<RhinoDeselectAllObjectsEventArgs>(static h => RhinoDoc.DeselectAllObjects += h, static h => RhinoDoc.DeselectAllObjects -= h)
                .Choose(static args => Conversions.Serial(args.Document).Map<ObjectEvent>(serial => new SelectionChanged(serial, [], [], Some(args.ObjectCount))))),
        },
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, UserDataTransformed>(rhino_event_flags.user_data_transformed,
            static raised => from owner in raised.Revision.Find() select new UserDataTransformed(owner)),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, CustomRenderMeshesChanged>(rhino_event_flags.custom_render_meshes_changed,
            static raised => from document in raised.Document select new CustomRenderMeshesChanged(document, raised.Revision.Find(), (RenderMeshChange)raised.RenderMeshes)),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, TextureMappingChanged>(rhino_event_flags.object_texture_mapping_changed,
            static raised => from document in raised.Document select new TextureMappingChanged(document, raised.Revision.Id, raised.Revision.Find())),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, DecalChanged>(rhino_event_flags.decal_changed,
            static raised => from owner in raised.Revision.Find() select new DecalChanged(owner, Conversions.Present(raised.Decal), Conversions.Present(raised.PreviousDecal))));
}
