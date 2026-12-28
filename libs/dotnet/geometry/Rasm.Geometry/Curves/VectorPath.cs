using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Runtime.Intrinsics;
using System.Text.RegularExpressions;
using LanguageExt.Traits.Domain;
using MathNet.Numerics;

namespace Rasm.Geometry.Curves;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EllipticalArc(
    Complex Center,
    [property: Description("Half axis at angle 0")] Complex AxisX,
    [property: Description("Half axis a quarter turn on")] Complex AxisY,
    [property: Description("Radians from the first half axis toward the second")] double Start,
    [property: Description("Radians the arc turns through, negative from the second half axis toward the first")] double Sweep) {
    internal Seq<double> Turns
        => Seq(double.Atan2(AxisY.Real, AxisX.Real), double.Atan2(AxisY.Imaginary, AxisX.Imaginary))
            .Bind(static angle => Seq(angle, angle + double.Pi))
            .Map(angle => Euclid.Modulus((angle - Start) * double.Sign(Sweep), double.Tau) / double.Abs(Sweep))
            .Filter(static share => share is > 0d and < 1d);

    public Complex At(double share) {
        (double sine, double cosine) = double.SinCos(Start + Sweep * share);
        return Center + cosine * AxisX + sine * AxisY;
    }

    internal Complex Slope(double share) {
        (double sine, double cosine) = double.SinCos(Start + Sweep * share);
        return Sweep * (cosine * AxisY - sine * AxisX);
    }

    internal Seq<VectorSegment> Cubics(Complex end, double tolerance) {
        double radius = double.Max(Complex.Abs(AxisX), Complex.Abs(AxisY));
        double quarters = double.Abs(Sweep) / (double.Pi / 2d);
        double stray = 2d / 27d / double.Pow(double.Cos(double.Pi / 8d), 2d) * radius / double.MaxNumber(tolerance, radius * Precision.DoublePrecision);
        int count = int.Max(1, (int)double.Ceiling(double.Max(quarters - 1e-9d, quarters * double.Pi / 8d * double.RootN(stray, 6))));
        double handle = 4d / 3d * double.Tan(Sweep / count / 4d) / Sweep;
        return toSeq(Enumerable.Range(0, count)).Map<VectorSegment>(index => {
            (double from, double to) = ((double)index / count, (index + 1d) / count);
            Complex last = index == count - 1 ? end : At(to);
            return new VectorSegment.Cubic(At(from) + handle * Slope(from), last - handle * Slope(to), last);
        }).Strict();
    }
}

