using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Blocks;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record PieceVisibility {
    public sealed record Every : PieceVisibility;

    public sealed record Shown : PieceVisibility;

    public sealed record InViewport(ViewportTarget Viewport) : PieceVisibility;
}

public sealed record ExplodedPiece(RhinoObject Piece, ObjectAttributes Attributes, Transform Xform);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Instances {

    // --- [FACTS]

    extension(InstanceObject instance) {
        public IO<Seq<(TextFields.InstanceAttributeField Field, string Value)>> AttributeFields()
            => from definition in IO.lift(() => Conversions.Required(instance.InstanceDefinition))
               from fields in IO.lift(() => Conversions.Rows(TextFields.GetInstanceAttributeFields(definition)))
               select fields.Map(field => (Field: field, Value: Conversions.Present(instance.Attributes.GetUserString(field.Key)).IfNone(field.DefaultValue))).Strict();

        // --- [EXPLODING]

        public IO<TValue> Explode<TValue>(RhinoDoc doc, bool explodeNested, PieceVisibility visibility, Func<Seq<ExplodedPiece>, IO<TValue>> body)
            => (from local in IO.lift(() => Fault.Unless(Conversions.Serial(instance.Document).Exists(serial => serial == doc.RuntimeSerialNumber), RhinoReason.Missing, instance.Id))
                from shown in visibility.Switch(
                    doc,
                    every: static (_, _) => IO.pure((SkipHidden: false, Viewport: Guid.Empty)),
                    shown: static (_, _) => IO.pure((SkipHidden: true, Viewport: Guid.Empty)),
                    inViewport: static (document, inViewport) => Viewports.With(document, inViewport.Viewport, static row => IO.pure((SkipHidden: true, Viewport: row.Viewport.Id))))
                from answer in Products.Acquired(IO.lift(() => {
                    instance.Explode(shown.SkipHidden, shown.Viewport, explodeNested, out RhinoObject?[] objects, out ObjectAttributes[] attributes, out Transform[] xforms);
                    return (Objects: objects, Attributes: attributes, Xforms: xforms);
                }), static answer => Products.Each(toSeq(answer.Attributes).Map(static attributes => IO.lift(attributes.Dispose))).Map(unit))
                from attributes in Products.Many(() => answer.Attributes, required: false)
                from pieces in IO.lift(Products.Each(toSeq(answer.Objects.Zip(attributes, answer.Xforms)), static (row, index) =>
                    Conversions.Required(row.First, index).Map(held => new ExplodedPiece(held, row.Second, row.Third))))
                from result in body(pieces)
                select result).Bracket();

        public IO<Seq<Guid>> AddExplodedPieces(RhinoDoc doc, bool explodeNested, PieceVisibility visibility, bool deleteInstance)
            => from ids in instance.Explode(doc, explodeNested, visibility, pieces => pieces.Map((piece, index) => Added(doc, piece, index)).TraverseM(static added => added).As())
               from deleted in when(deleteInstance, Products.Accepted(() => doc.Objects.Delete(instance, quiet: true))).As()
               select ids;
    }

    // --- [ATTRIBUTES]

    public static Fin<Seq<Step<ObjectAttributes>>> Filled(InstanceDefinition definition, HashMap<string, string> values)
        => values.IsEmpty ? Seq<Step<ObjectAttributes>>() : toHashSet(Conversions.Rows(TextFields.GetInstanceAttributeFields(definition)).Map(static field => field.Key)) switch {
            var keys => Products.Each(toSeq<(string Key, string Value)>(values), (entry, index) => Fault.Unless(keys.Contains(entry.Key), RhinoReason.Missing, entry.Key, index)
                .Map(_ => Step.Of<ObjectAttributes>(staged => staged.SetUserString(entry.Key, entry.Value)))),
        };

    // --- [WRITES]

    public static IO<Seq<Guid>> Place(
        RhinoDoc doc, Guid definition, Seq<Transform> xforms, HashMap<string, string> fields = default, Option<ObjectAttributes> attributes = default,
        Option<HistoryRecord> history = default, bool reference = false)
        => (from local in use(IO.lift(() => Conversions.Required(doc.InstanceDefinitions.FindId(definition), subject: definition)))
            from steps in IO.lift(Filled(local, fields))
            from staged in use(() => attributes.Match(Some: static held => held.Duplicate(), None: doc.CreateDefaultAttributes))
            from filled in Edits.Apply(Stage.InPlace<ObjectAttributes>(), staged, steps)
            let recorded = history.ValueUnsafe()
            from placed in IO.lift(Products.Each(xforms, (xform, index) =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(local.Index, xform, filled, recorded, reference)), index)))
            select placed).Bracket();

    private static IO<Guid> Added(RhinoDoc doc, ExplodedPiece piece, int index)
        => piece.Piece is InstanceObject nested
            ? IO.lift(() => Conversions.Required(nested.InstanceDefinition, index).Bind(definition =>
                Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(definition.Index, piece.Xform * nested.InstanceXform, piece.Attributes)), index)))
            : use(Edits.Transformed(piece.Piece.Geometry, piece.Xform)).Bind(copy =>
                IO.lift(Conversions.Required(Conversions.Present(doc.Objects.Add(copy, piece.Attributes)), index))).Bracket();
}
