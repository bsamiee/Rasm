using System.ComponentModel;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rhino;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using Rhino.UI;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A finished stroke, the objects its middle ran over, the width of the brush as keys left it, and whether the eraser end of a pen drew it")]
public sealed record BrushStroke(SurfaceStroke Stroke, Seq<PlacedObject> On, UnitsNet.Length Width, bool Erases);

[Description("""
    A stroke painted over surfaces from press to release, under a ring of the brush's real size. Nothing reaches the document.
    [ and ] change the width, Shift turns Straight around while it is held, and a pen says how firm the stroke is
    """)]
public sealed record StrokeRequest(UnitsNet.Length Width) : Request<BrushStroke> {
    [Description("Faces the brush lies on")]
    public Func<FaceHit, bool> Accepts { get; init; } = static _ => true;

    [Description("Draws from the place pressed to the pointer, over any corner between, in place of following the hand")]
    public bool Straight { get; init; }

    public Option<System.Drawing.Color> Color { get; init; }

    [Description("Told each width a key sets, to keep it for the next stroke")]
    public Func<UnitsNet.Length, IO<Unit>> Resized { get; init; } = static _ => unitIO;

    public Seq<PointHandler> Handlers { get; init; }

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<BrushStroke, IO<T>> answered)
        => (from units in DocumentUnits.Read(doc)
            from held in atomIO(new HeldBrush(Quantities.As(Width, units.Length), units))
            from sampled in Pen.Dragged(doc).Within(sample => held.SwapIO(brush => brush.Sampled(sample)).Map(unit))
            from keyed in HeldKeys.Pressed.Choose(static key => HeldBrush.Factor(key)).Within(factor => held.SwapIO(brush => brush.Resized(factor))
                .Bind(brush => Resized(Quantities.From(brush.Width, units.Length))) >> IO.lift(doc.Views.Redraw))
            from answer in new PointRequest {
                On = PickMoment.Release,
                Guide = new Guide { Permits = GuidePermits.None, Cursor = CursorStyle.CrossHair, SnapsToCurves = false },
                Handlers = [
                    PointHandler.MouseDown(_ => held.SwapIO(static brush => brush.Pressed()).Map(unit)),
                    PointHandler.MouseMove(move => held.SwapIO(brush => brush.Moved(move, Straight)).Map(unit)),
                    PointHandler.DynamicDraw(args => IO.lift(() => held.Value.Draw(args.Display, Color.IfNone(args.Source.DynamicDrawColor)))),
                    .. Handlers,
                ],
            }.OnFaces(Accepts).Ask(doc, prompt, _ => held.ValueIO.Bind(brush => IO.lift(brush.Finished())).Bind(answered))
            select answer).Bracket();
}

[Description("A place the middle of the brush was over, and the face it lay on")]
internal sealed record BrushPlace(StrokePoint Point, FaceHit Hit);

internal sealed record HeldBrush(double Width, DocumentUnits Units) {
    private const double Spacing = 1d / 4d;
    private const double Aside = 1d / 50d;
    private const int Sides = 72;

    private static readonly double s_step = double.Exp2(1d / 4d);

    private Seq<BrushPlace> Laid { get; init; }
    private Seq<PenSample> Pen { get; init; }
    private Option<PointMove> Over { get; init; }
    private Option<int> Anchor { get; init; }
    private bool Down { get; init; }
    private bool Erases { get; init; }
    private double Pressure { get; init; } = 1d;
    private Seq<Polyline> Ring { get; init; }

    // --- [INPUT]

    internal static Option<double> Factor(ConsoleKey key) => key switch { ConsoleKey.Oem4 => 1d / s_step, ConsoleKey.Oem6 => s_step, _ => None };

    internal HeldBrush Resized(double factor) => (this with { Width = double.Max(Units.Tolerances.Absolute, Width * factor) }).Ringed();

    internal HeldBrush Sampled(PenSample sample) => this with { Pen = Pen.Add(sample) };

