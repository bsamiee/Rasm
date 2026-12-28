using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using LanguageExt.Traits.Domain;
using UnitsNet;

namespace Rasm.Imaging.Vectors;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly record struct VectorCurve(Vector2 Start, Vector2 StartControl, Vector2 EndControl, Vector2 End) {

    // --- [CURVES]

    public static VectorCurve Line(Vector2 start, Vector2 end) => new(start, Vector2.Lerp(start, end, 1f / 3f), Vector2.Lerp(start, end, 2f / 3f), end);

    public static VectorCurve Quadratic(Vector2 start, Vector2 control, Vector2 end) => new(start, Vector2.Lerp(start, control, 2f / 3f), Vector2.Lerp(end, control, 2f / 3f), end);

    public static Seq<VectorCurve> Arc(Vector2 start, Vector2 end, Vector2 radii, Angle turn, bool large, bool sweep) {
        Vector2 reach = Vector2.Abs(radii);
        return (start == end, reach.X * reach.Y) switch {
            (true, _) => [],
            (_, > 0f) => Turned(),
            _ => [Line(start, end)],
        };

        Seq<VectorCurve> Turned() {
            Complex axis = Complex.FromPolarCoordinates(1d, turn.Radians);
            Complex apart = (Unit(end) - Unit(start)) / 2d;
            double growth = double.Max(1d, apart.Magnitude);
            Complex half = apart / growth;
            double height = double.Sqrt(double.Max(0d, 1d - half.Magnitude * half.Magnitude));
            Complex center = half + half / half.Magnitude * Complex.ImaginaryOne * (large == sweep ? -height : height);
            double nearest = ((2d * half - center) / -center).Phase;
            double angle = (sweep, nearest) switch { (true, < 0d) => nearest + double.Tau, (false, > 0d) => nearest - double.Tau, _ => nearest };
            int count = int.Max(1, (int)double.Ceiling(double.Abs(angle) / (double.Pi / 2d) - 1e-9));
            Complex handle = Complex.ImaginaryOne * (4d / 3d * double.Tan(angle / count / 4d));
            return toSeq(Enumerable.Range(0, count)).Map(index => {
                (Complex first, Complex last) = (Spoke(index), Spoke(index + 1));
                return new VectorCurve(index is 0 ? start : Placed(first), Placed(first + handle * first), Placed(last - handle * last), index == count - 1 ? end : Placed(last));
            }).Strict();

            Complex Spoke(int index) => -center * Complex.FromPolarCoordinates(1d, angle * index / count);

            Complex Unit(Vector2 point) {
                Complex along = new Complex(point.X, point.Y) * Complex.Conjugate(axis);
                return new Complex(along.Real / reach.X, along.Imaginary / reach.Y);
            }

            Vector2 Placed(Complex spoke) {
                Complex moved = (spoke + center) * growth;
                Complex turned = new Complex(moved.Real * reach.X, moved.Imaginary * reach.Y) * axis;
                return start + new Vector2((float)turned.Real, (float)turned.Imaginary);
            }
        }
    }

    // --- [PLACEMENT]

    public VectorCurve Transformed(Matrix3x2 transform)
        => new(Vector2.Transform(Start, transform), Vector2.Transform(StartControl, transform), Vector2.Transform(EndControl, transform), Vector2.Transform(End, transform));

    internal Seq<Vector2> Extremes {
        get {
            (Vector2 first, Vector2 middle, Vector2 last) = (StartControl - Start, EndControl - StartControl, End - EndControl);
            Vector2 square = first - 2f * middle + last;
            Vector2 linear = 2f * (middle - first);
            Vector2 root = -0.5f * (linear + Vector2.CopySign(Vector2.SquareRoot(linear * linear - 4f * square * first), linear));
            (Vector2 one, Vector2 other) = (root / square, first / root);
            return Seq(one.X, one.Y, other.X, other.Y).Filter(static at => at is > 0f and < 1f).Map(At).Add(Start).Add(End).Strict();
        }
    }

    private Vector2 At(float share) {
        (Vector2 first, Vector2 middle, Vector2 last) = (Vector2.Lerp(Start, StartControl, share), Vector2.Lerp(StartControl, EndControl, share), Vector2.Lerp(EndControl, End, share));
        return Vector2.Lerp(Vector2.Lerp(first, middle, share), Vector2.Lerp(middle, last, share), share);
    }
}

public sealed record VectorSubpath(Seq<VectorCurve> Curves, bool Closed = false);

public sealed partial record VectorPath(params Seq<VectorSubpath> Subpaths) : DomainType<VectorPath, string> {
    private const string Number = @"[\s,]*(?<n>(?>[-+]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][-+]?[0-9]+)?))";
    private const string Flag = @"[\s,]*(?<n>[01])";

