using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.PlugIns.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[JsonConverter(typeof(StrokePointJson))]
public readonly record struct StrokePoint(Point3d At, Vector3d Normal, double Width, double Pressure) {
    public bool Corner { get; init; }

    internal static StrokePoint Between(StrokePoint from, StrokePoint to, double share)
        => new(from.At + share * (to.At - from.At), Unit(from.Normal + share * (to.Normal - from.Normal)),
            double.Lerp(from.Width, to.Width, share), double.Lerp(from.Pressure, to.Pressure, share));

    internal StrokePoint Transformed(Transform move, Transform turned) {
        Vector3d normal = turned * Normal;
        double spread = Normal.IsZero ? double.Cbrt(double.Abs(move.Determinant)) : double.Sqrt(double.Abs(move.Determinant) * normal.Length);
        return this with { At = move * At, Normal = Unit(normal), Width = Width * spread };
    }

    private static Vector3d Unit(Vector3d way) => way.Length is > 0d and var length ? way / length : Vector3d.Zero;
}

public sealed record SurfaceStroke(Guid Id, Seq<StrokePoint> Points) {
    private const double Visible = 1d / 40d;

    private Seq<(StrokePoint From, StrokePoint To)> Runs => Points switch {
        [var only] => Seq((only, only)),
        var points => points.Zip(points.Skip(1)).Strict(),
    };

    public static Fin<SurfaceStroke> Along(Guid id, Curve curve, double width, Tolerances tolerances, Func<Point3d, Option<Vector3d>>? normal = null) {
        using PolylineCurve? run = curve.ToPolyline(tolerances.Absolute, tolerances.Angle, minimumLength: 0d, maximumLength: 0d);
        return Conversions.Required(run, subject: curve.ObjectType).Map(held => {
            Seq<Point3d> places = toSeq(held.ToPolyline()).Strict();
            return new SurfaceStroke(id, places.Map((at, index) => new StrokePoint(at, (normal ?? (static _ => None))(at).IfNone(Vector3d.Zero), width, 1d) {
                Corner = index > 0 && index < places.Count - 1
                    && Conversions.Present(Vector3d.VectorAngle(at - places[index - 1], places[index + 1] - at)).Exists(angle => angle > 2d * tolerances.Angle),
            }).Strict()).Reduced();
        });
    }

    // --- [READING]

    public (double Past, int Index) Nearest(Point3d at)
        => Runs.Map((run, index) => {
            double share = Fraction(run.From, run.To, at);
            StrokePoint near = StrokePoint.Between(run.From, run.To, share);
            return (Past: near.At.DistanceTo(at) - near.Width / 2d, Index: share > 0.5d ? index + 1 : index);
        }).Fold((Past: double.PositiveInfinity, Index: 0), static (best, next) => next.Past < best.Past ? next : best);

    private static double Fraction(StrokePoint from, StrokePoint to, Point3d at)
        => new Line(from.At, to.At) is { Length: > 0d } line ? double.Clamp(line.ClosestParameter(at), 0d, 1d) : 0d;

    public Mesh Strip(double lift = 0d) {
        Mesh strip = new();
        Runs.Iter(run => {
            Vector3d normal = run.From.Corner ? run.To.Normal : run.From.Normal;
            Vector3d side = Vector3d.CrossProduct(normal, run.To.At - run.From.At) is { Length: > 0d and var length } across ? across / length : Vector3d.Zero;
            int first = strip.Vertices.Count;
            Seq(run.From, run.To).Iter(point => {
                _ = strip.Vertices.Add(point.At + lift * normal + point.Width / 2d * side);
                _ = strip.Vertices.Add(point.At + lift * normal - point.Width / 2d * side);
            });
            _ = strip.Faces.AddFace(first, first + 1, first + 3, first + 2);
        });
        return strip;
    }

    // --- [EDITS]

    public Fin<SurfaceStroke> Transformed(Transform move)
        => Fault.Unless(move.TryGetInverse(out Transform back), RhinoReason.Unsupported, move).Map(_ => {
            Transform turned = back.Transpose();
            return this with { Points = Points.Map(point => point.Transformed(move, turned)).Strict() };
        });

    public SurfaceStroke Widened(double factor) => this with { Points = Points.Map(point => point with { Width = point.Width * factor }).Strict() };

