using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DrawnPiece(
    [property: JsonConverter(typeof(OutlineJson))]
    [property: Description("Its edge with the holes in it, in the axes and units of its drawing. The even-odd rule tells what lies inside")]
    VectorPath Outline,
    [property: Description("What it is made of, then what a finish looks for, as satinwood and shaded. One word stands for both")] Seq<string> Words);

[Description("Pieces drawn flat, each formed as a unit of its own on the face the drawing lies on, as the woods of a marquetry")]
public sealed record PieceDrawing(Seq<DrawnPiece> Pieces) {
    private sealed record Shape(Seq<Curve> Rings, double Area, Option<Plane> Plane, Seq<string> Words) {
        internal bool Covers(Point3d at, Plane plane, double tolerance) => Rings.Count(ring => ring.IsClosed && ring.Contains(at, plane, tolerance) is PointContainment.Inside) % 2 is 1;
    }

    [Description("""
        Reads curves and hatches that lie in one plane. Each area their lines part is a piece of the smallest closed shape around it, so a shape inside another cuts its place out of it, and an open curve cuts the pieces it crosses.
        A piece has the words of its object's name, or of its layer's where the object has none, parted by commas
        """)]
    public static IO<Placed<PieceDrawing>> Read(RhinoDoc doc, ObjectTarget target)
        => (from tolerances in Tolerances.Read(doc)
            from found in target.In(doc)
            from shapes in found.MapM(held => Drawn(doc, tolerances, held))
            from plane in IO.lift(shapes.Choose(static shape => shape.Plane).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Curve.IsClosed))))
            let curves = shapes.Bind(static shape => shape.Rings).Strict()
            from flat in IO.lift(Calls.Each(curves, (curve, index) => Fault.Unless(curve.IsInPlane(plane, tolerances.Absolute), RhinoReason.Mismatched, plane, index)))
            from parted in Scopes.Acquired(new RegionBoolean.Bounded(plane).Run(tolerances, new Operands<Curve>(curves)))
            from regions in IO.lift(Conversions.Required(parted.Planar))
            from pieces in regions.Regions.MapM(region => Piece(tolerances, plane, region, shapes))
            select new Placed<PieceDrawing>(plane.Origin, plane.XAxis, plane.YAxis, plane.ZAxis, new PieceDrawing(pieces.Somes().Strict()))).Bracket().OnMainThread;

    private static IO<Shape> Drawn(RhinoDoc doc, Tolerances tolerances, RhinoObject held) {
        Seq<string> words = toSeq(Conversions.Present(held.Name).IfNone(() => doc.Layers[held.Attributes.LayerIndex].Name).Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));
        return held.Geometry switch {
            Curve { IsClosed: false } line => IO.pure(new Shape([line], double.PositiveInfinity, None, words)),
            Curve ring => from mass in Scopes.Acquired(Calls.Of(() => AreaMassProperties.Compute(ring, tolerances.Absolute)))
                          select new Shape([ring], mass.Area, Conversions.Present(ring.TryGetPlane(out Plane plane, tolerances.Absolute), plane), words),
            Hatch hatch => from outer in Scopes.Acquired(Calls.Many(() => hatch.Get3dCurves(outer: true)))
                           from inner in Scopes.Acquired(Calls.Many(() => hatch.Get3dCurves(outer: false), minimum: 0))
                           from mass in Scopes.Acquired(Calls.Of(() => AreaMassProperties.Compute(hatch)))
                           select new Shape((outer + inner).Strict(), mass.Area, Some(hatch.Plane), words),
            var other => IO.fail<Shape>(Fault.Of(RhinoReason.Mismatched, (held.Id, other.ObjectType))),
        };
    }

    private static IO<Option<DrawnPiece>> Piece(Tolerances tolerances, Plane plane, PlanarRegion region, Seq<Shape> shapes)
        => (from faces in Scopes.Acquired(Calls.Many(() => Brep.CreatePlanarBreps([region.Boundary, .. region.Holes], tolerances.Absolute)))
            from inside in IO.lift(() => faces[0].Faces[0].InteriorPoint())
            from rings in region.Boundary.Cons(region.Holes).MapM(ring => ring.Subpath(tolerances, plane))
            select toSeq(shapes.Filter(shape => shape.Covers(inside, plane, tolerances.Absolute)).OrderBy(static shape => shape.Area)).Head
                .Map(shape => new DrawnPiece(new VectorPath(rings.Strict()), shape.Words))).Bracket();
}

file sealed class OutlineJson : JsonConverter<VectorPath> {
    public override VectorPath Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => VectorPath.From(reader.GetString() ?? "").IfFail(static error => throw new JsonException(error.Message));

    public override void Write(Utf8JsonWriter writer, VectorPath value, JsonSerializerOptions options) => writer.WriteStringValue(value.To());
}
