using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A stroke, and the field of the object's design that reads it")]
public sealed record PaintedStroke(string Field, SurfaceStroke Stroke);

[Description("Strokes a person painted on one object, in the order they were painted. What they lay and when is the design's, so one design serves walls with other strokes")]
public sealed record PaintedStrokes(Seq<PaintedStroke> Rows) {
    [Description("Where an object keeps its strokes, for pieces a caller already holds. They are in the model's coordinates and units, and follow the object and every block around it")]
    public static PlacedRecord<Seq<PaintedStroke>> Record { get; } = PlacedRecord.Of(DictionaryCodec.Json<Seq<PaintedStroke>>(nameof(PaintedStrokes), 1) with {
        Transformed = Some<Func<Seq<PaintedStroke>, Transform, Fin<Seq<PaintedStroke>>>>(static (rows, move) => rows
            .Traverse(row => row.Stroke.Transformed(move).Map(stroke => row with { Stroke = stroke })).As().Map(static moved => moved.Strict())),
    }, static _ => Seq<PaintedStroke>());

    [Description("One number for all of them, to tell whether an object needs forming again")]
    public UInt128 Digest => ContentKeys.Of(nameof(PaintedStrokes), hash => hash.Rows(Rows, static (held, row) => held.Text(row.Field).Rows(row.Stroke.Points, static (numbers, point) => Seq(
        point.At.X, point.At.Y, point.At.Z, point.Normal.X, point.Normal.Y, point.Normal.Z, point.Width, point.Pressure, point.Corner ? 1d : 0d).Fold(numbers, static (sum, number) => sum.Number(number)))));

    // --- [CHOICES]

    public PaintedStrokes Add(string field, SurfaceStroke stroke) => new(Rows.Add(new PaintedStroke(field, stroke)));

    [Description("Puts what the change answers in place of one stroke: another, several, or none")]
    public PaintedStrokes Change(Guid stroke, Func<PaintedStroke, Seq<PaintedStroke>> change) => new(Rows.Bind(row => row.Stroke.Id == stroke ? change(row) : Seq(row)).Strict());

    [Description("The stroke a place lies on. Where several do, the one painted last")]
    public Option<PaintedStroke> At(Point3d place) => Rows.Rev().Find(row => row.Stroke.Nearest(place).Past <= 0d);

    // --- [FORMING]

    [Description("The strokes as a design's fields read them, for MaterialInstance.Strokes. The function takes a place of the model to the meters of the material, its scale included")]
    public HashMap<string, Seq<field_waypoint>> On(Func<Point3d, Vector3> place)
        => toHashMap(Rows.GroupBy(static row => row.Field, static row => row.Stroke).Select(alike => (alike.Key, toSeq(alike)
            .Fold(Seq<field_waypoint>(), (laid, stroke) => laid + Waypoints(stroke, laid.Count, place)).Strict())));

    private static Seq<field_waypoint> Waypoints(SurfaceStroke stroke, int first, Func<Point3d, Vector3> place)
        => (stroke.Points is [var only] ? Seq(only, only) : stroke.Points).Map((point, index) => {
            Vector3 at = place(point.At);
            Vector3 outward = place(point.At + point.Width / 2d * (point.Normal.IsZero ? Vector3d.ZAxis : point.Normal)) - at;
            return new field_waypoint {
                position = at, width = outward.Length(), facing = point.Normal.IsZero ? Vector3.Zero : Vector3.Normalize(outward), pressure = (float)point.Pressure,
                from = index is 0 ? ShadingTypes.field_none : (uint)(first + index - 1), smoothness = point.Corner ? 0f : 1f,
            };
        });

    // --- [DOCUMENTS]

    [Description("Strokes of each surface a target reaches, in the order of its Reached")]
    public static IO<Seq<(PlacedObject Placed, PaintedStrokes Strokes)>> Read(RhinoDoc doc, MaterialTarget target)
        => target.Reached(doc).Bind(static reached => Record.Read(reached.Map(static row => row.Placed).Strict()))
            .Map(static rows => rows.Map(static row => (row.Placed, new PaintedStrokes(row.Value))).Strict());

    [Description("Changes the strokes of these pieces in one undo step. An object left with none keeps nothing")]
    public static IO<Seq<(PlacedObject Placed, PaintedStrokes Strokes)>> Edit(
        RhinoDoc doc, Seq<PlacedObject> pieces, Func<PlacedObject, PaintedStrokes, PaintedStrokes> change, Option<ObjectModes> modes = default)
        => Record.Edit(doc, pieces, row => change(row.Placed, new PaintedStrokes(row.Value)).Rows switch {
            [] => Option<Seq<PaintedStroke>>.None,
            var rows => Some(rows),
        }, modes).Map(static rows => rows.Map(static row => (row.Placed, new PaintedStrokes(row.Value))).Strict());
}