    public Seq<SurfaceStroke> Erased(SurfaceStroke eraser)
        => toSeq(eraser.Dabs.Fold(Runs, static (runs, dab) => runs.Bind(run => Outside(run.From, run.To, dab.At, dab.Width / 2d)).Strict())
                .Segment(static (run, before, _) => run.From.At != before.To.At))
            .Map((part, index) => new SurfaceStroke(index is 0 ? Id : ContentKeys.Of(nameof(Erased), hash => hash.Id(Id).Number(part[0].From.At.X).Number(part[0].From.At.Y).Number(part[0].From.At.Z)).Id,
                toSeq(part).Map(static run => run.From).Add(part[^1].To).Strict())).Strict();

    private Seq<StrokePoint> Dabs
        => Runs.Bind(static run => {
            int steps = int.Max(1, (int)double.Ceiling(4d * run.From.At.DistanceTo(run.To.At) / double.Max(double.Min(run.From.Width, run.To.Width), double.Epsilon)));
            return toSeq(Range(0, steps + 1)).Map(step => StrokePoint.Between(run.From, run.To, (double)step / steps));
        }).Strict();

    private static Seq<(StrokePoint From, StrokePoint To)> Outside(StrokePoint from, StrokePoint to, Point3d middle, double radius) {
        (Vector3d way, Vector3d away) = (to.At - from.At, from.At - middle);
        (double square, double along, double beyond) = (way * way, way * away, away * away - radius * radius);
        double met = along * along - square * beyond;
        (double enters, double leaves) = square > 0d && met > 0d ? ((-along - double.Sqrt(met)) / square, (-along + double.Sqrt(met)) / square)
            : beyond < 0d ? (double.NegativeInfinity, double.PositiveInfinity) : (1d, 1d);
        return enters >= 1d || leaves <= 0d ? Seq((from, to))
            : (enters > 0d ? Seq((From: from, To: StrokePoint.Between(from, to, enters))) : []) + (leaves < 1d ? Seq((From: StrokePoint.Between(from, to, leaves), To: to)) : []);
    }

    public SurfaceStroke Joined(SurfaceStroke next) {
        return (Points, next.Points) switch {
            ([], _) => this with { Points = next.Points },
            (_, []) => this,
            _ => this with { Points = JoinedPoints() },
        };

        Seq<StrokePoint> JoinedPoints() {
            (Seq<StrokePoint> left, Seq<StrokePoint> right) = (from first in Seq(Points, Points.Rev())
                                                               from second in Seq(next.Points, next.Points.Rev())
                                                               select (First: first, Second: second)).AsEnumerable().MinBy(static pair => pair.First[^1].At.DistanceTo(pair.Second[0].At));
            return (left + right).Strict();
        }
    }

    public SurfaceStroke Reduced() {
        return Points.Count < 3 ? this : this with { Points = Points[0].Cons(Kept(0, Points.Count - 1)).Add(Points[^1]).Strict() };

        Seq<StrokePoint> Kept(int from, int to) {
            (int at, double strays) = toSeq(Range(from + 1, to - from - 1)).Map(index => (At: index, Strays: Strays(Points[index], Points[from], Points[to])))
                .Fold((At: from, Strays: 0d), static (most, next) => next.Strays > most.Strays ? next : most);
            return strays > Visible * Points[at].Width ? (Kept(from, at).Add(Points[at]) + Kept(at, to)).Strict() : [];
        }

        static double Strays(StrokePoint point, StrokePoint from, StrokePoint to) {
            StrokePoint near = StrokePoint.Between(from, to, Fraction(from, to, point.At));
            return point.Corner ? double.PositiveInfinity
                : near.At.DistanceTo(point.At) + double.Abs(near.Width - point.Width) / 2d + double.Abs(near.Pressure - point.Pressure) * point.Width / 2d;
        }
    }
}

file sealed class StrokePointJson : JsonConverter<StrokePoint> {
    public override StrokePoint Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => JsonSerializer.Deserialize<double[]>(ref reader, options) is [var x, var y, var z, var across, var up, var outward, var width, var pressure, var corner]
            ? new StrokePoint(new Point3d(x, y, z), new Vector3d(across, up, outward), width, pressure) { Corner = corner is not 0d }
            : throw new JsonException($"{nameof(StrokePoint)} holds no place, normal, width, pressure and corner");

    public override void Write(Utf8JsonWriter writer, StrokePoint value, JsonSerializerOptions options) {
        writer.WriteStartArray();
        Seq(value.At.X, value.At.Y, value.At.Z).Iter(writer.WriteNumberValue);
        Seq(value.Normal.X, value.Normal.Y, value.Normal.Z, value.Width, value.Pressure, value.Corner ? 1d : 0d).Iter(number => writer.WriteNumberValue((float)number));
        writer.WriteEndArray();
    }
}

