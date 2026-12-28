using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using LanguageExt.Traits.Domain;
using Rasm.Geometry.Curves;

namespace Rasm.Geometry.Paths;

// --- [TYPES] ---------------------------------------------------------------------------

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

    public static VectorSubpath Of(ArcChain chain) => Ended(chain.Start, CurveSegments.Of(chain), chain.IsClosed);

    public static VectorSubpath Of(ArcPolygon polygon) => new(polygon.Vertices[0].Place, CurveSegments.Of(polygon), Closed: true);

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
    private static partial Regex Commands();

    public static Fin<VectorPath> From(string value) {
        (VectorPath path, Option<string> unread) = Read(value);
        return unread.Match<Fin<VectorPath>>(Some: static rest => Fault.Of(GeometryReason.Malformed, rest), None: () => path);
    }

    [Description("The path up to the first fault in its data, as SVG has viewers draw it, and the data from the fault on")]
    public static (VectorPath Path, Option<string> Unread) Read(string value) {
        Seq<(char Verb, double[] Numbers, int Parts, int Length)> read = toSeq(Commands().Matches(value).Select(static command => (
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
        return string.Join(' ', Subpaths.Bind(static subpath => $"M {Point(subpath.Start)}".Cons(subpath.Segments.Map(Written)) + (subpath.Closed ? Seq("Z") : [])));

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

    [Description("Box of what the path draws, its control points left out")]
    public Option<(Complex Low, Complex High)> Bounds {
        get {
            Complex[] reached = [.. Subpaths.Filter(static subpath => subpath.Closed || !subpath.Segments.IsEmpty)
                .Bind(static subpath => subpath.Start.Cons(subpath.Spans.Bind(static span => span.Segment.Extremes(span.Start))))];
            return reached is [] ? None : Some((
                new Complex(reached.Min(static at => at.Real), reached.Min(static at => at.Imaginary)),
                new Complex(reached.Max(static at => at.Real), reached.Max(static at => at.Imaginary))));
        }
    }

    public double Length => Subpaths.Bind(static subpath => subpath.Spans).Sum(static span => span.Segment.Length(span.Start));

    // --- [PLACEMENT]

    public VectorPath Transformed(Matrix3x2 transform)
        => Transformed(new(transform.M11, transform.M12), new(transform.M21, transform.M22), new(transform.M31, transform.M32));

    [Description("Path where x and y are the images of the unit axes and origin that of 0, the three pairs of an SVG matrix")]
    public VectorPath Transformed(Complex x, Complex y, Complex origin) {
        Func<Complex, Complex> place = at => at.Real * x + at.Imaginary * y + origin;
        (Complex turning, Complex mirroring) = ((x - Complex.ImaginaryOne * y) / 2d, (x + Complex.ImaginaryOne * y) / 2d);
        return new(Subpaths.Map(subpath
            => new VectorSubpath(place(subpath.Start), subpath.Segments.Map(segment => segment.Transformed(place, turning, mirroring)).Strict(), subpath.Closed)).Strict());
    }

    // --- [CONVERSION]

    [Description("Path of lines and cubics alone, which a PDF page and a font take, with arcs off by no more than the tolerance")]
    public VectorPath Cubics(double tolerance)
        => new(Subpaths.Map(subpath => subpath with {
            Segments = subpath.Spans.Take(subpath.Segments.Count).Bind(span => span.Segment.Cubics(span.Start, tolerance)).Strict(),
        }).Strict());
}