public closed record VectorSegment(Complex End) {
    internal const double Roundoff = 1e-12d;

    private sealed record Trace(Func<double, Complex> At, Func<double, Complex> Slope, Seq<double> Turns);

    public sealed record Line(Complex End) : VectorSegment(End);

    public sealed record Quadratic(Complex Control, Complex End) : VectorSegment(End) {
        [Description("Positive weight of the control point relative to both ends, one for a polynomial")]
        public double Weight { get; init; } = 1d;
    }

    public sealed record Cubic(Complex StartControl, Complex EndControl, Complex End) : VectorSegment(End);

    [Description("Arc of an ellipse whose radii grow together where they are too short to reach the end")]
    public sealed record Arc(
        double RadiusX,
        double RadiusY,
        [property: Description("Degrees from the x axis of the path to the x axis of the ellipse")] double RotationDegrees,
        [property: Description("Takes the way round of more than half a turn")] bool Large,
        [property: Description("Turns from the x axis toward the y axis")] bool Sweep,
        Complex End) : VectorSegment(End) {
        [Description("The arc about its center, none where it ends at its start or a radius of 0 makes it a line")]
        public Option<EllipticalArc> Centered(Complex start) {
            (double across, double down) = (double.Abs(RadiusX), double.Abs(RadiusY));
            Complex axis = Complex.FromPolarCoordinates(1d, double.DegreesToRadians(RotationDegrees));
            Complex chord = (End - start) / 2d;
            Complex along = chord * Complex.Conjugate(axis);
            Complex reach = new(along.Real / across, along.Imaginary / down);
            double growth = double.Max(1d, Complex.Abs(reach));
            return start != End && across > 0d && down > 0d && double.IsFinite(growth) ? Some(Turned()) : None;

            EllipticalArc Turned() {
                Complex half = reach / growth;
                double length = Complex.Abs(half);
                double height = double.Sqrt(double.Max(0d, (1d - length) * (1d + length)));
                Complex center = half / length * Complex.ImaginaryOne * (Large == Sweep ? -height : height);
                (Complex x, Complex y) = (across * growth * axis, down * growth * Complex.ImaginaryOne * axis);
                double turn = 2d * double.Atan2(length, height);
                return new(start + chord + center.Real * x + center.Imaginary * y, x, y, (-half - center).Phase, (Large ? double.Tau - turn : turn) * (Sweep ? 1d : -1d));
            }
        }

        internal Arc Transformed(Complex x, Complex y, Complex end) {
            (double across, double down) = (double.Abs(RadiusX), double.Abs(RadiusY));
            (Complex turning, Complex mirroring) = ((x - Complex.ImaginaryOne * y) / 2d, (x + Complex.ImaginaryOne * y) / 2d);
            (double turned, double mirrored) = (Complex.Abs(turning), Complex.Abs(mirroring));
            (double width, double height, double degrees) = (double.Min(turned, mirrored) > Roundoff * double.Max(turned, mirrored), turned > mirrored) switch {
                (false, true) => (across * turned, down * turned, RotationDegrees + double.RadiansToDegrees(turning.Phase)),
                (false, false) => (across * mirrored, down * mirrored, double.RadiansToDegrees(mirroring.Phase) - RotationDegrees),
                (true, _) => Stretched(),
            };
            return new(width, height, width == height ? 0d : degrees, Large, Sweep != (mirrored > turned), end);

            (double X, double Y, double Degrees) Stretched() {
                Complex against = mirroring * Complex.FromPolarCoordinates(1d, -2d * double.DegreesToRadians(RotationDegrees));
                (double mean, double apart) = ((across + down) / 2d, (across - down) / 2d);
                (Complex forward, Complex backward) = (turning * mean + against * apart, turning * apart + against * mean);
                (double longer, double shorter) = (Complex.Abs(forward) + Complex.Abs(backward), double.Abs(Complex.Abs(forward) - Complex.Abs(backward)));
                Complex doubled = forward * backward;
                return across >= down
                    ? (longer, shorter, RotationDegrees + double.RadiansToDegrees(doubled.Phase) / 2d)
                    : (shorter, longer, RotationDegrees + double.RadiansToDegrees((-doubled).Phase) / 2d);
            }
        }
    }

    // --- [PLACEMENT]

    internal VectorSegment Transformed(Func<Complex, Complex> place, Complex x, Complex y)
        => this switch {
            Line => new Line(place(End)),
            Quadratic quadratic => quadratic with { Control = place(quadratic.Control), End = place(End) },
            Cubic { StartControl: var first, EndControl: var last } => new Cubic(place(first), place(last), place(End)),
            Arc arc => arc.Transformed(x, y, place(End)),
        };

    // --- [MEASURES]

    internal double Length(Complex start) {
        Func<double, Complex> slope = Traced(start).Slope;
        return this is Line ? Complex.Abs(End - start) : Integrate.GaussKronrod(share => Complex.Abs(slope(share)), 0d, 1d, 1e-10d);
    }

    internal Seq<Complex> Extremes(Complex start) {
        Trace trace = Traced(start);
        return trace.Turns.Map(trace.At).Add(End);
    }

    private Trace Traced(Complex start) {
        return this is Quadratic quadratic ? Conic(quadratic.Control, quadratic.Weight) : (this is Arc arc ? arc.Centered(start) : None).Match(
            Some: static held => new Trace(held.At, held.Slope, held.Turns),
            None: () => {
                Cubic curve = Elevated(start);
                (Complex first, Complex middle, Complex last) = (curve.StartControl - start, curve.EndControl - curve.StartControl, End - curve.EndControl);
                return new Trace(
                    share => {
                        double rest = 1d - share;
                        return rest * rest * rest * start + 3d * rest * rest * share * curve.StartControl + 3d * rest * share * share * curve.EndControl + share * share * share * End;
                    },
                    share => 3d * ((1d - share) * (1d - share) * first + 2d * share * (1d - share) * middle + share * share * last),
                    Turning(first.Real, middle.Real, last.Real) + Turning(first.Imaginary, middle.Imaginary, last.Imaginary));
            });

        Trace Conic(Complex control, double weight) {
            (Complex first, Complex middle, Complex last) = (weight * (control - start), (End - start) / 2d, weight * (End - control));
            return new Trace(
                t => ((1d - t) * (1d - t) * start + 2d * weight * t * (1d - t) * control + t * t * End) / Depth(t),
                t => 2d * ((1d - t) * (1d - t) * first + 2d * t * (1d - t) * middle + t * t * last) / (Depth(t) * Depth(t)),
                Turning(first.Real, middle.Real, last.Real) + Turning(first.Imaginary, middle.Imaginary, last.Imaginary));

            double Depth(double t) => 1d + 2d * t * (1d - t) * (weight - 1d);
        }

        static Seq<double> Turning(double first, double middle, double last) {
            (Complex one, Complex other) = FindRoots.Quadratic(first, 2d * (middle - first), first - 2d * middle + last);
            return Seq(one, other).Filter(static root => root is { Imaginary: 0d, Real: > 0d and < 1d }).Map(static root => root.Real);
        }
    }

    // --- [CONVERSION]

    internal Fin<ParametricCurve> Curve(Complex start) {
        return this switch {
            Line => Bezier([End]),
            Quadratic quadratic => Bezier([quadratic.Control, End], [1d, quadratic.Weight, 1d]),
            Cubic { StartControl: var first, EndControl: var last } => Bezier([first, last, End]),
            Arc arc => arc.Centered(start).Match(Some: Elliptical, None: () => Bezier([End])),
        };

        Fin<ParametricCurve> Bezier(Seq<Complex> rest, Seq<double> weights = default)
            => ControlNet.Bezier([rest.Count], start.Cons(rest).Map(static at => at.Raised).Strict(), weights).Bind(ParametricCurve.Spline.Validated).Map<ParametricCurve>(static spline => spline);

        static Fin<ParametricCurve> Elliptical(EllipticalArc arc) {
            double way = double.Sign(arc.Sweep);
            return ParametricCurve.Spline.Ellipse(arc.Center.Raised, arc.AxisX.Raised, (way * arc.AxisY).Raised, ParameterSpan.Of(way * arc.Start, way * (arc.Start + arc.Sweep)))
                .Map<ParametricCurve>(static spline => spline);
        }
    }

    internal Seq<VectorSegment> Cubics(Complex start, double tolerance)
        => this switch {
            Line or Cubic => [this],
            Quadratic { Weight: 1d } => [Elevated(start)],
            Quadratic => Curve(start).Match(Succ: curve => CurveSegments.Fitted(curve, 0d, 1d, tolerance), Fail: _ => [new Line(End)]),
            Arc arc => arc.Centered(start).Match(Some: held => held.Cubics(End, tolerance), None: () => [new Line(End)]),
        };

    private Cubic Elevated(Complex start)
        => this switch {
            Cubic cubic => cubic,
            Quadratic { Control: var control } => new Cubic((start + 2d * control) / 3d, (End + 2d * control) / 3d, End),
            Line or Arc => new Cubic((2d * start + End) / 3d, (start + 2d * End) / 3d, End),
        };
}

