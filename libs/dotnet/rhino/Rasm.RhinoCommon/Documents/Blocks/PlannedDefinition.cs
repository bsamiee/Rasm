using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.Storage.Files;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PlannedMember {
    public sealed record Shape(GeometryBase Geometry) : PlannedMember;
    public sealed record Instance(string Definition, Transform Xform) : PlannedMember;

    public Seq<Step<ObjectAttributes>> Attributes { get; init; }

    internal Fin<Unit> Valid(System.Collections.Generic.HashSet<string> available, int index)
        => this switch {
            Instance instance => Fault.Unless(available.Contains(instance.Definition), RhinoReason.Missing, instance.Definition, index)
                .Bind(_ => Fault.Unless(instance.Xform.IsValid, RhinoReason.Invalid, instance.Xform, index)),
            Shape shape => Fault.Unless(shape.Geometry.IsValidWithLog(out string log), RhinoReason.Invalid, log, index),
        };

    internal IO<Option<GeometryBase>> Shaped(RhinoDoc doc)
        => this switch {
            Shape shape => IO.pure(Some(shape.Geometry)),
            Instance instance => IO.lift(() => Optional(doc.InstanceDefinitions.Find(instance.Definition)))
                .Bind(found => found.Traverse(row => use(() => new InstanceReferenceGeometry(row.Id, instance.Xform))).As())
                .Map(static made => made.Map<GeometryBase>(static reference => reference)),
        };

    internal IO<(GeometryBase Geometry, ObjectAttributes Attributes)> In(RhinoDoc doc, int index, (Transform Local, Transform Model) frame, Option<RhinoObject> origin)
        => from shaped in Shaped(doc)
           from geometry in IO.lift(() => Conversions.Required(shaped, index, this))
           from attributes in Dressed(doc, frame, origin)
           select (geometry, attributes);

    internal IO<bool> Wears(RhinoDoc doc, (Transform Local, Transform Model) frame, RhinoObject stored)
        => Dressed(doc, frame, Some(stored)).Bind(dressed => IO.lift(() => {
            dressed.Mode = stored.Attributes.Mode;
            return ComponentContent.Same(stored.Attributes, dressed);
        })).Bracket();

    private IO<ObjectAttributes> Dressed(RhinoDoc doc, (Transform Local, Transform Model) frame, Option<RhinoObject> origin)
        => from held in use(doc.CreateDefaultAttributes)
           from kept in IO.lift(() => origin.Iter(stored => {
               UserData.Copy(stored.Attributes, held);
               held.ObjectId = stored.Id;
           }))
           let prior = origin.Map(static stored => stored.Attributes)
           from opened in held.HasUserData ? Moved(held, frame.Model, frame.Local, None) : unitIO
           from dressed in Scopes.Retained(held, EditStage.InPlace<ObjectAttributes>().Apply(held, Attributes))
           from closed in Moved(dressed, frame.Local, frame.Model, prior)
           from restored in prior.Filter(stored => !Native.Available && !frame.Local.IsIdentity && stored.HasUserData)
               .Traverse(stored => use(stored.Duplicate).Bind(projected =>
                   Calls.Accepted(() => projected.Transform(frame.Model) && projected.Transform(frame.Local)).Bind(_ => {
                       projected.Mode = dressed.Mode;
                       return ComponentContent.Same(projected, dressed) ? use(stored.Duplicate) : IO.pure(dressed);
                   }))).As()
           select restored.IfNone(dressed);

    private static IO<Unit> Moved(ObjectAttributes attributes, Transform change, Transform reverse, Option<ObjectAttributes> origin)
        => change.IsIdentity ? unitIO : Calls.Accepted(() => attributes.Transform(change))
            .Bind(_ => Native.Available && attributes.HasUserData ? IO.lift(() => Restored(attributes, change, reverse, origin)) : unitIO);

    private static unsafe Fin<Unit> Restored(ObjectAttributes attributes, Transform change, Transform reverse, Option<ObjectAttributes> origin) {
        rhino_attribute_frames frames = new() { origin = (ON_3dmObjectAttributes*)origin.Map(Native.ConstPointer).IfNone(nint.Zero), outward = reverse, inward = change };
        return Objects.Attributes.Edit(attributes, origin.IfNone(attributes), new() { kind = rhino_attributes_edit_kind.restore_frames, data = new() { frames = &frames } })
            .Map(static _ => unit);
    }
}

public closed record PlannedDefinition(DefinitionMetadata Metadata) {
    public sealed record Embedded(DefinitionMetadata Metadata, Plane Insertion, Seq<PlannedMember> Members) : PlannedDefinition(Metadata) {
        internal (Transform Local, Transform Model) Frame => (Transform.PlaneToPlane(Insertion, Plane.WorldXY), Transform.PlaneToPlane(Plane.WorldXY, Insertion));

        public Embedded(DefinitionMetadata metadata, Point3d basePoint, Seq<PlannedMember> members)
            : this(metadata, Plane.WorldXY with { Origin = basePoint }, members) { }
    }

    public sealed record FromFile(DefinitionMetadata Metadata, FilePath Path) : PlannedDefinition(Metadata) {
        public InstanceDefinitionUpdateType Update { get; init; } = InstanceDefinitionUpdateType.Linked;
        public InstanceDefinitionLayerStyle Layers { get; init; } = InstanceDefinitionLayerStyle.Reference;
        public bool SkipNested { get; init; }
        public bool Relative { get; init; }

        internal bool Loads(InstanceDefinition row)
            => row.UpdateType == Update && string.Equals(row.SourceArchive, Path.To(), StringComparison.Ordinal)
                && (Update is not InstanceDefinitionUpdateType.Linked || row.LayerStyle == Layers);
    }

    internal Seq<string> Nested
        => this switch {
            Embedded embedded => toSeq(embedded.Members.OfType<PlannedMember.Instance>()).Map(static member => member.Definition).Strict(),
            FromFile => [],
        };
}
