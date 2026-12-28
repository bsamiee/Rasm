using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Events;

// --- [TYPES] ---------------------------------------------------------------------------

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