public sealed record VectorSubpath(Complex Start, Seq<VectorSegment> Segments, bool Closed = false) {
    internal Complex End => Segments.Last.Map(static segment => segment.End).IfNone(Start);

    [Description("Each segment with the point it leaves, last the line that closes the subpath")]
    public Seq<(Complex Start, VectorSegment Segment)> Spans
        => Start.Cons(Segments.Map(static segment => segment.End))
            .Zip(Segments + (Closed && End != Start ? Seq<VectorSegment>(new VectorSegment.Line(Start)) : [])).Strict();

    [Description("One curve in the plane z = 0 through every segment and the closing line")]
    public Fin<ParametricCurve.Joined> Curve()
        => Spans.Traverse(static span => span.Segment.Curve(span.Start)).As().Bind(static pieces => ParametricCurve.Joined.Validated(pieces, double.MaxValue));

    [Description("Lines, quadratics, cubics and arcs of ellipses as the curve has them, and cubics no further from it than the tolerance elsewhere")]
    public static Fin<VectorSubpath> Of(ParametricCurve curve, double tolerance)
        => from samples in curve.Sample(tolerance)
           let height = samples.Max(static at => double.Abs(at.Position.Z))
           from flat in Fault.Unless(height <= tolerance, GeometryReason.Shape, height)
           from segments in CurveSegments.Of(curve, tolerance)
           select Ended(samples[0].Position.Planar, segments, Complex.Abs((samples[^1].Position - samples[0].Position).Planar) <= tolerance);

