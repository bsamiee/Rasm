using System.Collections.Generic;
using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using MathNet.Numerics;
using MathNet.Numerics.Interpolation;
using Rasm.Editing.Values;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A paint fills a shape, a stroke draws a line along its path. A color alone fills")]
public readonly union VectorInk(VectorPaint, VectorStroke) {
    public static implicit operator VectorInk(Unicolour color) => (VectorPaint)color;
}

public sealed record VectorStroke(VectorPaint Paint, UnitsNet.Length Width) {
    [Description("Keeps every length of the stroke on the sheet at any scale, as non-scaling-stroke does. Without it they shrink with the drawing")]
    public bool NonScaling { get; init; }
    public VectorCap StartCap { get; init; }
    public VectorCap EndCap { get; init; }
    public VectorJoin Join { get; init; }
    [Description("Longest miter as a multiple of the width, a bevel beyond it")] public float MiterLimit { get; init; } = 4f;
    [Description("Lengths drawn and left out by turns, a dot at 0. An odd list runs twice, and one that leaves nothing out is solid. Signs do not count, so the pattern of a drafting line fits")]
    public Seq<UnitsNet.Length> Dashes { get; init; }
    [Description("Length into the pattern at which the path starts")] public UnitsNet.Length DashPhase { get; init; }
    [Description("Distance of the stroke's middle from the path, positive on its left")] public UnitsNet.Length Offset { get; init; }
    [Description("Length over which the width grows from 0")] public UnitsNet.Length StartTaper { get; init; }
    [Description("Length over which the width falls to 0")] public UnitsNet.Length EndTaper { get; init; }
    [Description("Shares of the half width on the left and the right, at shares of the length of the subpath")]
    public Seq<(Fraction At, Fraction Left, Fraction Right)> Profile { get; init; }
    [Description("Width of one bristle of a brushed cap and its longest reach past the end")]
    public (UnitsNet.Length Width, UnitsNet.Length Reach) Bristles { get; init; }

    [Description("Lengths drawn and left out by turns, an even count of them, and how far into them a path starts, as a measure gives them. Empty for a solid stroke")]
    public (Seq<double> Runs, double Phase) Dashed(Func<UnitsNet.Length, double> measure) {
        Seq<double> once = Dashes.Map(dash => double.Abs(measure(dash))).Strict();
        Seq<double> runs = int.IsOddInteger(once.Count) ? (once + once).Strict() : once;
        return runs.Map(static (run, index) => int.IsOddInteger(index) ? run : 0d).Sum(static gap => gap) > 0d
            ? (runs, Euclid.Modulus(measure(DashPhase), runs.Sum(static run => run))) : ([], 0d);
    }
}

public sealed record VectorMeshPoint(Complex Position, Unicolour Color) {
    [Description("Control point of the edge to the point before it in the row")] public Complex Leading { get; init; } = Position;
    [Description("Control point of the edge to the point above")] public Complex Top { get; init; } = Position;
    [Description("Control point of the edge to the point after it in the row")] public Complex Trailing { get; init; } = Position;
    [Description("Control point of the edge to the point below")] public Complex Bottom { get; init; } = Position;
}