public sealed record BrushStroke(SurfaceStroke Stroke, Seq<PlacedObject> On, UnitsNet.Length Width, bool Erases);

public sealed record StrokeRequest(UnitsNet.Length Width) : Request<BrushStroke> {
    public PointRequest Point { get; init; } = new();
    public bool Straight { get; init; }
    public Func<UnitsNet.Length, IO<Unit>> Resized { get; init; } = static _ => unitIO;

    public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<BrushStroke, IO<T>> answered)
        => DocumentUnits.Read(doc).Bind(units => {
            HeldBrush held = new(Quantities.As(Width, units.Length), units);
            IO<HeldBrush> Apply(Func<HeldBrush, HeldBrush> change) => IO.lift(() => held = change(held)).OnMainThread;
            IO<Unit> sampled = Pointer.Dragged(doc).Within(sample => Apply(brush => brush.Sampled(sample)).Map(unit));
            IO<Unit> keyed = HeldKeys.Pressed.Choose(HeldBrush.Factor).Within(factor => Apply(brush => brush.Resized(factor))
                .Bind(brush => Resized(Quantities.From(brush.Width, units.Length))) >> IO.lift(doc.Views.Redraw).OnMainThread);
            PointRequest request = (Point.Faces.IsSome ? Point : Point.OnFaces(static _ => true)) with {
                OnMouseUp = true,
                Guide = new Guide { Permits = GuidePermits.None, Cursor = CursorStyle.CrossHair, SnapsToCurves = false },
            };
            return (sampled >> keyed).Asking(_ => request
                .OnMouseDown(_ => Apply(static brush => brush.Pressed()).Map(unit))
                .OnMouseMove(pick => Apply(brush => brush.Moved(doc, pick, Straight)).Map(unit))
                .OnDynamicDraw(args => IO.lift(() => held.Draw(args.Display, args.Source.DynamicDrawColor)))
                .Ask(doc, prompt, _ => IO.lift(() => held.Finished()).OnMainThread.Bind(answered)));
        });
}

file sealed record BrushPlace(StrokePoint Point, FaceHit Hit);