    [Description("Open path of straight and circular sides, which its last vertex ends")]
    public static VectorSubpath Of(Seq<ArcVertex> path)
        => new(path[0].Position, CurveSegments.Of(path.Zip(path.Tail, static (from, to) => CircularArc.Between(from.Position, to.Position, from.Bulge))));

    public static VectorSubpath Of(ArcChain chain) => Ended(chain.Start, CurveSegments.Of(chain.Arcs), chain.IsClosed);

    private static VectorSubpath Ended(Complex start, Seq<VectorSegment> segments, bool closed)
        => new(start, closed ? segments.Init.Add(segments[^1] with { End = start }).Strict() : segments, closed);
}

public sealed partial record VectorPath(params Seq<VectorSubpath> Subpaths) : DomainType<VectorPath, string> {
    private const string Space = @"[\t\n\f\r ]*";
    private const string Separator = $"(?>{Space}(?:,{Space})?)";
    private const string Number = $@"{Separator}(?<number>(?>[-+]?(?:[0-9]*\.[0-9]+|[0-9]+)(?:[eE][-+]?[0-9]+)?))";
    private const string Flag = $"{Separator}(?<number>[01])";

    private sealed record Pen(Seq<VectorSubpath> Drawn, Option<VectorSubpath> Open) {
        internal Seq<VectorSubpath> Lifted => Open.Fold(Drawn, static (drawn, open) => drawn.Add(open));

        internal Pen Followed(char verb, double[] numbers) {
            VectorSubpath held = Open.IfNone(() => new VectorSubpath(Drawn.Last.Map(static subpath => subpath.Start).IfNone(Complex.Zero), []));
            Complex at = held.End;
            Complex origin = char.IsAsciiLetterLower(verb) ? at : Complex.Zero;
            return verb switch {
                'M' or 'm' => new(Lifted, new VectorSubpath(Placed(numbers[0], numbers[1]), [])),
                'Z' or 'z' => new(Drawn.Add(held with { Closed = true }), None),
                _ => this with { Open = held with { Segments = Segment().Fold(held.Segments, static (segments, next) => segments.Add(next)) } },
            };

            Option<VectorSegment> Segment()
                => (char.ToUpperInvariant(verb), numbers) switch {
                    ('H', [var x]) => new VectorSegment.Line(new(Sum(origin.Real, x), at.Imaginary)),
                    ('V', [var y]) => new VectorSegment.Line(new(at.Real, Sum(origin.Imaginary, y))),
                    ('Q', [var controlX, var controlY, var x, var y]) => new VectorSegment.Quadratic(Placed(controlX, controlY), Placed(x, y)),
                    ('T', [var x, var y]) => new VectorSegment.Quadratic(held.Segments is [.., VectorSegment.Quadratic last] ? Reflected(last.Control) : at, Placed(x, y)),
                    ('C', [var startX, var startY, var endX, var endY, var x, var y]) => new VectorSegment.Cubic(Placed(startX, startY), Placed(endX, endY), Placed(x, y)),
                    ('S', [var endX, var endY, var x, var y])
                        => new VectorSegment.Cubic(held.Segments is [.., VectorSegment.Cubic last] ? Reflected(last.EndControl) : at, Placed(endX, endY), Placed(x, y)),
                    ('A', [.., var x, var y]) when Placed(x, y) == at => None,
                    ('A', [not 0d and var radiusX, not 0d and var radiusY, var rotation, var large, var sweep, var x, var y])
                        => new VectorSegment.Arc(radiusX, radiusY, rotation, large is 1d, sweep is 1d, Placed(x, y)),
                    _ => new VectorSegment.Line(Placed(numbers[^2], numbers[^1])),
                };

            Complex Placed(double x, double y) => new(Sum(origin.Real, x), Sum(origin.Imaginary, y));

            Complex Reflected(Complex control) => new(Sum(at.Real, Sum(at.Real, -control.Real)), Sum(at.Imaginary, Sum(at.Imaginary, -control.Imaginary)));

            static double Sum(double first, double second)
                => (first, double.Abs(first), double.Abs(second)) switch {
                    (not 0d, < 1e15d, < 1e15d) => (double)((decimal)first + (decimal)second),
                    _ => first + second,
                };
        }
    }

