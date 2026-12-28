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

public closed record ObjectEvent(uint DocumentSerial) {
    public sealed record MeshUpdated(uint DocumentSerial, ObjectRevision Revision, MeshType Mesh) : ObjectEvent(DocumentSerial);

    public sealed record Replaced(uint DocumentSerial, ObjectRevision Deleted, ObjectRevision Added) : ObjectEvent(DocumentSerial);

    public sealed record SelectionChanged(uint DocumentSerial, Seq<ObjectRevision> Selected, Seq<ObjectRevision> Deselected, Option<int> ClearedCount) : ObjectEvent(DocumentSerial) {
        public bool Cleared => ClearedCount.IsSome;
    }

    public sealed record UserDataTransformed(uint DocumentSerial, ObjectRevision Revision) : ObjectEvent(DocumentSerial);

    public sealed record CustomRenderMeshesChanged(uint DocumentSerial, Option<ObjectRevision> Revision, RenderMeshChange Change) : ObjectEvent(DocumentSerial);

    public sealed record TextureMappingChanged(uint DocumentSerial, ObjectRevision Revision) : ObjectEvent(DocumentSerial);

    public sealed record DecalChanged(uint DocumentSerial, ObjectRevision Revision, Option<uint> Crc, Option<uint> Previous) : ObjectEvent(DocumentSerial);

    private static readonly HostEvent<ObjectEvent> s_replaced = new(nameof(Replaced), static deliver => DocumentEvents.Paired(
        DocumentEvents.ObjectReplacing.WithHeadless().Choose(static change => Some((
            Key: (change.DocumentSerialNumber, change.Added.RuntimeSerialNumber), Value: new Replaced(change.DocumentSerialNumber, change.Deleted, change.Added)))),
        (DocumentEvents.ObjectAdded.WithHeadless() + DocumentEvents.ObjectUndeleted.WithHeadless())
            .Choose(static change => change.Document.Map(serial => (serial, change.Revision.RuntimeSerialNumber))),
        static replaced => Some(replaced.DocumentSerial), nameof(Replaced)).Subscribe(deliver));

    public static EventFamily<ObjectEvent> Events { get; } = new(nameof(ObjectEvent),
        static change => Conversions.Present(change.DocumentSerial),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, MeshUpdated>(rhino_event_flags.update_object_mesh,
            static raised => Some(new MeshUpdated(raised.DocumentSerial, raised.Revision, (MeshType)raised.MeshType))),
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
            static raised => Some(new UserDataTransformed(raised.DocumentSerial, raised.Revision))),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, CustomRenderMeshesChanged>(rhino_event_flags.custom_render_meshes_changed,
            static raised => Some(new CustomRenderMeshesChanged(
                raised.DocumentSerial, Conversions.Present(raised.Revision.RuntimeSerialNumber is not 0u, raised.Revision), (RenderMeshChange)raised.RenderMeshes))),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, TextureMappingChanged>(rhino_event_flags.object_texture_mapping_changed,
            static raised => Some(new TextureMappingChanged(raised.DocumentSerial, raised.Revision))),
        EventRow.Of<ObjectEvent, RaisedEvent.OfObject, DecalChanged>(rhino_event_flags.decal_changed,
            static raised => Some(new DecalChanged(
                raised.DocumentSerial, raised.Revision, Conversions.Present(raised.Decal), Conversions.Present(raised.PreviousDecal)))));
}

public sealed record ObjectTableChange(Option<uint> Document, ObjectRevision Revision, RhinoObject? TheObject) {
    public Guid ObjectId => Revision.Id;

    internal static ObjectTableChange Of(RhinoObjectEventArgs args) {
        RhinoObject? found = args.TheObject;
        return new(Conversions.Serial(found?.Document), new ObjectRevision(args.ObjectId, found?.RuntimeSerialNumber ?? 0u), found);
    }
}

public abstract class RaisedChange<TArgs> where TArgs : EventArgs {
    private volatile TArgs? _raised;

    private protected RaisedChange(TArgs raised) => _raised = raised;

    private protected TArgs? Raised => _raised;

    internal static Func<Action<TChange>, EventHandler<TArgs>> Delivered<TChange>(Func<TArgs, TChange> read) where TChange : RaisedChange<TArgs>
        => deliver => (_, args) => {
            TChange change = read(args);
            try {
                deliver(change);
            } finally {
                change._raised = null;
            }
        };
}

public sealed class ObjectReplacement : RaisedChange<RhinoReplaceObjectEventArgs> {
    internal ObjectReplacement(RhinoReplaceObjectEventArgs args) : base(args)
        => (DocumentSerialNumber, Deleted, Added) = (
            args.DocumentSerialNumber,
            new ObjectRevision(args.ObjectId, args.OldRhinoObject?.RuntimeSerialNumber ?? 0u),
            new ObjectRevision(args.NewRhinoObject?.Id ?? Guid.Empty, args.NewRhinoObject?.RuntimeSerialNumber ?? 0u));

    public uint DocumentSerialNumber { get; }

    public ObjectRevision Deleted { get; }

    public ObjectRevision Added { get; }

    public Guid ObjectId => Deleted.Id;

    public RhinoObject? OldRhinoObject => Raised is { } args ? args.OldRhinoObject : RhinoObject.FromRuntimeSerialNumber(Deleted.RuntimeSerialNumber);

    public RhinoObject? NewRhinoObject => Raised is { } args ? args.NewRhinoObject : RhinoObject.FromRuntimeSerialNumber(Added.RuntimeSerialNumber);
}

public sealed class AttributesChange : RaisedChange<RhinoModifyObjectAttributesEventArgs> {
    internal AttributesChange(RhinoModifyObjectAttributesEventArgs args) : base(args) => (DocumentSerialNumber, RhinoObject) = (args.DocumentSerialNumber, args.RhinoObject);

    public uint DocumentSerialNumber { get; }

    public RhinoObject RhinoObject { get; }

    public RhinoDoc? Document => RhinoDoc.FromRuntimeSerialNumber(DocumentSerialNumber);

    public ObjectAttributes? OldAttributes => Raised?.OldAttributes;

    public ObjectAttributes NewAttributes => RhinoObject.Attributes;
}