file sealed record HeldBrush(double Width, DocumentUnits Units) {
    private const double Spacing = 1d / 4d;
    private const double Aside = 1d / 50d;
    private const int Sides = 72;

    private static readonly double s_step = double.Exp2(1d / 4d);

    private Seq<BrushPlace> Laid { get; init; }
    private Seq<PenSample> Pen { get; init; }
    private Option<PointPick> Over { get; init; }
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

    internal HeldBrush Moved(RhinoDoc doc, PointPick move, bool straight) {
        bool ruled = straight != move.Keys.HasFlag(HeldKey.Shift);
        HeldBrush moved = move.Face.Filter(_ => Down && move.Keys.HasFlag(HeldKey.LeftButton))
            .Map(hit => (ruled ? this : Passed(doc, move, hit)).To(hit, Firmness(Pen.Last), ruled)).IfNone(this);
        return (moved with { Over = Some(move), Pen = [] }).Ringed();
    }

    internal Fin<BrushStroke> Finished()
        => Fault.Unless(!Laid.IsEmpty, RhinoReason.Nothing, nameof(BrushStroke)).Map(_ => new BrushStroke(
            new SurfaceStroke(Guid.CreateVersion7(), Laid.Map(static place => place.Point).Strict()).Reduced(),
            toSeq(Laid.Map(static place => place.Hit.Piece).DistinctBy(static piece => piece.Path)).Strict(), Quantities.From(Width, Units.Length), Erases));

    private double Firmness(Option<PenSample> sample) => sample.Map(static held => held.Pressure).IfNone(Pressure);

    // --- [PATH]

    private HeldBrush Passed(RhinoDoc doc, PointPick move, FaceHit next)
        => (from last in Laid.Last
            from view in move.View
            where Pen.Count > 1
            from passed in Viewports.Read(Some(doc), view.Viewport, row =>
                Some(Pen.Init.Filter(sample => view.ParentView == Some(sample.View)).Fold(this, (brush, sample) =>
                    Viewports.Sight(row.Viewport, sample.Client).Bind(ray => Seen(ray, last.Hit, next)).Map(hit => brush.To(hit, sample.Pressure, straight: false)).IfNone(brush))))
            select passed).IfNone(this);

    private Option<FaceHit> Seen(Line ray, FaceHit before, FaceHit after)
        => Optional(Seq(before, after).Choose(face => Intersection.LinePlane(ray, face.Frame, out double at) ? face.Nearest(ray.PointAt(at), Units.Tolerances.Absolute) : None)
            .AsEnumerable().MinBy(hit => ray.DistanceTo(hit.At, limitToFiniteSegment: false)));

    private HeldBrush To(FaceHit hit, double pressure, bool straight) {
        BrushPlace next = new(new StrokePoint(hit.At, hit.Frame.Normal, Width, pressure), hit);
        int anchor = Anchor.IfNone(Laid.Count);
        bool loose = Laid is [.., var before, var last] && !last.Point.Corner && before.Point.At.DistanceTo(last.Point.At) < Spacing * last.Point.Width;
        Seq<BrushPlace> kept = (straight ? Laid.Take(anchor) : loose ? Laid.Take(Laid.Count - 1) : Laid).Strict();
        return this with { Laid = (kept + kept.Last.Bind(last => Arris(last, next)).ToSeq()).Add(next).Strict(), Anchor = Conversions.Present(straight, anchor), Pressure = pressure };
    }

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

    private static Seq<Polyline> Reached(FaceHit hit, double radius) {
        PlacedObject piece = hit.Piece;
        using GeometryBase? shape = piece.Object.Geometry is Brep or Surface ? piece.Object.DuplicateGeometry() : null;
        GeometryBase? placed = shape?.Transform(piece.Placement) is true ? shape : null;
        using Brep? converted = placed is Surface surface ? Brep.TryConvertBrep(surface) : null;
        BoundingBox ball = new(hit.At - new Vector3d(radius, radius, radius), hit.At + new Vector3d(radius, radius, radius));
        return Optional(placed is Brep brep ? brep : converted).Map(held => toSeq(held.Faces)
                .Filter(face => !ball.IsDisjoint(face.GetBoundingBox(accurate: false)))
                .Bind(face => Cut(face, hit.Frame, radius)).Strict())
            .Filter(static cut => !cut.IsEmpty).IfNone(() => Around(hit.Frame, radius).ToSeq());
    }

    private static Seq<Polyline> Cut(BrepFace face, Plane brush, double radius) {
        double reach = face.ClosestPoint(brush.Origin, out double u, out double v)
            ? double.Sqrt(double.Max(0d, radius * radius - face.PointAt(u, v).DistanceToSquared(brush.Origin))) : 0d;
        return reach > 0d && face.FrameAt(u, v, out Plane frame) && (face.OrientationIsReversed ? -1d : 1d) * frame.Normal * brush.Normal > -0.5d
            ? toSeq(Around(frame, reach).ToSeq().Bind(static ring => toSeq(ring)).Map(On).GroupAdjacent(static at => at.IsSome))
                .Filter(static run => run.Key).Map(static run => new Polyline(toSeq(run).Somes())).Filter(static run => run.Count > 1).Strict()
            : [];

        Option<Point3d> On(Point3d at) => face.ClosestPoint(at, out double x, out double y) && face.IsPointOnFace(x, y) is not PointFaceRelation.Exterior
                ? Projected(face.PointAt(x, y), at, face.NormalAt(x, y)) : None;

        Option<Point3d> Projected(Point3d projected, Point3d target, Vector3d normal) {
            Vector3d away = target - projected;
            return Conversions.Present((away - away * normal * normal).Length <= Aside * reach, projected);
        }
    }

    private static Option<Polyline> Around(Plane frame, double radius) => Optional(Polyline.CreateInscribedPolygon(new Circle(frame, radius), Sides));

    // --- [DRAWING]

    internal Unit Draw(DisplayPipeline display, System.Drawing.Color color) {
        using Mesh strip = new SurfaceStroke(Guid.Empty, Laid.Map(static place => place.Point).Strict()).Strip(Units.Tolerances.Absolute);
        using DisplayMaterial paint = new(color, 0.6d);
        Conversions.Present(strip.Faces.Count > 0, strip).Iter(mesh => display.DrawMeshShaded(mesh, paint));
        Ring.Iter(line => display.DrawPolyline(line, color, 2));
        return Over.Bind(static move => move.Face).Iter(hit => display.Draw2dText(Units.Format(Width), color, hit.At + Width / 2d * hit.Frame.XAxis, middleJustified: false, 14));
    }
}