    [Description("One closed subpath per ring, holes against the shell, so both fill rules of SVG leave them open")]
    public static VectorPath Of(ArcPolygon polygon)
        => new(polygon.Rings.Map(static ring => new VectorSubpath(ring[0].Start, CurveSegments.Of(ring), Closed: true)).Strict());

    public static VectorPath operator +(VectorPath first, VectorPath second) => new(first.Subpaths + second.Subpaths);

    // --- [PATH_DATA]

    [GeneratedRegex($$"""
        \G{{Space}}(?<verb>[ACHLMQSTVZachlmqstvz])(?!{{Space}},)(?:
        (?<=[Zz])(?<part>)|
        (?<=[HhVv])(?<part>{{Number}})+|
        (?<=[LlMmTt])(?<part>(?:{{Number}}){2})+|
        (?<=[QqSs])(?<part>(?:{{Number}}){4})+|
        (?<=[Cc])(?<part>(?:{{Number}}){6})+|
        (?<=[Aa])(?<part>(?:{{Number}}){3}(?:{{Flag}}){2}(?:{{Number}}){2})+)
        """, RegexOptions.CultureInvariant | RegexOptions.IgnorePatternWhitespace)]
    private static partial Regex Commands { get; }

    public static Fin<VectorPath> From(string value) {
        (VectorPath path, Option<string> unread) = Read(value);
        return unread.Match<Fin<VectorPath>>(Some: static rest => Fault.Of(GeometryReason.Malformed, rest), None: () => path);
    }

    [Description("The path up to the first fault in its data, as SVG has viewers draw it, and the data from the fault on")]
    public static (VectorPath Path, Option<string> Unread) Read(string value) {
        Seq<(char Verb, double[] Numbers, int Parts, int Length)> read = toSeq(Commands.Matches(value).Select(static command => (
            Verb: command.Groups["verb"].ValueSpan[0],
            Numbers: command.Groups["number"].Captures.Select(static number => double.Parse(number.ValueSpan, NumberStyles.Float, CultureInfo.InvariantCulture)).ToArray(),
            Parts: command.Groups["part"].Captures.Count,
            command.Length))).Strict() switch {
                [{ Verb: 'M' or 'm' }, ..] commands => commands.TakeWhile(static command => command.Numbers.All(double.IsFinite)).Strict(),
                _ => [],
            };
        return (
            new(read.Fold(new Pen([], None), static (pen, command) => command.Numbers.Chunk(int.Max(1, command.Numbers.Length / command.Parts)).DefaultIfEmpty([]).Index()
                .Aggregate(pen, (held, part) => held.Followed((command.Verb, part.Index) switch {
                    ('M', > 0) => 'L',
                    ('m', > 0) => 'l',
                    var (verb, _) => verb,
                }, part.Item))).Lifted.Strict()),
            Some(value[read.Sum(static command => command.Length)..].Trim('\t', '\n', '\f', '\r', ' ')).Filter(static rest => rest.Length > 0));
    }

    public string To() {
        return string.Join(' ', Subpaths.Bind(static subpath => $"M {Point(subpath.Start)}".Cons(subpath.Segments.Map((segment, index) =>
            segment is VectorSegment.Quadratic { Weight: not 1d } curve ? Conic(index == 0 ? subpath.Start : subpath.Segments[index - 1].End, curve) : Written(segment))) + (subpath.Closed ? Seq("Z") : [])));

        static string Conic(Complex start, VectorSegment.Quadratic curve)
            => CurveSegments.Conic(start, curve.Weight * curve.Control, curve.End, curve.Weight).Match(
                Some: Written,
                None: () => string.Join(' ', curve.Cubics(start, VectorSegment.Roundoff * double.Max(Complex.Abs(curve.Control - start), Complex.Abs(curve.End - start))).Map(Written)));

        static string Written(VectorSegment segment)
            => segment switch {
                VectorSegment.Line => $"L {Point(segment.End)}",
                VectorSegment.Quadratic quadratic => $"Q {Point(quadratic.Control)} {Point(segment.End)}",
                VectorSegment.Cubic cubic => $"C {Point(cubic.StartControl)} {Point(cubic.EndControl)} {Point(segment.End)}",
                VectorSegment.Arc arc => string.Create(CultureInfo.InvariantCulture,
                    $"A {arc.RadiusX} {arc.RadiusY} {arc.RotationDegrees} {(arc.Large ? 1 : 0)} {(arc.Sweep ? 1 : 0)} {Point(segment.End)}"),
            };

        static string Point(Complex at) => string.Create(CultureInfo.InvariantCulture, $"{at.Real} {at.Imaginary}");
    }

