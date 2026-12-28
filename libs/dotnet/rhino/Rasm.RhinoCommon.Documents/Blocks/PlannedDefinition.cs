using System.ComponentModel;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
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

    private IO<ObjectAttributes> Dressed(RhinoDoc doc, Vector3d offset, Option<RhinoObject> origin)
        => from held in use(doc.CreateDefaultAttributes)
           from kept in IO.lift(() => origin.Iter(stored => {
               UserData.Copy(stored.Attributes, held);
               _ = held.Transform(Transform.Translation(-offset));
               held.ObjectId = stored.Id;
           }))
           from dressed in Scopes.Retained(held, EditStage.InPlace<ObjectAttributes>().Apply(held, Attributes))
           select dressed;

    internal IO<(GeometryBase Geometry, ObjectAttributes Attributes)> In(RhinoDoc doc, int index, Vector3d offset, Option<RhinoObject> origin)
        => from shaped in Shaped(doc)
           from geometry in IO.lift(() => Conversions.Required(shaped, index, this))
           from attributes in Dressed(doc, offset, origin)
           select (geometry, attributes);

    internal IO<bool> Wears(RhinoDoc doc, Vector3d offset, RhinoObject stored)
        => Dressed(doc, offset, Some(stored)).Bind(dressed => IO.lift(() => {
            _ = dressed.Transform(Transform.Translation(offset));
            dressed.Mode = stored.Attributes.Mode;
            return ComponentContent.Same(stored.Attributes, dressed);
        })).Bracket();
}

public closed record PlannedDefinition(DefinitionMetadata Metadata) {
    public sealed record Embedded(DefinitionMetadata Metadata, Point3d BasePoint, Seq<PlannedMember> Members) : PlannedDefinition(Metadata) {
        internal Vector3d Offset => Point3d.Origin - BasePoint;
    }

    public sealed record FromFile(DefinitionMetadata Metadata, FilePath Path) : PlannedDefinition(Metadata) {
        public InstanceDefinitionUpdateType Update { get; init; } = InstanceDefinitionUpdateType.Linked;

        public InstanceDefinitionLayerStyle Layers { get; init; } = InstanceDefinitionLayerStyle.Reference;

        public bool SkipNested { get; init; }

        [Description("Stores the path beside the document's own, so both can move together")]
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
