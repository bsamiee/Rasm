using System.ComponentModel;
using System.Numerics;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Geometry.Curves;
using Rasm.Imaging;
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
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DrawnPiece(
    [property: JsonConverter(typeof(OutlineJson))]
    [property: Description("Its edge with the holes in it, in the axes and units of its drawing. The even-odd rule tells what lies inside")]
    VectorPath Outline,
    [property: Description("What it is made of, then what a finish looks for, as satinwood and shaded. One word stands for both")] Seq<string> Words);

[Description("Pieces drawn flat, each formed as a unit of its own on the face the drawing lies on, as the woods of a marquetry")]
public sealed record PieceDrawing(Seq<DrawnPiece> Pieces) {
    [Description("The file it was read from, none for curves of the model")]
    public Option<string> File { get; init; }

    private sealed record Shape(Seq<Curve> Rings, double Area, Option<Plane> Plane, Seq<string> Words) {
        internal bool Covers(Point3d at, Plane plane, double tolerance) => Rings.Count(ring => ring.IsClosed && ring.Contains(at, plane, tolerance) is PointContainment.Inside) % 2 is 1;
    }

    private static readonly Unicolour s_ink = new(ColourSpace.Rgb, 0d, 0d, 0d);

    [Description("""
        Reads curves and hatches that lie in one plane. Each area their lines part is a piece of the smallest closed shape around it, so a shape inside another cuts its place out of it, and an open curve cuts the pieces it crosses.
        A piece has the words of its object's name, or of its layer's where the object has none, parted by commas
        """)]
    public static IO<Placed<PieceDrawing>> Read(RhinoDoc doc, ObjectTarget target)
        => (from tolerances in Tolerances.Read(doc)
            from found in target.In(doc)
            from shapes in found.MapM(held => Drawn(doc, tolerances, held))
            from plane in IO.lift(shapes.Choose(static shape => shape.Plane).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Curve.IsClosed))))
            from flat in IO.lift(Calls.Each(shapes.Bind(static shape => shape.Rings).Strict(), (curve, index) => Fault.Unless(curve.IsInPlane(plane, tolerances.Absolute), RhinoReason.Mismatched, plane, index)))
            from parted in Parted(tolerances, plane, shapes)
            select parted).Bracket().OnMainThread;

    [Description("""
        Lays a drawing of a file on a plane at its own size, the lower left corner of all its shapes at the origin of the plane, and parts it as curves of the model are.
        A piece has the words its file calls its shape by, or the layer around it, parted by commas
        """)]
    public static IO<Placed<PieceDrawing>> Read(RhinoDoc doc, VectorDrawing drawing, Plane corner)
        => (from tolerances in Tolerances.Read(doc)
            let laid = drawing.Laid.Filter(static row => !row.Path.Subpaths.IsEmpty).Strict()
            from box in IO.lift(new VectorPath(laid.Bind(static row => row.Path.Subpaths).Strict()).Bounds.ToFin(Fault.Of(RhinoReason.Missing, nameof(VectorDrawing.Shapes))))
            let foot = new Complex(-box.Min.X, box.Max.Y)
            let scale = Quantities.As(UnitsNet.Length.FromMeters(1d), doc.ModelUnits)
            from shapes in laid.MapM(row => Drawn(tolerances, corner, scale, row.Path.Transformed(Complex.One, -Complex.ImaginaryOne, foot), row.Shape))
            from parted in Parted(tolerances, corner, shapes)
            select parted).Bracket().OnMainThread;

    private static IO<Shape> Drawn(Tolerances tolerances, Plane corner, double scale, VectorPath path, VectorDrawing.Shape shape) {
        bool filled = shape.Inks.Exists(static ink => ink is VectorPaint);
        return from rings in path.Subpaths.MapM(ring => IO.lift((ring with { Closed = filled || ring.Closed }).Curve().Map(static ParametricCurve (joined) => joined))
                   .Bind(curve => Scopes.Acquired(new CurveForm.Placed(curve) { Scale = scale }.Run(tolerances, corner))))
               from areas in rings.Filter(static ring => ring.IsClosed).Strict().MapM(ring => Scopes.Acquired(Calls.Of(() => AreaMassProperties.Compute(ring, tolerances.Absolute))).Map(static mass => mass.Area))
               select new Shape(rings, areas.IsEmpty ? double.PositiveInfinity : 2d * areas.Max(0d) - areas.Sum(identity), Some(corner), Worded(shape.Name.IfNone("")));
    }

    private static IO<Placed<PieceDrawing>> Parted(Tolerances tolerances, Plane plane, Seq<Shape> shapes)
        => from parted in Scopes.Acquired(new RegionBoolean.Bounded(plane).Run(tolerances, new Operands<Curve>(shapes.Bind(static shape => shape.Rings).Strict())))
           from regions in IO.lift(Conversions.Required(parted.Planar))
           from pieces in regions.Regions.MapM(region => Piece(tolerances, plane, region, shapes))
           select new Placed<PieceDrawing>(plane.Origin, plane.XAxis, plane.YAxis, plane.ZAxis, new PieceDrawing(pieces.Somes().Strict()));

    private static Seq<string> Worded(string name) => toSeq(name.Split(',', StringSplitOptions.TrimEntries | StringSplitOptions.RemoveEmptyEntries));

    [Description("""
        Reads curves and hatches that lie in one plane as lines a tool, a cut or a coat follows, at their size and as the active view sees them, from the upper left corner of all of them.
        A line is as wide as what follows it, and a closed one can be cleared inside
        """)]
    public static IO<VectorDrawing> Lines(RhinoDoc doc, ObjectTarget target)
        => (from tolerances in Tolerances.Read(doc)
            from found in target.In(doc)
            from shapes in found.MapM(held => Drawn(doc, tolerances, held))
            from plane in IO.lift((shapes.Choose(static shape => shape.Plane) + shapes.Bind(static shape => shape.Rings)
                .Choose(ring => Conversions.Present(ring.TryGetPlane(out Plane lying, tolerances.Absolute), lying))).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(Plane))))
            let seen = Seen(doc, plane)
            from flat in IO.lift(Calls.Each(shapes.Bind(static shape => shape.Rings).Strict(), (ring, index) =>
                Fault.Unless(ring.IsInPlane(seen, tolerances.Absolute), RhinoReason.Mismatched, seen, index)))
            from paths in shapes.MapM(shape => shape.Rings.MapM(ring => ring.Subpath(tolerances, seen)).Map(static rings => new VectorPath(rings.Strict())))
            from corner in IO.lift(new VectorPath(paths.Bind(static path => path.Subpaths).Strict()).Bounds
                .Map(static box => new Complex(-box.Min.X, box.Max.Y)).ToFin(Fault.Of(RhinoReason.Missing, nameof(VectorPath))))
            select (VectorDrawing)new VectorDrawing.Group(paths.Map(path => (VectorDrawing)new VectorDrawing.Shape(path.Transformed(Complex.One, -Complex.ImaginaryOne, corner), [
                .. path.Subpaths.ForAll(static ring => ring.Closed) ? Seq<VectorInk>(s_ink) : [], new VectorStroke(s_ink, UnitsNet.Length.Zero),
            ]) { Rule = VectorFillRule.EvenOdd }).Strict()) { Unit = Some(Quantities.From(1d, doc.ModelUnits)) }).Bracket().OnMainThread;

    private static Plane Seen(RhinoDoc doc, Plane plane) {
        Vector3d outward = Optional(doc.Views.ActiveView).Exists(view => plane.Normal * view.ActiveViewport.CameraDirection > 0d) ? -plane.Normal : plane.Normal;
        Vector3d across = Vector3d.CrossProduct(Vector3d.ZAxis, outward);
        Vector3d along = across.Length > RhinoMath.SqrtEpsilon ? across : Vector3d.XAxis;
        return new Plane(plane.Origin, along, Vector3d.CrossProduct(outward, along));
    }

    private static IO<Shape> Drawn(RhinoDoc doc, Tolerances tolerances, RhinoObject held) {
        Seq<string> words = Worded(Conversions.Present(held.Name).IfNone(() => doc.Layers[held.Attributes.LayerIndex].Name));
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