    private readonly record struct Pen(Seq<VectorSubpath> Drawn, Seq<VectorCurve> Curves, Vector2 Start, Vector2 At, Vector2 Cubic, Vector2 Quadratic) {
        internal Seq<VectorSubpath> Lifted => Curves.IsEmpty ? Drawn : Drawn.Add(new VectorSubpath(Curves));

        internal Pen Moved(Vector2 to) => new(Lifted, [], to, to, to, to);

        internal Pen Closed()
            => new(Drawn.Add(new VectorSubpath(At == Start && !Curves.IsEmpty ? Curves : Curves.Add(VectorCurve.Line(At, Start)), Closed: true)), [], Start, Start, Start, Start);

        internal Pen Curved(VectorCurve curve) => this with { Curves = Curves.Add(curve), At = curve.End, Cubic = curve.End, Quadratic = curve.End };

        internal Pen Followed(char verb, float[] numbers) {
            Pen pen = this;
            Vector2 origin = char.IsAsciiLetterLower(verb) ? At : Vector2.Zero;
            return (char.ToUpperInvariant(verb), numbers) switch {
                ('M', [var x, var y]) => Moved(Placed(x, y)),
                ('L', [var x, var y]) => Straight(Placed(x, y)),
                ('H', [var x]) => Straight(new Vector2(origin.X + x, At.Y)),
                ('V', [var y]) => Straight(new Vector2(At.X, origin.Y + y)),
                ('C', [var firstX, var firstY, var lastX, var lastY, var x, var y]) => Bent(Placed(firstX, firstY), Placed(lastX, lastY), Placed(x, y)),
                ('S', [var lastX, var lastY, var x, var y]) => Bent(Cubic, Placed(lastX, lastY), Placed(x, y)),
                ('Q', [var controlX, var controlY, var x, var y]) => Arched(Placed(controlX, controlY), Placed(x, y)),
                ('T', [var x, var y]) => Arched(Quadratic, Placed(x, y)),
                ('A', [var across, var down, var turn, var large, var sweep, var x, var y]) => VectorCurve.Arc(At, Placed(x, y), new Vector2(across, down), Angle.FromDegrees(turn), large is 1f, sweep is 1f)
                    .Fold(this, static (held, curve) => held.Curved(curve)),
                _ => Closed(),
            };

            Vector2 Placed(float x, float y) => origin + new Vector2(x, y);

            Pen Straight(Vector2 end) => pen.Curved(VectorCurve.Line(pen.At, end));

            Pen Bent(Vector2 first, Vector2 last, Vector2 end) => pen.Curved(new VectorCurve(pen.At, first, last, end)) with { Cubic = 2f * end - last };

            Pen Arched(Vector2 control, Vector2 end) => pen.Curved(VectorCurve.Quadratic(pen.At, control, end)) with { Quadratic = 2f * end - control };
        }
    }

    // --- [PATH_DATA]

    [GeneratedRegex($@"\G[\s,]*(?:(?<verb>[Aa])(?:(?:{Number}){{3}}(?:{Flag}){{2}}(?:{Number}){{2}})+|(?<verb>[MmLlHhVvCcSsQqTt])(?:{Number})+|(?<verb>[Zz]))", RegexOptions.CultureInvariant)]
    private static partial Regex Commands();

    public static Fin<VectorPath> From(string value) {
        Seq<(int Length, char Verb, float[] Numbers)> commands = toSeq(Commands().Matches(value).Select(static command => (command.Length, command.Groups["verb"].ValueSpan[0],
            command.Groups["n"].Captures.Select(static number => float.Parse(number.ValueSpan, NumberStyles.Float, CultureInfo.InvariantCulture)).ToArray()))).Strict();
        int read = commands.Map(static (command, index) => (command, index)).TakeWhile(static row => row.command.Numbers.Length % Arity(row.command.Verb) is 0
            && row.command.Numbers.All(float.IsFinite) && (row.index > 0 || row.command.Verb is 'M' or 'm')).Sum(static row => row.command.Length);
        return Fault.Unless(read == value.AsSpan().TrimEnd().Length, ImagingReason.Malformed, value[read..].TrimStart()).Map(_ => new VectorPath(commands
            .Fold(default(Pen), static (pen, command) => command.Numbers switch {
                [] => pen.Followed(command.Verb, []),
                var numbers => numbers.Chunk(Arity(command.Verb)).Index().Aggregate(pen, (held, part) => held.Followed((command.Verb, part.Index) switch {
                    ('M', > 0) => 'L',
                    ('m', > 0) => 'l',
                    var (verb, _) => verb,
                }, part.Item)),
            }).Lifted.Strict()));

        static int Arity(char verb) => char.ToUpperInvariant(verb) switch { 'H' or 'V' => 1, 'S' or 'Q' => 4, 'C' => 6, 'A' => 7, _ => 2 };
    }

    public string To()
        => string.Join(' ', Subpaths.Filter(static subpath => !subpath.Curves.IsEmpty).Bind(static subpath =>
            Seq(string.Create(CultureInfo.InvariantCulture, $"M {subpath.Curves[0].Start.X} {subpath.Curves[0].Start.Y}"))
                + subpath.Curves.Map(static curve => string.Create(CultureInfo.InvariantCulture,
                    $"C {curve.StartControl.X} {curve.StartControl.Y} {curve.EndControl.X} {curve.EndControl.Y} {curve.End.X} {curve.End.Y}"))
                + (subpath.Closed ? Seq("Z") : [])));

    // --- [PLACEMENT]

    public Option<RectangleF> Bounds {
        get {
            return Subpaths.Bind(static subpath => subpath.Curves).Bind(static curve => curve.Extremes).Strict() switch {
                [] => None,
                var reached => Between(
                    reached.Fold(new Vector2(float.PositiveInfinity), static (low, point) => Vector2.Min(low, point)),
                    reached.Fold(new Vector2(float.NegativeInfinity), static (high, point) => Vector2.Max(high, point))),
            };

            static RectangleF Between(Vector2 low, Vector2 high) => RectangleF.FromLTRB(low.X, low.Y, high.X, high.Y);
        }
    }

    public VectorPath Transformed(Matrix3x2 transform)
        => new(Subpaths.Map(subpath => subpath with { Curves = subpath.Curves.Map(curve => curve.Transformed(transform)).Strict() }).Strict());
}
