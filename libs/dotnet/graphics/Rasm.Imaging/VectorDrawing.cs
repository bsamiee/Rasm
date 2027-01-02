using System.Collections.Generic;
using System.Drawing;
using System.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union VectorInk(VectorPaint, VectorStroke) {
    public static implicit operator VectorInk(Unicolour color) => (VectorPaint)color;
}

public sealed record VectorColorSite(Complex Start, Unicolour Color, float Spread = 1f) {
    public Option<Complex> End { get; init; }
    public Option<Unicolour> EndColor { get; init; }
}

public sealed record VectorMeshPoint(Complex Position, Unicolour Color) {
    private readonly Option<Complex> _leading;
    private readonly Option<Complex> _top;
    private readonly Option<Complex> _trailing;
    private readonly Option<Complex> _bottom;

    public Complex Leading { get => _leading.IfNone(Position); init => _leading = value; }
    public Complex Top { get => _top.IfNone(Position); init => _top = value; }
    public Complex Trailing { get => _trailing.IfNone(Position); init => _trailing = value; }
    public Complex Bottom { get => _bottom.IfNone(Position); init => _bottom = value; }
}

public closed record VectorPaint {
    public sealed record Solid(Unicolour Color) : VectorPaint;

    public closed record Gradient(ColorRamp Ramp) : VectorPaint {
        public HashMap<Fraction, Fraction> Midpoints { get; init; }
        public Fraction Smoothness { get; init; }
        public WrapMode Wrap { get; init; } = WrapMode.Clamp;
    }

    public sealed record Linear(ColorRamp Ramp, Complex Start, Complex End) : Gradient(Ramp);

    public sealed record Radial(ColorRamp Ramp, Complex Center, double Radius) : Gradient(Ramp) {
        public Option<Complex> FocalPoint { get; init; }
        public double FocalRadius { get; init; }
    }

    public sealed record Conic(ColorRamp Ramp, Complex Center) : Gradient(Ramp) {
        public Angle Start { get; init; }
        public Angle Sweep { get; init; } = Angle.FromRevolutions(1);
    }

    public sealed record Mesh(Seq<VectorMeshPoint> Points, int Columns) : VectorPaint {
        public Fraction Smoothness { get; init; }
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
    }

    public sealed record Freeform(Seq<VectorColorSite> Sites) : VectorPaint {
        public ColourSpace Space { get; init; } = ColourSpace.Oklab;
    }

    public sealed record Pattern(VectorDrawing Cell, Complex Across, Complex Down) : VectorPaint {
        public Seq<(Matrix3x2 Transform, Unicolour Tint)> Placements { get; init; }
        public Matrix3x2 Step { get; init; } = Matrix3x2.Identity;
        public uint Copies { get; init; }
        public Fraction RowShift { get; init; }
    }

    public sealed record Image(Picture Picture) : VectorPaint {
        public WrapMode Across { get; init; } = WrapMode.TransparentBlack;
        public WrapMode Down { get; init; } = WrapMode.TransparentBlack;
    }

    public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    public Unicolour Tint { get; init; } = Css.White;
    public Seq<VectorPaint> LaterInks { get; init; }
    public byte Overprint { get; init; }

    public static implicit operator VectorPaint(Unicolour color) => new Solid(color);
}

public sealed record VectorMask(VectorDrawing Drawing) {
    public MaskKey Key { get; init; } = MaskKey.Alpha;
    public bool Inverted { get; init; }
    public bool Luminosity { get; init; }
    public Unicolour Backdrop { get; init; } = Css.Black;

    public static VectorMask Clip(VectorPath outline, VectorFillRule rule = VectorFillRule.Nonzero) => new(new VectorDrawing.Shape(outline, Css.Black) { Rule = rule });
}