    // --- [MEASURES]

    [Description("Box in the plane z = 0 of what the path draws, its control points left out")]
    public Option<Bounds> Bounds
        => Geometry.Bounds.Enclosing(Subpaths.Filter(static subpath => subpath.Closed || !subpath.Segments.IsEmpty)
            .Bind(static subpath => subpath.Start.Cons(subpath.Spans.Bind(static span => span.Segment.Extremes(span.Start)))).Map(static at => at.Raised).Strict()).ToOption();

    public double Length => Subpaths.Bind(static subpath => subpath.Spans).Sum(static span => span.Segment.Length(span.Start));

    // --- [PLACEMENT]

    public VectorPath Transformed(Matrix3x2 transform)
        => Transformed(new(transform.M11, transform.M12), new(transform.M21, transform.M22), new(transform.M31, transform.M32));

    [Description("Path where x and y are the images of the unit axes and origin that of 0, the three pairs of an SVG matrix")]
    public VectorPath Transformed(Complex x, Complex y, Complex origin) {
        Func<Complex, Complex> place = at => at.Real * x + at.Imaginary * y + origin;
        return new(Subpaths.Map(subpath
            => new VectorSubpath(place(subpath.Start), subpath.Segments.Map(segment => segment.Transformed(place, x, y)).Strict(), subpath.Closed)).Strict());
    }

    // --- [CONVERSION]