    internal HeldBrush Pressed() {
        HeldBrush pressed = this with { Down = true, Laid = [], Anchor = None, Erases = Pen.Last.Exists(static sample => sample.Eraser) };
        return Over.Bind(static move => move.Face).Map(hit => pressed.To(hit, Firmness(Pen.Last), straight: false)).IfNone(pressed) with { Pen = [] };
    }

    internal HeldBrush Moved(PointMove move, bool straight) {
        HeldBrush over = (this with { Over = Some(move) }).Ringed();
        bool ruled = straight != move.Keys.HasFlag(HeldKey.Shift);
        return Down && move.Keys.HasFlag(HeldKey.LeftButton)
            ? move.Face.Map(hit => (ruled ? this : Passed(move, hit)).To(hit, Firmness(Pen.Last), ruled)).IfNone(this) with { Over = over.Over, Ring = over.Ring, Pen = [] }
            : over with { Pen = [] };
    }

    internal Fin<BrushStroke> Finished()
        => Fault.Unless(!Laid.IsEmpty, RhinoReason.Nothing, nameof(BrushStroke)).Map(_ => new BrushStroke(
            new SurfaceStroke(Guid.CreateVersion7(), Laid.Map(static place => place.Point).Strict()).Reduced(),
            Laid.Map(static place => place.Hit.Piece).DistinctBy(static piece => piece.Path).Strict(), Quantities.From(Width, Units.Length), Erases));

    private double Firmness(Option<PenSample> sample) => sample.Map(static held => held.Pressure).IfNone(Pressure);

    // --- [PATH]

    [Description("Lays what the pen reported since the last move. Each place is where its line of sight meets the face before or the face after")]
    private HeldBrush Passed(PointMove move, FaceHit next)
        => (from last in Laid.Last
            from port in Optional(move.View.Viewport is ViewportTarget.Id { ViewportId: var id } ? RhinoViewport.FromId(id) : null)
            select Pen.Take(int.Max(0, Pen.Count - 1)).Filter(sample => move.View.ParentView == Some(sample.View)).Fold(this, (brush, sample) =>
                Viewports.Sight(port, sample.Client).Bind(ray => Seen(ray, last.Hit, next)).Map(hit => brush.To(hit, sample.Pressure, straight: false)).IfNone(brush)))
            .IfNone(this);

    private Option<FaceHit> Seen(Line ray, FaceHit before, FaceHit after)
        => toSeq(Seq(before, after).Choose(face => Intersection.LinePlane(ray, face.Frame, out double at) ? face.Nearest(ray.PointAt(at), Units.Tolerances.Absolute) : None)
            .OrderBy(hit => ray.DistanceTo(hit.At, limitToFiniteSegment: false))).Head;

    [Description("Goes on to a place. The end follows the hand until it is far enough from the place before to be kept")]
    private HeldBrush To(FaceHit hit, double pressure, bool straight) {
        BrushPlace next = new(new StrokePoint(hit.At, hit.Frame.Normal, Width, pressure), hit);
        int anchor = Anchor.IfNone(Laid.Count);
        bool loose = Laid is [.., var before, var last] && !last.Point.Corner && before.Point.At.DistanceTo(last.Point.At) < Spacing * last.Point.Width;
        Seq<BrushPlace> kept = (straight ? Laid.Take(anchor) : loose ? Laid.Take(Laid.Count - 1) : Laid).Strict();
        return this with { Laid = (kept + kept.Last.Bind(last => Arris(last, next)).ToSeq()).Add(next).Strict(), Anchor = Conversions.Present(straight, anchor), Pressure = pressure };
    }

    [Description("Where the shortest way from one face to the next crosses the edge between them, none for faces that share no edge there")]
    private Option<BrushPlace> Arris(BrushPlace from, BrushPlace to) {
        Plane first = new(from.Point.At, from.Point.Normal);
        Plane second = new(to.Point.At, to.Point.Normal);
        return from.Hit.Target == to.Hit.Target || !Intersection.PlanePlane(first, second, out Line edge) ? None : Crossing(edge);

        Option<BrushPlace> Crossing(Line edge) {
            (Point3d left, Point3d right) = (edge.ClosestPoint(from.Point.At, limitToFiniteSegment: false), edge.ClosestPoint(to.Point.At, limitToFiniteSegment: false));
            (double near, double far) = (left.DistanceTo(from.Point.At), right.DistanceTo(to.Point.At));
            Point3d at = left + (near + far > 0d ? near / (near + far) : 0d) * (right - left);
            return to.Hit.Nearest(at, Units.Tolerances.Absolute).Filter(hit => hit.At.DistanceTo(at) <= Units.Tolerances.Absolute)
                .Map(hit => new BrushPlace(StrokePoint.Between(from.Point, to.Point, 0.5d) with { At = at, Corner = true }, to.Hit));
        }
    }