public closed record VectorDrawing {
    public sealed record Shape(VectorPath Path, params Seq<VectorInk> Inks) : VectorDrawing {
        public VectorFillRule Rule { get; init; }
        public VectorPaintSpace PaintSpace { get; init; }
        public Option<uint> Number { get; init; }
    }

    public sealed record Group(params Seq<VectorDrawing> Drawings) : VectorDrawing {
        public bool Isolated { get; init; }
        public VectorKnockout Knockout { get; init; }
        public bool OpacityIsShape { get; init; }
    }

    private const double Corner = double.Pi / 8d;

    public static UnitsNet.Length UserUnit { get; } = UnitsNet.Length.FromInches(QuantityValue.FromTerms(1, 96));

    public Option<UnitsNet.Length> Unit { get; init; }
    public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    public Option<VectorMask> Mask { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;
    public Option<string> Name { get; init; }

    public Seq<(VectorPath Path, Shape Shape)> Laid => Lying(static (shape, path, _, _) => (path, shape)).Strict();

    public (Matrix3x2 Placement, UnitsNet.Length Unit) Placed(UnitsNet.Length around) {
        UnitsNet.Length unit = Unit.IfNone(around);
        return (Matrix3x2.CreateScale((float)(unit / around).ToDouble()) * Transform, unit);
    }

    private Seq<T> Lying<T>(Func<Shape, VectorPath, Matrix3x2, UnitsNet.Length, T> read) {
        return Lay(this, Matrix3x2.CreateScale((float)UserUnit.Meters), UserUnit);

        Seq<T> Lay(VectorDrawing drawing, Matrix3x2 around, UnitsNet.Length unit) {
            (Matrix3x2 placement, UnitsNet.Length one) = drawing.Placed(unit);
            Matrix3x2 placed = placement * around;
            return drawing switch {
                Shape shape => [read(shape, shape.Path.Transformed(placed), placed, one)],
                Group group => group.Drawings.Bind(inner => Lay(inner, placed, one)),
            };
        }
    }

    public Seq<Shape> Shapes() => this switch { Shape shape => Seq(shape), Group group => group.Drawings.Bind(static inner => inner.Shapes()) };

    private static Vector2 Stored(Complex at) => new((float)at.Real, (float)at.Imaginary);

    private static Seq<(Complex At, double Along)> Measured(Seq<Complex> line)
        => line.Zip(line.Zip(line.Tail).Scan(0d, static (sum, side) => sum + Complex.Abs(side.Second - side.First)), static (at, along) => (At: at, Along: along)).Strict();

    private static Seq<field_waypoint> Followed(Seq<(Complex At, double Along)> places, double tolerance, Func<double, (double Aside, double Half, double Pressure)> pen) {
        Seq<Complex> sides = places.Zip(places.Tail).Map(static side => side.Second.At - side.First.At).Strict();
        bool closed = places[0].At == places[^1].At;
        return places.Map((place, index) => {
            Complex before = sides[index > 0 ? index - 1 : closed ? sides.Count - 1 : 0];
            Complex after = sides[index < sides.Count ? index : closed ? 0 : sides.Count - 1];
            (double arriving, double leaving) = (Complex.Abs(before), Complex.Abs(after));
            double turn = (after / before).Phase;
            double bow = double.Abs(turn) * double.Pow(double.Max(arriving, leaving), 2d) / (arriving + leaving) / 4d;
            (double aside, double half, double pressure) = pen(place.Along);
            Complex laid = place.At + Complex.ImaginaryOne * Complex.FromPolarCoordinates(aside, before.Phase + turn / 2d);
            return new field_waypoint {
                position = new Vector3(Stored(laid), 0f), width = (float)half, facing = Vector3.UnitZ, pressure = (float)pressure,
                smoothness = double.Abs(turn) <= Corner && bow <= tolerance ? 1f : 0f,
            };
        }).Strict();
    }

    // --- [OUTLINES]

    public static (vector_path[] Paths, VectorVerb[] Verbs, Vector2[] Points, float[] Weights) Outlines(Seq<VectorPath> paths) {
        List<VectorVerb> verbs = [];
        List<Vector2> points = [];
        List<float> weights = [];
        vector_path[] counts = [.. paths.Map(path => {
            int first = verbs.Count;
            ignore(path.Subpaths.Iter(subpath => {
                ignore(Added(VectorVerb.Move, subpath.Start));
                ignore(subpath.Segments.Fold(subpath.Start, Passed));
                ignore(subpath.Closed ? Added(VectorVerb.Close) : unit);
            }));
            return new vector_path { verb_count = (uint)(verbs.Count - first) };
        })];
        return (counts, [.. verbs], [.. points], [.. weights]);

        Unit Added(VectorVerb verb, params ReadOnlySpan<Complex> places) {
            verbs.Add(verb);
            foreach (Complex place in places)
                points.Add(Stored(place));
            return unit;
        }

        Complex Passed(Complex start, VectorSegment segment) {
            ignore(segment switch {
                VectorSegment.Line => Added(VectorVerb.Line, segment.End),
                VectorSegment.Quadratic { Weight: 1d } quadratic => Added(VectorVerb.Quadratic, quadratic.Control, segment.End),
                VectorSegment.Quadratic conic => Conic(conic.Control, segment.End, conic.Weight),
                VectorSegment.Cubic cubic => Added(VectorVerb.Cubic, cubic.StartControl, cubic.EndControl, segment.End),
                VectorSegment.Arc arc => arc.Centered(start).Match(Some: held => Turned(held, segment.End), None: () => Added(VectorVerb.Line, segment.End)),
            });
            return segment.End;
        }

        Unit Conic(Complex control, Complex end, double weight) {
            weights.Add((float)weight);
            return Added(VectorVerb.Conic, control, end);
        }

        Unit Turned(EllipticalArc arc, Complex end) {
            int count = int.Max(1, (int)double.Ceiling(double.Abs(arc.Sweep) / (double.Pi / 2d) - 1e-9d));
            double weight = double.Cos(arc.Sweep / count / 2d);
            return toSeq(Range(0, count)).Iter(index => ignore(Conic(arc.Center + (arc.At((index + 0.5d) / count) - arc.Center) / weight,
                index == count - 1 ? end : arc.At((index + 1d) / count), weight)));
        }
    }

    // --- [WAYPOINTS]

    public Fin<Seq<field_waypoint>> Waypoints(UnitsNet.Length tolerance, bool fills = false,
        Option<(UnitsNet.Length Width, UnitsNet.Length Height)> viewport = default, double viewScale = 1d) {
        double error = (double)tolerance.Meters;
        return Lying(Lines).Traverse(identity).As().Map(static groups => groups.Flatten().Strict())
            .Bind(lines => Fault.Unless(!lines.IsEmpty, ImagingReason.Missing, fills ? nameof(VectorPaint) : nameof(VectorStroke)).Map(_ => lines
                .Zip(lines.Scan(0, static (sum, line) => sum + line.Count))
                .Bind(static row => row.First.Map((place, index) => place with { from = index is 0 ? ShadingTypes.field_none : (uint)(row.Second + index - 1) })).Strict()));

        Fin<Seq<Seq<field_waypoint>>> Lines(Shape shape, VectorPath path, Matrix3x2 placement, UnitsNet.Length unit)
            => path.Subpaths.Filter(static subpath => !subpath.Segments.IsEmpty)
                .Traverse(subpath => Sampled(subpath with { Closed = fills || subpath.Closed }, error)).As().Map(static lines => lines.Filter(static line => line.Count > 1).Strict())
                .Bind(lines => fills ? Around(shape, lines) : Along(shape, lines, unit, double.Sqrt(double.Abs(placement.GetDeterminant()))));

        Fin<Seq<Seq<field_waypoint>>> Around(Shape shape, Seq<Seq<Complex>> lines)
            => shape.Inks.Exists(static ink => ink is VectorPaint)
                ? Enclosing(lines, shape.Rule).Map(line => Followed(Measured(line), error, static _ => (0d, 0d, 1d))).Strict() : Seq<Seq<field_waypoint>>();

        Fin<Seq<Seq<field_waypoint>>> Along(Shape shape, Seq<Seq<Complex>> lines, UnitsNet.Length unit, double scale)
            => shape.Inks.Choose(static ink => ink is VectorStroke stroke ? Some(stroke) : None).Bind(stroke => lines.Map(line => (Stroke: stroke, Line: line)))
                .Traverse(row => Factor(row.Stroke, unit, scale).Bind(factor => Stroked(row.Stroke, row.Line, error, length => (double)length.Meters * factor)))
                .As().Map(static held => held.Flatten().Strict());

        Fin<double> Factor(VectorStroke stroke, UnitsNet.Length unit, double scale)
            => stroke.Unit switch {
                VectorUnit.User => scale / (double)unit.Meters,
                VectorUnit.Drawing => 1d,
                VectorUnit.Pixels => 1d / viewScale,
                _ => viewport.Map(size => stroke.Unit switch {
                    VectorUnit.ViewportWidth => (double)size.Width.Meters,
                    VectorUnit.ViewportHeight => (double)size.Height.Meters,
                    VectorUnit.ViewportMin => double.Min((double)size.Width.Meters, (double)size.Height.Meters),
                    _ => double.Max((double)size.Width.Meters, (double)size.Height.Meters),
                } / ((double)stroke.ViewportSpan.Meters * viewScale)).ToFin(Fault.Of(ImagingReason.Missing, stroke.Unit)),
            };
    }

    private static Fin<Seq<Complex>> Sampled(VectorSubpath subpath, double tolerance)
        => subpath.Curve().Bind(curve => curve.Sample(tolerance)).Map(points => {
            Seq<Complex> line = points.Map(static at => at.Position.Planar).Strict();
            Seq<Complex> apart = line.Zip(line.Tail).Filter(static side => Stored(side.First) != Stored(side.Second)).Map(static side => side.First).Strict();
            return apart + (subpath.Closed || subpath.Segments[^1].End == subpath.Start ? apart.Head : line.Last).ToSeq();
        });

    private static Seq<Seq<Complex>> Enclosing(Seq<Seq<Complex>> outlines, VectorFillRule rule) {
        return outlines.Map((outline, index) => (Outline: outline, Area: outline.Zip(outline.Tail).Sum(static side => side.First.Cross(side.Second)),
                Around: outlines.Map((other, place) => place == index ? 0 : Turns(other, outline[0])).Sum(static turns => turns)))
            .Choose(row => (Within: Covered(row.Around + double.Sign(row.Area)), Beyond: Covered(row.Around)) switch {
                (true, false) => Some(row.Area > 0d ? row.Outline : row.Outline.Rev()),
                (false, true) => Some(row.Area < 0d ? row.Outline : row.Outline.Rev()),
                _ => None,
            }).Strict();

        bool Covered(int turns) => rule is VectorFillRule.EvenOdd ? int.IsOddInteger(turns) : turns is not 0;

        static int Turns(Seq<Complex> outline, Complex at)
            => outline.Zip(outline.Tail).Sum(side => (side.First.Imaginary <= at.Imaginary, side.Second.Imaginary <= at.Imaginary, (side.Second - side.First).Cross(at - side.First)) switch {
                (true, false, > 0d) => 1,
                (false, true, < 0d) => -1,
                _ => 0,
            });
    }

    // --- [STROKES]

    private static Fin<Seq<Seq<field_waypoint>>> Stroked(VectorStroke stroke, Seq<Complex> line, double tolerance, Func<UnitsNet.Length, double> meters) {
        Seq<(Complex At, double Along)> places = Measured(line);
        double[] distances = [.. places.Map(static place => place.Along)];
        double whole = distances[^1];
        bool closed = line[0] == line[^1];
        (Seq<double> runs, double phase) = stroke.Dashed(meters, whole, closed);
        (Seq<double> changes, Func<double, (double Aside, double Half, double Pressure)> pen) = Pen(stroke, whole, meters);
        Seq<(Complex At, double Along)> stops = changes.Map(Placed).Strict();
        return Fault.Unless(stroke is not { Start.Cap: VectorCap.Butt, End.Cap: VectorCap.Butt }
                || runs.Map(static (run, index) => int.IsEvenInteger(index) ? run : 0d).ForAll(run => run is 0d || run >= meters(stroke.Width)), ImagingReason.Unsupported, nameof(VectorStroke.Dashes))
            .Map(_ => Spans().Map(span => closed && span.To - span.From >= whole ? Followed(Between(0d, whole), tolerance, pen) : Cut(span.From, span.To)).Strict());

        Seq<(double From, double To)> Spans() {
            double period = runs.Sum(static run => run);
            Seq<(double From, double To)> spans = runs.IsEmpty ? Seq((From: 0d, To: whole)) : toSeq(Range(0, (int)double.Floor((whole + phase) / period) + 1))
                .Bind(turn => runs.Zip(runs.Scan(turn * period - phase, static (sum, run) => sum + run)).Map(static (row, index) => (Run: row.First, From: row.Second, Drawn: int.IsEvenInteger(index))))
                .Filter(static row => row.Drawn).Map(row => (row.Run, From: double.Max(0d, row.From), To: double.Min(whole, row.From + row.Run)))
                .Filter(static row => row.Run is 0d ? row.From == row.To : row.From < row.To).Map(static row => (row.From, row.To)).Strict();
            return closed && spans.Count > 1 && spans[0].From is 0d && spans[^1].To >= whole ? spans.Tail.Init.Add((spans[^1].From, whole + spans[0].To)).Strict() : spans;
        }

        Seq<field_waypoint> Cut(double from, double to) {
            double low = from + (stroke.Start.Cap is VectorCap.Butt ? pen(from).Half : 0d);
            double high = to - (stroke.End.Cap is VectorCap.Butt ? pen(to).Half : 0d);
            double middle = (low + high) / 2d;
            double widest = to > from ? (to - from) / 2d : double.PositiveInfinity;
            return high - low >= tolerance ? Followed(Between(low, high), tolerance, pen)
                : Followed(Between(middle - tolerance / 2d, middle + tolerance / 2d), tolerance, along => pen(along) switch { var (aside, half, pressure) => (aside, double.Min(half, widest), pressure) });
        }

        Seq<(Complex At, double Along)> Between(double from, double to) {
            Seq<(Complex At, double Along)> within = (places + stops).Strict();
            (Complex At, double Along) last = Placed(to);
            Seq<(Complex At, double Along)> ahead = toSeq((closed ? within + within.Map(place => (place.At, Along: place.Along + whole)) : within)
                    .Filter(place => place.Along > from && place.Along < to).OrderBy(static place => place.Along))
                .Fold(Seq(Placed(from)), static (kept, place) => Stored(kept[^1].At) == Stored(place.At) ? kept : kept.Add(place));
            return (ahead.Count > 1 && Stored(ahead[^1].At) == Stored(last.At) ? ahead.Init : ahead).Add(last).Strict();
        }

        (Complex At, double Along) Placed(double along) {
            double on = along > whole ? along - whole : along;
            int next = int.Clamp(System.Array.BinarySearch(distances, on) switch { >= 0 and var exact => exact, var missed => ~missed }, 1, distances.Length - 1);
            double share = (on - distances[next - 1]) / (distances[next] - distances[next - 1]);
            return (places[next - 1].At * (1d - share) + places[next].At * share, along);
        }
    }

    private static (Seq<double> Stops, Func<double, (double Aside, double Half, double Pressure)> At) Pen(VectorStroke stroke, double whole, Func<UnitsNet.Length, double> meters) {
        double half = meters(stroke.Width) / 2d;
        double[] stations = stroke.Stations.IsEmpty ? [] : [-1d, .. stroke.Stations.Map(static double (row) => row.At), 2d];
        Func<double, double> left = Sampled(static row => row.Left, 1d);
        Func<double, double> right = Sampled(static row => row.Right, 1d);
        Func<double, double> offset = LengthOf(static tip => tip.Offset);
        Func<double, double> start = LengthOf(static tip => tip.StartTaper);
        Func<double, double> end = LengthOf(static tip => tip.EndTaper);
        Seq<double> inside = stroke.Stations.Map(row => row.At * whole).Filter(at => at > 0d && at < whole).Strict();
        Seq<double> spans = 0d.Cons(inside).Add(whole);
        return (inside + Crossings(on => on - start(on / whole)) + Crossings(on => whole - on - end(on / whole)), At);

        Seq<double> Crossings(Func<double, double> gap)
            => spans.Zip(spans.Tail).Choose(pair => {
                (double from, double to) = (gap(pair.First), gap(pair.Second));
                return from * to < 0d ? Some(double.Lerp(pair.First, pair.Second, from / (from - to))) : None;
            });

        (double Aside, double Half, double Pressure) At(double along) {
            double on = along > whole ? along - whole : along;
            double at = on / whole;
            double tapered = Risen(on, start(at)) * Risen(whole - on, end(at));
            (double one, double other) = (tapered * left(at), tapered * right(at));
            return (offset(at) + half * (one - other) / 2d, half * (one + other) / 2d, (one + other) / 2d);
        }

        Func<double, double> LengthOf(Func<VectorTip, UnitsNet.Length> read)
            => Sampled(row => meters(read(row.Tip.IfNone(stroke.Tip))), meters(read(stroke.Tip)));

        Func<double, double> Sampled(Func<VectorStation, double> read, double usual)
            => stations.Length is 0 ? _ => usual : LinearSpline.InterpolateSorted(stations, [read(stroke.Stations[0]), .. stroke.Stations.Map(read), read(stroke.Stations[^1])]).Interpolate;

        static double Risen(double distance, double taper) => taper > 0d ? double.Clamp(distance / taper, 0d, 1d) : 1d;
    }
}

public enum VectorReading {
    Ink,
    Coverage,
    Distance,
    MultichannelDistance,
    Stroke,
    Shape,
    LaterInks,
}

public sealed record VectorView(VectorDrawing Drawing, PixelExtent Extent) : PictureGenerator {
    public Point Corner { get; init; }
    public Option<PixelExtent> Viewport { get; init; }
    public UnitsNet.Length Pixel { get; init; } = VectorDrawing.UserUnit;
    public double Scale { get; init; } = 1d;
    public (UnitsNet.Length X, UnitsNet.Length Y) Origin { get; init; }
    public Matrix4x4 Projection { get; init; } = Matrix4x4.Identity;
    public ColorEncoding Encoding { get; init; } = ColorEncoding.Srgb;
    public VectorProcess Process { get; init; }
    public byte SpotInks { get; init; }
    public Option<Unicolour> Background { get; init; }
    public uint Regions { get; init; } = 16;
    public float Flatness { get; init; }
    public float Dither { get; init; }
    public float Reach { get; init; }
    public Seq<VectorReading> Readings { get; private init; } = [VectorReading.Ink];
    public int Output { get; private init; }
    public VectorReading Reading => Readings[Output];

    public int InkCount => (int)Process + SpotInks;

    public ColorEncoding Page
        => new(Encoding.Gamut == Gamut.StandardRgb || Encoding.Gamut == Gamut.DisplayP3 ? Encoding.Gamut : Gamut.Rec2020, Encoding.Transfer is Transfer.Linear ? Encoding.Transfer : Transfer.Gamma.Srgb);

    public Matrix4x4 Placement
        => new Matrix4x4(Matrix3x2.CreateScale((float)((VectorDrawing.UserUnit / Pixel).ToDouble() * Scale))
            * Matrix3x2.CreateTranslation((float)(Origin.X / Pixel).ToDouble(), (float)(Origin.Y / Pixel).ToDouble())) * Projection;

    public Picture Picture(VectorReading reading = VectorReading.Ink) => (this with { Readings = [reading], Output = 0 }).Image();

    public HashMap<VectorReading, Picture> Pictures(params Seq<VectorReading> readings) {
        Seq<VectorReading> chosen = readings.Distinct().Strict();
        return toHashMap(chosen.Map((reading, index) => (reading, (this with { Readings = chosen, Output = index }).Image())));
    }

    private Picture Image() {
        Picture shown = new Picture.Generated(Extent, this);
        return Reading is VectorReading.Ink && InkCount is 0 ? shown.Converted(Page, Encoding) : shown;
    }
}