    [Description("Path of lines and cubics alone, which a PDF page and a font take, with arcs off by no more than the tolerance")]
    public VectorPath Cubics(double tolerance)
        => new(Subpaths.Map(subpath => subpath with {
            Segments = subpath.Spans.Take(subpath.Segments.Count).Bind(span => span.Segment.Cubics(span.Start, tolerance)).Strict(),
        }).Strict());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CurveSegments {
    private const double Beside = 1e-9d;
    private const int Halvings = 16;

    public static Seq<VectorSegment> Of(Seq<CircularArc> arcs)
        => arcs.Bind(static arc => arc.Pieces).Map<VectorSegment>(static arc => arc.IsLine
            ? new VectorSegment.Line(arc.End)
            : new VectorSegment.Arc(arc.Radius, arc.Radius, 0d, Large: double.Abs(arc.Sweep) > double.Pi, Sweep: arc.Sweep > 0d, arc.End)).Strict();

    public static Fin<Seq<VectorSegment>> Of(ParametricCurve curve, double tolerance)
        => curve switch {
            ParametricCurve.Joined { Pieces: var pieces } => pieces.Traverse(piece => Of(piece, tolerance).Map(made => (Start: piece.At(piece.Domain.Start).Planar, Made: made))).As()
                .Map(made => made.Fold(Seq<VectorSegment>(), (held, next) => held.Last.Exists(prior => Complex.Abs(prior.End - next.Start) > tolerance)
                    ? held.Add(new VectorSegment.Line(next.Start)) + next.Made : held + next.Made).Strict()),
            ParametricCurve.Transformed { Curve: ParametricCurve.Spline { Net: var net }, Map: var map } => Spanned(curve, net.Transformed(map), tolerance),
            ParametricCurve.Spline { Net: var net } => Spanned(curve, net, tolerance),
            ParametricCurve.Harmonic or ParametricCurve.Superformula or ParametricCurve.Intrinsic or ParametricCurve.Function
                or ParametricCurve.Offset or ParametricCurve.Transformed or ParametricCurve.Trimmed => curve.Joins.Zip(curve.Joins.Tail).Bind(panel => Fitted(curve, panel.First, panel.Second, tolerance)).Strict(),
        };

    // --- [SPLINES]

    private static Fin<Seq<VectorSegment>> Spanned(ParametricCurve curve, ControlNet net, double tolerance) {
        (int degree, Seq<double> joins) = (net.Axes[0].Degree, curve.Joins);
        bool clamped = net.Axes[0].Knots[0] == joins[0] && net.Axes[0].Knots[^1] == joins[^1];
        return joins.Tail.Init.FoldM(net, (held, at) => held.Refined(0, at, degree - held.Axes[0].Multiplicity(at))).As()
            .Map(split => joins.Zip(joins.Tail).Map((panel, span) => (clamped ? Exact(split.Controls.Skip(span * degree).Take(degree + 1).Strict()) : None)
                .Match(Some: static exact => Seq(exact), None: () => Fitted(curve, panel.First, panel.Second, tolerance))).Flatten().Strict());
    }

    private static Option<VectorSegment> Exact(Seq<Vector256<double>> controls) {
        return controls switch {
            [var first, var last] when first[3] * last[3] > 0d => new VectorSegment.Line(At(last)),
            [var first, var middle, var last] when first[3] * last[3] > 0d => Conic(first, middle, last),
            [var first, var start, var end, var last] when start[3] == first[3] && end[3] == first[3] && last[3] == first[3] => new VectorSegment.Cubic(At(start), At(end), At(last)),
            _ => None,
        };

        static Complex At(Vector256<double> control) => new(control[0] / control[3], control[1] / control[3]);
    }

    private static Option<VectorSegment> Conic(Vector256<double> first, Vector256<double> middle, Vector256<double> last) {
        double scale = double.CopySign(double.Sqrt(first[3] * last[3]), first[3]);
        return Conic(new(first[0] / first[3], first[1] / first[3]), new(middle[0] / scale, middle[1] / scale), new(last[0] / last[3], last[1] / last[3]), middle[3] / scale);
    }

    internal static Option<VectorSegment> Conic(Complex start, Complex control, Complex end, double weight) {
        double opening = (1d - weight) * (1d + weight);
        return double.Abs(weight - 1d) <= VectorSegment.Roundoff ? new VectorSegment.Quadratic(control / weight, end) : opening > 0d ? Elliptical() : None;

        Option<VectorSegment> Elliptical() {
            VectorSegment.Arc arc = new VectorSegment.Arc(1d, 1d, 0d, Large: weight < 0d, Sweep: true, end)
                .Transformed((control - weight * (start + end) / 2d) / opening, (end - start) / (2d * double.Sqrt(opening)), end);
            return double.Min(arc.RadiusX, arc.RadiusY) > VectorSegment.Roundoff * double.Max(arc.RadiusX, arc.RadiusY) ? arc : None;
        }
    }

    // --- [FITS]

    internal static Seq<VectorSegment> Fitted(ParametricCurve curve, double from, double to, double tolerance) {
        return Halved(Entered(from, double.Lerp(from, to, Beside)), Entered(to, double.Lerp(to, from, Beside)), Halvings);

        CurvePoint Entered(double at, double inside) => curve.Evaluate(inside) with { Parameter = at, Position = curve.At(at) };

        Seq<VectorSegment> Halved(CurvePoint first, CurvePoint last, int halvings) {
            double third = (last.Parameter - first.Parameter) / 3d;
            (Complex start, Complex end) = (first.Position.Planar, last.Position.Planar);
            (Complex leaving, Complex arriving) = (start + third * first.Velocity.Planar, end - third * last.Velocity.Planar);
            CurvePoint middle = curve.Evaluate(double.Lerp(first.Parameter, last.Parameter, 0.5d));
            bool close = Near(0.5d, middle.Position.Planar)
                && Seq(0.25d, 0.75d).ForAll(share => Near(share, curve.At(double.Lerp(first.Parameter, last.Parameter, share)).Planar));
            return (close, halvings) switch {
                (true, _) => [new VectorSegment.Cubic(leaving, arriving, end)],
                (false, 0) => [new VectorSegment.Line(end)],
                (false, _) => Halved(first, middle, halvings - 1) + Halved(middle, last, halvings - 1),
            };

            bool Near(double share, Complex drawn) {
                double rest = 1d - share;
                Complex at = rest * rest * (rest * start + 3d * share * leaving) + share * share * (3d * rest * arriving + share * end);
                return Complex.Abs(at - drawn) <= tolerance;
            }
        }
    }
}
