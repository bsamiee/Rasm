using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record PieceVisibility {
    public sealed record Shown : PieceVisibility;

    public sealed record InViewport(Guid Viewport) : PieceVisibility;
}

public sealed record ExplodedPiece(Guid Instance, RhinoObject Piece, ObjectAttributes Attributes, Transform Xform);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Instances {

    // --- [FACTS]

    extension(InstanceObject instance) {
        public IO<Seq<(TextFields.InstanceAttributeField Field, string Value)>> AttributeFields()
            => from definition in IO.lift(() => Conversions.Required(instance.InstanceDefinition))
               from fields in IO.lift(() => Conversions.Rows(TextFields.GetInstanceAttributeFields(definition)))
               select fields.Map(field => (Field: field, Value: Conversions.Present(instance.Attributes.GetUserString(field.Key)).IfNone(field.DefaultValue))).Strict();
    }

    // --- [ATTRIBUTES]

    public static Fin<Seq<Step<ObjectAttributes>>> Filled(InstanceDefinition definition, HashMap<string, string> values) {
        HashSet<string> keys = values.IsEmpty ? [] : toHashSet(Conversions.Rows(TextFields.GetInstanceAttributeFields(definition)).Map(static field => field.Key));
        return Products.Each(toSeq<(string Key, string Value)>(values), (entry, index) => Fault.Unless(keys.Contains(entry.Key), RhinoReason.Missing, entry.Key, index)
            .Map(_ => Step.Of<ObjectAttributes>(staged => staged.SetUserString(entry.Key, entry.Value))));
    }

    // --- [WRITES]

    public static IO<Seq<Guid>> Place(
        RhinoDoc doc, Guid definition, Seq<Transform> xforms, HashMap<string, string> fields = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, bool reference = false)
        => (from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(definition), subject: definition)))
            from steps in IO.lift(Filled(local, fields))
            from staged in use(() => attributes.Match(Some: static held => held.Duplicate(), None: doc.CreateDefaultAttributes))
            from filled in EditStage.InPlace<ObjectAttributes>().Apply(staged, steps)
            from placed in IO.lift(Products.Each(xforms, (xform, index) =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(local.Index, xform, filled, history.ValueUnsafe(), reference)), index)))
            select placed).Bracket();

    // --- [EXPLODING]

    public static IO<T> Explode<T>(
        RhinoDoc doc, ObjectTarget instances, Func<Seq<ExplodedPiece>, IO<T>> body, bool nested = false, Option<PieceVisibility> visibility = default)
        => Exploded(doc, instances, nested, visibility).Bind(rows => body(rows.Bind(static row => row.Pieces))).Bracket();

    public static IO<Seq<Guid>> Explode(
        RhinoDoc doc, ObjectTarget instances, bool nested = false, Option<PieceVisibility> visibility = default, bool deleteInstances = true)
        => (from rows in Exploded(doc, instances, nested, visibility)
            from ids in rows.Bind(static row => row.Pieces).Map((piece, index) => Added(doc, piece, index)).MapM(static added => added)
            from removed in when(deleteInstances, ObjectEdits.Remove(doc, new ObjectTarget.Ids(rows.Map(static row => row.Instance.Id)), Prune.Delete).Map(static _ => unit)).As()
            select ids).Bracket();

    private static IO<Seq<(InstanceObject Instance, Seq<ExplodedPiece> Pieces)>> Exploded(RhinoDoc doc, ObjectTarget instances, bool nested, Option<PieceVisibility> visibility)
        => from shown in IO.lift(() => visibility.Match(
               Some: static held => held switch {
                   PieceVisibility.Shown => (SkipHidden: true, Viewport: Guid.Empty),
                   PieceVisibility.InViewport { Viewport: var id } => Optional(RhinoViewport.FromId(id)).ToFin(Fault.Of(RhinoReason.Missing, id)).Map(static found => (SkipHidden: true, Viewport: found.Id)),
               },
               None: static () => (SkipHidden: false, Viewport: Guid.Empty)))
           from found in instances.In(doc)
           from typed in IO.lift(Products.Each<RhinoObject, InstanceObject>(found, static (item, index) => item is InstanceObject instance ? instance : Fault.Of(RhinoReason.Mismatched, item.Id, index)))
           from rows in typed.MapM(instance =>
               from answer in Products.Acquired(IO.lift(() => {
                   instance.Explode(shown.SkipHidden, shown.Viewport, nested, out RhinoObject?[] objects, out ObjectAttributes[] attributes, out Transform[] xforms);
                   return (Objects: objects, Attributes: attributes, Xforms: xforms);
               }), static answer => Products.Each(toSeq(answer.Attributes).Map(static attributes => IO.lift(attributes.Dispose))).Map(unit))
               from attributes in Products.Many(() => answer.Attributes, required: false)
               from pieces in IO.lift(Products.Each(toSeq(answer.Objects.Zip(attributes, answer.Xforms)), (row, index) =>
                   Conversions.Required(row.First, index).Map(held => new ExplodedPiece(instance.Id, held, row.Second, row.Third))))
               select (Instance: instance, Pieces: pieces))
           select rows;

    private static IO<Guid> Added(RhinoDoc doc, ExplodedPiece piece, int index)
        => piece.Piece switch {
            InstanceObject nested => IO.lift(() => Conversions.Required(nested.InstanceDefinition, index).Bind(definition =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(definition.Index, piece.Xform * nested.InstanceXform, piece.Attributes)), index))),
            var shape => use(EditStage.Geometry<GeometryBase>().Apply(shape.Geometry, [Step.Transformed<GeometryBase>(piece.Xform)]))
                .Bind(copy => ObjectEdits.Add(doc, [new GeometryPair(copy, Some(piece.Attributes))]))
                .Bind(ids => IO.lift(Conversions.Required(ids.Head, index)))
                .Bracket(),
        };
}