    // --- [RING]

    private HeldBrush Ringed() => this with { Ring = Over.Bind(static move => move.Face).Map(hit => Reached(hit, Width / 2d)).IfNone([]) };

    [Description("What a ball of the brush's size cuts out of every face of the piece near it, so the ring bends over an arris as the stroke does")]
    private Seq<Polyline> Reached(FaceHit hit, double radius) {
        PlacedObject piece = hit.Piece;
        using GeometryBase? shape = piece.Object.Geometry is Brep or Extrusion or Surface ? piece.Object.DuplicateGeometry() : null;
        using Brep? body = shape is not null && shape.Transform(piece.Placement) ? Brep.TryConvertBrep(shape) : null;
        BoundingBox ball = new(hit.At - new Vector3d(radius, radius, radius), hit.At + new Vector3d(radius, radius, radius));
        return Optional(body).Map(held => toSeq(held.Faces)
                .Filter(face => BoundingBox.Intersection(face.GetBoundingBox(accurate: false), ball).IsValid && face.ClosestPoint(hit.At, out _, out _))
                .Bind(face => Cut(face, hit.Frame, radius)).Strict())
            .Filter(static cut => !cut.IsEmpty).IfNone(() => Seq(new Polyline(Around(hit.Frame, radius))));
    }

    [Description("Part of the ring on one face. A face turned away from the brush, as the back of a wall, takes none")]
    private static Seq<Polyline> Cut(BrepFace face, Plane brush, double radius) {
        _ = face.ClosestPoint(brush.Origin, out double u, out double v);
        double reach = double.Sqrt(double.Max(0d, radius * radius - face.PointAt(u, v).DistanceToSquared(brush.Origin)));
        return reach > 0d && face.FrameAt(u, v, out Plane frame) && (face.OrientationIsReversed ? -1d : 1d) * frame.Normal * brush.Normal > -0.5d
            ? toSeq(Around(frame, reach).Map(On).GroupAdjacent(static at => at.IsSome))
                .Filter(static run => run.Key).Map(static run => new Polyline(toSeq(run).Somes())).Filter(static run => run.Count > 1).Strict()
            : [];

        Option<Point3d> On(Point3d at) {
            bool found = face.ClosestPoint(at, out double x, out double y);
            Vector3d away = at - face.PointAt(x, y);
            Vector3d normal = face.NormalAt(x, y);
            return Conversions.Present(found && face.IsPointOnFace(x, y) is not PointFaceRelation.Exterior && (away - away * normal * normal).Length <= Aside * reach, at - away);
        }
    }

    private static Seq<Point3d> Around(Plane frame, double radius)
        => toSeq(Range(0, Sides + 1)).Map(side => new Circle(frame, radius).PointAt(double.Tau * side / Sides)).Strict();

    // --- [DRAWING]

    internal Unit Draw(DisplayPipeline display, System.Drawing.Color color) {
        using Mesh strip = new SurfaceStroke(Guid.Empty, Laid.Map(static place => place.Point).Strict()).Strip(Units.Tolerances.Absolute);
        using DisplayMaterial paint = new(color, 0.6d);
        Conversions.Present(strip.Faces.Count > 0, strip).Iter(mesh => display.DrawMeshShaded(mesh, paint));
        Ring.Iter(line => display.DrawPolyline(line, color, 2));
        return Over.Bind(static move => move.Face).Iter(hit => display.Draw2dText(Units.Format(Width), color, hit.At + Width / 2d * hit.Frame.XAxis, middleJustified: false, 14));
    }
}
