using System.ComponentModel;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Digests;
using Rhino;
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