public closed record VectorPaint {
    [Description("Units of the paint to units of the shape")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    [Description("Color multiplied into the paint, its alpha the paint's opacity")] public Unicolour Tint { get; init; } = Css.White;
    [Description("On a page of inks the RGB channels hold the first three tints. Each paint here supplies the next three with the same geometry and opacity. Missing tints leave paper bare")]
    public Seq<VectorPaint> LaterInks { get; init; }
    [Description("Plates left untouched where this paint has zero tint, one bit per ink starting at the low bit")]
    public byte Overprint { get; init; }

    public sealed record Solid(Unicolour Color) : VectorPaint;

    public closed record Gradient(ColorRamp Ramp) : VectorPaint {
        [Description("Color before the start of the ramp and after its end")] public WrapMode Wrap { get; init; } = WrapMode.Clamp;
    }

    public sealed record Linear(ColorRamp Ramp, Complex Start, Complex End) : Gradient(Ramp);

    public sealed record Radial(ColorRamp Ramp, Complex Center, double Radius) : Gradient(Ramp) {
        [Description("Center of the circle the ramp starts on, that of the outer circle where none is stated")] public Option<Complex> FocalPoint { get; init; }
        public double FocalRadius { get; init; }
    }

    public sealed record Conic(ColorRamp Ramp, Complex Center) : Gradient(Ramp) {
        public Angle Start { get; init; }
        [Description("Turn from the start of the ramp to its end")] public Angle Sweep { get; init; } = Angle.FromRevolutions(1);
    }

    public sealed record Mesh(Seq<VectorMeshPoint> Points, int Columns) : VectorPaint {
        [Description("Colors linear between points at 0, with continuous slopes at 1")] public Fraction Smoothness { get; init; }
        [Description("Space colors mix in, as in a ramp. A mesh has no single path of hue, so Oklch mixes as Oklab")] public ColourSpace Space { get; init; } = ColourSpace.Oklab;
    }

    [Description("Drawing repeated without end over the lattice of two steps")]
    public sealed record Pattern(VectorDrawing Cell, Complex Across, Complex Down) : VectorPaint;

    [Description("Picture with one pixel to a unit")]
    public sealed record Image(Picture Picture) : VectorPaint {
        public WrapMode Across { get; init; } = WrapMode.TransparentBlack;
        public WrapMode Down { get; init; } = WrapMode.TransparentBlack;
    }

    public static implicit operator VectorPaint(Unicolour color) => new Solid(color);
}

[Description("Drawing another one shows through")]
public sealed record VectorMask(VectorDrawing Drawing) {
    [Description("What of the drawing lets the other show")] public MaskKey Key { get; init; } = MaskKey.Alpha;
    public bool Inverted { get; init; }

    public static VectorMask Clip(VectorPath outline, VectorFillRule rule = VectorFillRule.Nonzero) => new(new VectorDrawing.Shape(outline, Css.Black) { Rule = rule });
}

public closed record VectorDrawing {
    [Description("Inks from the lowest to the topmost, which meet what lies below as one object")]
    public sealed record Shape(VectorPath Path, params Seq<VectorInk> Inks) : VectorDrawing {
        [Description("What outlines that hold or cross each other enclose")] public VectorFillRule Rule { get; init; }
        [Description("Whole number all its inks are read by. Without one its fills take its place in the drawing, from 1, and its strokes 0")] public Option<uint> Number { get; init; }
    }

    [Description("Drawings from the lowest to the topmost")]
    public sealed record Group(params Seq<VectorDrawing> Drawings) : VectorDrawing {
        [Description("Blends its drawings with each other alone before the group meets what lies below")] public bool Isolated { get; init; }
    }

    public static UnitsNet.Length UserUnit { get; } = UnitsNet.Length.FromInches(QuantityValue.FromTerms(1, 96));

    [Description("Length one unit measures, that of the drawing around it where none is stated, 1/96 inch where none is around it")]
    public Option<UnitsNet.Length> Unit { get; init; }
    [Description("Placement in the drawing around it, in the units of that drawing")] public Matrix3x2 Transform { get; init; } = Matrix3x2.Identity;
    [Description("In the units of the drawing it masks")] public Option<VectorMask> Mask { get; init; }
    public Fraction Opacity { get; init; } = Fraction.MaxValue;
    public BlendingMode Blend { get; init; } = BlendingMode.Normal;

    public (Matrix3x2 Placement, UnitsNet.Length Unit) Placed(UnitsNet.Length around) {
        UnitsNet.Length unit = Unit.IfNone(around);
        return (Matrix3x2.CreateScale((float)(unit / around).ToDouble()) * Transform, unit);
    }

    [Description("What its file calls the shape, or the nearest group around it that has a name, as a layer")]
    public Option<string> Name { get; init; }

    [Description("The path of each shape as it lies in the whole, in meters with y down, in the order they are drawn")]
    public Seq<(VectorPath Path, Shape Shape)> Laid => Lying(Matrix3x2.CreateScale((float)UserUnit.Meters), UserUnit).Strict();

    private Seq<(VectorPath Path, Shape Shape)> Lying(Matrix3x2 around, UnitsNet.Length unit) {
        (Matrix3x2 placement, UnitsNet.Length one) = Placed(unit);
        return this switch {
            Shape shape => [(shape.Path.Transformed(placement * around), shape)],
            Group group => group.Drawings.Bind(inner => inner.Lying(placement * around, one)),
        };
    }

    [Description("Its shapes in the order they are drawn, which numbers them from 1")]
    public Seq<Shape> Shapes() => this switch { Shape shape => Seq(shape), Group group => group.Drawings.Bind(static inner => inner.Shapes()) };

    // --- [OUTLINES]

    [Description("Paths one after another as native code reads them. Arcs of an ellipse are conics of a quarter turn at most, each with its weight")]
    public static (vector_path[] Paths, VectorVerb[] Verbs, Vector2[] Points, float[] Weights) Outlines(Seq<VectorPath> paths) {
        List<VectorVerb> verbs = [];
        List<Vector2> points = [];
        List<float> weights = [];
        vector_path[] counts = paths.Map(path => {
            int first = verbs.Count;
            ignore(path.Subpaths.Iter(subpath => {
                ignore(Added(VectorVerb.Move, subpath.Start));
                ignore(subpath.Segments.Fold(subpath.Start, Passed));
                ignore(subpath.Closed ? Added(VectorVerb.Close) : unit);
            }));
            return new vector_path { verb_count = (uint)(verbs.Count - first) };
        }).ToArray();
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
                VectorSegment.Quadratic quadratic => Added(VectorVerb.Quadratic, quadratic.Control, segment.End),
                VectorSegment.Cubic cubic => Added(VectorVerb.Cubic, cubic.StartControl, cubic.EndControl, segment.End),
                VectorSegment.Arc arc => arc.Centered(start).Match(Some: held => Turned(held, segment.End), None: () => Added(VectorVerb.Line, segment.End)),
            });
            return segment.End;
        }

        Unit Turned(EllipticalArc arc, Complex end) {
            int count = int.Max(1, (int)double.Ceiling(double.Abs(arc.Sweep) / (double.Pi / 2d) - 1e-9d));
            double weight = double.Cos(arc.Sweep / count / 2d);
            return toSeq(Range(0, count)).Iter(index => {
                weights.Add((float)weight);
                ignore(Added(VectorVerb.Conic, arc.Center + (arc.At((index + 0.5d) / count) - arc.Center) / weight, index == count - 1 ? end : arc.At((index + 1d) / count)));
            });
        }
    }

    private static Vector2 Stored(Complex at) => new((float)at.Real, (float)at.Imaginary);

    // --- [WAYPOINTS]

    private const double Corner = double.Pi / 8d;

    [Description("""
        Places in meters for a tool or a painted line to follow, x right and y down, within the tolerance of every curve.
        They run along each stroke as wide as it is drawn, each dash by itself, or around what the fills cover, which lies on their left.
        A tool leaves ends and corners round, so one stops where the ink of a butt cap does. Butt dashes shorter than their stroke is wide are refused, as their outline alone holds them.
        Colors, masks and patterns have no part in them. The outlines of one shape may hold each other and may not cross
        """)]
    public Fin<Seq<field_waypoint>> Waypoints(UnitsNet.Length tolerance, bool fills = false)
        => Lines(Matrix3x2.CreateScale((float)UserUnit.Meters), UserUnit, (double)tolerance.Meters, fills)
            .Bind(lines => Fault.Unless(!lines.IsEmpty, ImagingReason.Missing, fills ? nameof(VectorPaint) : nameof(VectorStroke)).Map(_ => lines
                .Zip(lines.Scan(0, static (sum, line) => sum + line.Count))
                .Bind(static row => row.First.Map((place, index) => place with { from = index is 0 ? ShadingTypes.field_none : (uint)(row.Second + index - 1) })).Strict()));

    private Fin<Seq<Seq<field_waypoint>>> Lines(Matrix3x2 around, UnitsNet.Length unit, double tolerance, bool fills) {
        (Matrix3x2 placement, UnitsNet.Length one) = Placed(unit);
        Matrix3x2 placed = placement * around;
        double scale = double.Sqrt(double.Abs(placed.GetDeterminant()));
        return this switch {
            Shape shape => shape.Path.Transformed(placed).Subpaths.Filter(static subpath => !subpath.Segments.IsEmpty)
                .Traverse(subpath => Sampled(subpath with { Closed = fills || subpath.Closed }, tolerance)).As().Map(static lines => lines.Filter(static line => line.Count > 1).Strict())
                .Bind(lines => fills ? Around(shape, lines) : Along(shape, lines)),
            Group group => group.Drawings.Traverse(inner => inner.Lines(placed, one, tolerance, fills)).As().Map(static lines => lines.Flatten().Strict()),
        };

        Fin<Seq<Seq<field_waypoint>>> Around(Shape shape, Seq<Seq<Complex>> lines)
            => shape.Inks.Exists(static ink => ink is VectorPaint)
                ? Enclosing(lines, shape.Rule).Map(line => Followed(Measured(line), tolerance, static _ => (0d, 0d, 1d))).Strict() : Seq<Seq<field_waypoint>>();

        Fin<Seq<Seq<field_waypoint>>> Along(Shape shape, Seq<Seq<Complex>> lines)
            => shape.Inks.Choose(static ink => ink is VectorStroke stroke ? Some(stroke) : None).Bind(stroke => lines.Map(line => (Stroke: stroke, Line: line)))
                .Traverse(row => Stroked(row.Stroke, row.Line, tolerance, row.Stroke.NonScaling
                    ? static length => (double)length.Meters : length => (length / one).ToDouble() * scale)).As().Map(static held => held.Flatten().Strict());
    }

    [Description("Places that differ once stored, the last of a closed line the same as its first")]
    private static Fin<Seq<Complex>> Sampled(VectorSubpath subpath, double tolerance)
        => subpath.Curve().Bind(curve => curve.Sample(tolerance)).Map(points => {
            Seq<Complex> line = points.Map(static at => at.Position.Planar).Strict();
            Seq<Complex> apart = line.Zip(line.Tail).Filter(static side => Stored(side.First) != Stored(side.Second)).Map(static side => side.First).Strict();
            return apart + (subpath.Closed || subpath.Segments[^1].End == subpath.Start ? apart.Head : line.Last).ToSeq();
        });

    [Description("Outlines with what the rule covers on their left, without those that have it on both sides")]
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

    [Description("Each place with its distance along the line")]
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

    // --- [STROKES]

    [Description("Each drawn length of a stroke as a path of its own, with a place wherever its width begins to change")]
    private static Fin<Seq<Seq<field_waypoint>>> Stroked(VectorStroke stroke, Seq<Complex> line, double tolerance, Func<UnitsNet.Length, double> meters) {
        Seq<(Complex At, double Along)> places = Measured(line);
        double[] distances = [.. places.Map(static place => place.Along)];
        double whole = distances[^1];
        bool closed = line[0] == line[^1];
        (Seq<double> runs, double phase) = stroke.Dashed(meters);
        Func<double, (double Aside, double Half, double Pressure)> pen = Pen(stroke, whole, meters);
        Seq<(Complex At, double Along)> stops = (Seq(meters(stroke.StartTaper), whole - meters(stroke.EndTaper)) + stroke.Profile.Map(static double (row) => row.At).Map(at => at * whole))
            .Filter(stop => stop > 0d && stop < whole).Map(Placed).Strict();
        return Fault.Unless(stroke is not { StartCap: VectorCap.Butt, EndCap: VectorCap.Butt }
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
            double low = from + (stroke.StartCap is VectorCap.Butt ? pen(from).Half : 0d);
            double high = to - (stroke.EndCap is VectorCap.Butt ? pen(to).Half : 0d);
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

    [Description("Distance of the stroke's middle from its path, half its width and its share of the full width, by the distance along a path of a length. A closed path goes on past its end")]
    private static Func<double, (double Aside, double Half, double Pressure)> Pen(VectorStroke stroke, double whole, Func<UnitsNet.Length, double> meters) {
        (double half, double offset, double start, double end) = (meters(stroke.Width) / 2d, meters(stroke.Offset), meters(stroke.StartTaper), meters(stroke.EndTaper));
        (Func<double, double> left, Func<double, double> right) = (Side(static row => row.Left), Side(static row => row.Right));
        return along => {
            double on = along > whole ? along - whole : along;
            double tapered = Risen(on, start) * Risen(whole - on, end);
            (double one, double other) = (tapered * left(on / whole), tapered * right(on / whole));
            return (offset + half * (one - other) / 2d, half * (one + other) / 2d, (one + other) / 2d);
        };

        Func<double, double> Side(Func<(Fraction At, Fraction Left, Fraction Right), double> read)
            => stroke.Profile.IsEmpty ? static _ => 1d : LinearSpline.InterpolateSorted(
                [-1d, .. stroke.Profile.Map(static double (row) => row.At), 2d], [read(stroke.Profile[0]), .. stroke.Profile.Map(read), read(stroke.Profile[^1])]).Interpolate;

        static double Risen(double distance, double taper) => taper > 0d ? double.Clamp(distance / taper, 0d, 1d) : 1d;
    }
}

public enum VectorReading {
    [Description("Premultiplied color on a page of light, or the first four separations on a page of inks")] Ink,
    [Description("Share of each pixel the drawing covers, whatever its opacity")] Coverage,
    [Description("Pixels to the nearest edge, negative inside, then the direction out of the shape, then coverage")] Distance,
    [Description("Distance in three channels, for a map read larger than it was drawn")] MultichannelDistance,
    [Description("Place in the stroke a pixel lies on: distance along its path, pixels from its middle, negative on the left, half its width in pixels, and its heading in radians")] Stroke,
    [Description("Whole number of the topmost shape, whatever its paint, 0 on empty ground")] Shape,
    [Description("Separations of inks five to eight, one tint per channel, with unused channels at zero")] LaterInks,
}

[Description("A drawing laid on a sheet, and the picture that shows it")]
public sealed record VectorView(VectorDrawing Drawing, PixelExtent Extent) : PictureGenerator {
    [Description("First pixel shown, where the picture is a part of a larger one. Parts meet without a seam, and so does a mask with the ink it holds")] public Point Corner { get; init; }
    [Description("Side of one pixel on the sheet")] public UnitsNet.Length Pixel { get; init; } = VectorDrawing.UserUnit;
    [Description("Length on the sheet over the length drawn, 0.05 at 1:20")] public double Scale { get; init; } = 1d;
    [Description("Where the origin of the drawing lands on the sheet, from its top left corner")] public (UnitsNet.Length X, UnitsNet.Length Y) Origin { get; init; }
    [Description("Pixels of the sheet to pixels of the picture, perspective included")] public Matrix4x4 Projection { get; init; } = Matrix4x4.Identity;
    public ColorEncoding Encoding { get; init; } = ColorEncoding.Srgb;
    [Description("Process inks that come before the spot inks. With neither, the page holds light")]
    public VectorProcess Process { get; init; }
    [Description("Number of spot inks after the process inks, up to eight inks in all")]
    public byte SpotInks { get; init; }
    public int InkCount => (int)Process + SpotInks;
    [Description("Pixels an outline may leave its curve by, the finest step at 0")] public float Flatness { get; init; }
    [Description("Amplitude of the noise that hides the steps of a gradient")] public float Dither { get; init; }
    [Description("Pixels from an edge at which a distance ends, more than 0 to read one. A stroke is read as far beside its line. Edges as far beside the view count")] public float Reach { get; init; }
    public VectorReading Reading { get; private init; }

    [Description("Colors nearest to those of the picture in which a drawing blends: sRGB, Display P3 or Rec. 2020, linear or on the sRGB curve")]
    public ColorEncoding Page
        => new(Encoding.Gamut == Gamut.StandardRgb || Encoding.Gamut == Gamut.DisplayP3 ? Encoding.Gamut : Gamut.Rec2020, Encoding.Transfer is Transfer.Linear ? Encoding.Transfer : Transfer.Gamma.Srgb);

    [Description("Units of 1/96 inch in the drawing to pixels of the whole picture")]
    public Matrix4x4 Placement
        => new Matrix4x4(Matrix3x2.CreateScale((float)((VectorDrawing.UserUnit / Pixel).ToDouble() * Scale))
            * Matrix3x2.CreateTranslation((float)(Origin.X / Pixel).ToDouble(), (float)(Origin.Y / Pixel).ToDouble())) * Projection;

    [Description("The drawing in color, or what else is read of it at each pixel")]
    public Picture Picture(VectorReading reading = VectorReading.Ink) {
        Picture shown = new Picture.Generated(Extent, this with { Reading = reading });
        return reading is VectorReading.Ink && InkCount is 0 ? shown.Converted(Page, Encoding) : shown;
    }
}
