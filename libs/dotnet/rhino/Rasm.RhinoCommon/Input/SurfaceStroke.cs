using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Viewport;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.Geometry.Intersect;
using Rhino.UI;
using SuperLinq;

namespace Rasm.RhinoCommon.Input;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("""
    Place on a stroke in document units: its middle, the outward normal of the surface there, its whole width, and how firm it is from 0 to 1.
    Without a normal the stroke lies on no surface, and marks every side within its reach
    """)]
[JsonConverter(typeof(StrokePointJson))]
public readonly record struct StrokePoint(Point3d At, Vector3d Normal, double Width, double Pressure) {
    [Description("Turns sharply here, as over an arris, in place of curving through")]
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

[Description("""
    Stroke of a brush over the surfaces of a model. Distances from it are measured in space, so it runs over an arris, a seam and the gap to the next object.
    The id stays through edits, also where several objects hold the same stroke
    """)]
public sealed record SurfaceStroke(Guid Id, Seq<StrokePoint> Points) {
    private const double Visible = 1d / 40d;

    private Seq<(StrokePoint From, StrokePoint To)> Runs => Points switch {
        [var only] => Seq((only, only)),
        var points => points.Zip(points.Skip(1)).Strict(),
    };

    // --- [CONSTRUCTION]

    [Description("Runs along a curve at one width. Without normals, as for an arris, it marks every face it reaches")]
    public static Fin<SurfaceStroke> Along(Guid id, Curve curve, double width, Tolerances tolerances, Func<Point3d, Option<Vector3d>>? normal = null) {
        using PolylineCurve? run = curve.ToPolyline(tolerances.Absolute, tolerances.Angle, minimumLength: 0d, maximumLength: 0d);
        return Conversions.Required(run, subject: curve.ObjectType).Map(held => {
            Seq<Point3d> places = toSeq(held.ToPolyline()).Strict();
            return new SurfaceStroke(id, places.Map((at, index) => new StrokePoint(at, (normal ?? (static _ => None))(at).IfNone(Vector3d.Zero), width, 1d) {
                Corner = index > 0 && index < places.Count - 1
                    && Vector3d.VectorAngle(at - places[index - 1], places[index + 1] - at) > 2d * tolerances.Angle,
            }).Strict()).Reduced();
        });
    }

    // --- [READING]

    [Description("How far a place lies past the edge of the stroke, below 0 within it, and which of its points is nearest")]
    public (double Past, int Index) Nearest(Point3d at)
        => Runs.Map((run, index) => {
            Line line = new(run.From.At, run.To.At);
            double share = line.Length > 0d ? double.Clamp(line.ClosestParameter(at), 0d, 1d) : 0d;
            StrokePoint near = StrokePoint.Between(run.From, run.To, share);
            return (Past: near.At.DistanceTo(at) - near.Width / 2d, Index: share > 0.5d ? index + 1 : index);
        }).Fold((Past: double.PositiveInfinity, Index: 0), static (best, next) => next.Past < best.Past ? next : best);

    [Description("The stroke as a strip that lies this far over its surface")]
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

    [Description("What is left where the middle of another stroke of an eraser's width did not pass. The first part keeps the id of the stroke")]
    public Seq<SurfaceStroke> Erased(SurfaceStroke eraser)
        => toSeq(eraser.Dabs.Fold(Runs, static (runs, dab) => runs.Bind(run => Outside(run.From, run.To, dab.At, dab.Width / 2d)).Strict())
                .Segment(static (run, before, _) => run.From.At != before.To.At))
            .Map((part, index) => new SurfaceStroke(index is 0 ? Id : ContentKeys.Of(nameof(Erased), hash => hash.Id(Id).Number(part[0].From.At.X).Number(part[0].From.At.Y).Number(part[0].From.At.Z)).Id,
                toSeq(part).Map(static run => run.From).Add(part[^1].To).Strict())).Strict();

    [Description("Round marks close enough together to stand for the whole stroke")]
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
            : (enters > 0d ? Seq((from, StrokePoint.Between(from, to, enters))) : []) + (leaves < 1d ? Seq((StrokePoint.Between(from, to, leaves), to)) : []);
    }

    [Description("One stroke out of two, run together where their ends are nearest")]
    public SurfaceStroke Joined(SurfaceStroke next)
        => (Points, next.Points) switch {
            ([], _) => this with { Points = next.Points },
            (_, []) => this,
            _ => this with {
                Points = toSeq((from first in Seq(Points, Points.Rev())
                                from second in Seq(next.Points, next.Points.Rev())
                                select (First: first, Second: second)).OrderBy(static pair => pair.First[^1].At.DistanceTo(pair.Second[0].At)))
                    .Head.Map(static pair => (pair.First + pair.Second).Strict()).IfNone(Points),
            },
        };

    [Description("Leaves out the points nobody would miss at the width of the stroke")]
    public SurfaceStroke Reduced() {
        return Points.Count < 3 ? this : this with { Points = (Points[0].Cons(Kept(0, Points.Count - 1)).Add(Points[^1])).Strict() };

        Seq<StrokePoint> Kept(int from, int to) {
            (int at, double strays) = toSeq(Range(from + 1, to - from - 1)).Map(index => (At: index, Strays: Strays(Points[index], Points[from], Points[to])))
                .Fold((At: from, Strays: 0d), static (most, next) => next.Strays > most.Strays ? next : most);
            return strays > Visible * Points[at].Width ? (Kept(from, at).Add(Points[at]) + Kept(at, to)).Strict() : [];
        }

        static double Strays(StrokePoint point, StrokePoint from, StrokePoint to) {
            Line line = new(from.At, to.At);
            StrokePoint near = StrokePoint.Between(from, to, line.Length > 0d ? double.Clamp(line.ClosestParameter(point.At), 0d, 1d) : 0d);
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
