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
            => IO.lift(() => Conversions.Required(instance.InstanceDefinition).Map(definition => {
                ObjectAttributes attributes = instance.Attributes;
                return Conversions.Rows(TextFields.GetInstanceAttributeFields(definition))
                    .Map(field => (Field: field, Value: Conversions.Present(attributes.GetUserString(field.Key)).IfNone(field.DefaultValue))).Strict();
            })).OnMainThread;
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
        Option<HistoryRecord> history = default, Option<RowOrigin> origin = default)
        => (from local in Definitions.Local(doc, definition)
            from valid in IO.lift(Products.Each(xforms, static (xform, index) => Fault.Unless(xform.IsValid, RhinoReason.Invalid, xform, index)))
            from steps in IO.lift(Filled(local, fields))
            from staged in use(() => attributes.Match(Some: static held => held.Duplicate(), None: doc.CreateDefaultAttributes))
            from filled in EditStage.InPlace<ObjectAttributes>().Apply(staged, steps)
            let reference = origin == Some(RowOrigin.Reference)
            from placed in IO.lift(() => Products.Each(xforms, (xform, index) =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(local.Index, xform, filled, history.ValueUnsafe(), reference)), index, definition)))
            select placed).Bracket().OnMainThread;

    // --- [EXPLODING]

    public static IO<T> Explode<T>(
        RhinoDoc doc, ObjectTarget instances, Func<Seq<ExplodedPiece>, IO<T>> body, bool nested = false, Option<PieceVisibility> visibility = default)
        => Pieces(doc, instances, nested, visibility).Bind(result => body(result.Pieces)).Bracket().OnMainThread;

    public static IO<Seq<Guid>> Explode(
        RhinoDoc doc, ObjectTarget instances, bool nested = false, Option<PieceVisibility> visibility = default, bool deleteInstances = true)
        => (from result in Pieces(doc, instances, nested, visibility)
            from ids in result.Pieces.Map(static (piece, index) => (Piece: piece, Index: index)).MapM(item => item.Piece.Piece switch {
                InstanceObject nestedInstance => IO.lift(() => Conversions.Required(nestedInstance.InstanceDefinition, item.Index).Bind(definition =>
                    Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(definition.Index,
                        item.Piece.Xform * nestedInstance.InstanceXform, item.Piece.Attributes)), item.Index, item.Piece.Instance))),
                var shape => use(EditStage.Geometry<GeometryBase>().Apply(shape.Geometry, [Step.Transformed<GeometryBase>(item.Piece.Xform)]))
                    .Bind(copy => ObjectEdits.Add(doc, [new GeometryPair(copy, Some(item.Piece.Attributes))]))
                    .Bind(added => IO.lift(Conversions.Required(added.Head, item.Index))).Bracket(),
            })
            from removed in when(deleteInstances, ObjectEdits.Remove(doc, new ObjectTarget.Ids(result.Instances), Prune.Delete).Map(unit)).As()
            select ids).Bracket().OnMainThread;

    private static IO<(Seq<Guid> Instances, Seq<ExplodedPiece> Pieces)> Pieces(RhinoDoc doc, ObjectTarget instances, bool nested, Option<PieceVisibility> visibility)
        => from viewport in IO.lift(() => visibility.Traverse(held => held switch {
               PieceVisibility.Shown => Fin.Succ(Guid.Empty),
               PieceVisibility.InViewport { Viewport: var id } => Optional(RhinoViewport.FromId(id))
                   .Filter(view => view.ParentView?.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber)
                   .Map(static view => view.Id).ToFin(Fault.Of(RhinoReason.Missing, id)),
           }).As())
           from found in instances.In(doc)
           from typed in IO.lift(Products.Each<RhinoObject, InstanceObject>(found, static (item, index) => item is InstanceObject instance ? instance : Fault.Of(RhinoReason.Mismatched, item.Id, index)))
           from rows in typed.MapM(instance => Exploded(instance, viewport, nested))
           select (typed.Map(static instance => instance.Id).Strict(), rows.Flatten().Strict());

    private static IO<Seq<ExplodedPiece>> Exploded(InstanceObject instance, Option<Guid> viewport, bool nested)
        => Products.Acquired(IO.lift(() => {
               instance.Explode(viewport.IsSome, Conversions.Unset(viewport), nested, out RhinoObject?[] objects, out ObjectAttributes[] attributes, out Transform[] transforms);
               return (Objects: objects, Attributes: attributes, Transforms: transforms);
           }), static parts => IO.lift(() => Products.Disposed(Conversions.Rows(parts.Attributes))))
           .Bind(IO<Seq<ExplodedPiece>> ((RhinoObject?[] Objects, ObjectAttributes[] Attributes, Transform[] Transforms) parts) => IO.lift(Fault.Unless(parts.Objects.Length == parts.Attributes.Length && parts.Objects.Length == parts.Transforms.Length,
                   RhinoReason.Mismatched, (instance.Id, Pieces: parts.Objects.Length, Attributes: parts.Attributes.Length, Transforms: parts.Transforms.Length))
               .Bind(Fin<Seq<ExplodedPiece>> (Unit _) => Products.Each(toSeq(parts.Objects), Fin<ExplodedPiece> (RhinoObject? piece, int index) =>
                   from held in Conversions.Required(piece, index)
                   from attributes in Conversions.Required(parts.Attributes[index], index)
                   from valid in Fault.Unless(attributes.IsValidWithLog(out string log), RhinoReason.Invalid, log, index)
                   select new ExplodedPiece(instance.Id, held, attributes, parts.Transforms[index])))));
}
