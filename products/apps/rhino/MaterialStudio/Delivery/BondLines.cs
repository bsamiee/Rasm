using System.Collections.Generic;
using System.Numerics;
using NetTopologySuite.Geometries;
using Rasm.Geometry.Curves;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Render.Materials;
using Rhino.DocObjects;
using SuperLinq;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record JointLine(JointLine.Direction Way, double Across, double From, double To) {
    private const int Steepest = 4;

    private static readonly Seq<Direction> s_directions = [
        .. from up in Enumerable.Range(0, Steepest + 1)
           from along in Enumerable.Range(-Steepest, 2 * Steepest + 1)
           where BigInteger.GreatestCommonDivisor(along, up).IsOne && (up > 0 || along > 0)
           select Direction.Of(along, up),
    ];

    internal sealed record Direction(Vector2d Along, double Period, double Shift) {
        internal double Spacing => 1d / Period;

        internal double Across(Coordinate at) => at.Y * Along.X - at.X * Along.Y;

        internal double Station(Coordinate at) => at.X * Along.X + at.Y * Along.Y;

        internal Vector2d At(double station, double across) => new(station * Along.X - across * Along.Y, station * Along.Y + across * Along.X);

        internal static Direction Of(int along, int up) {
            double period = double.Hypot(along, up);
            (int x, int y) = (from b in Enumerable.Range(-Steepest, 2 * Steepest + 1)
                              from a in Enumerable.Range(-Steepest, 2 * Steepest + 1)
                              where along * b - up * a is 1
                              orderby int.Abs(a) + int.Abs(b)
                              select (a, b)).First();
            return new Direction(new Vector2d(along / period, up / period), period, (x * along + y * up) / period);
        }
    }

    private double Length => To - From;

    private LineString Line {
        get {
            (Vector2d from, Vector2d to) = (Way.At(From, Across), Way.At(To, Across));
            return GeometryFactory.Default.CreateLineString([new(from.X, from.Y), new(to.X, to.Y)]);
        }
    }

    internal static Fin<JointLine> Of(LineString line, double slack) {
        (Coordinate from, Coordinate to) = (line.Coordinates[0], line.Coordinates[^1]);
        Direction way = s_directions.Fold(s_directions[0], (nearest, held) => Leaning(held) < Leaning(nearest) ? held : nearest);
        (double first, double last) = (way.Station(from), way.Station(to));
        return Fault.Unless(line.NumPoints is 2 && Leaning(way) <= slack, RhinoReason.Unsupported, nameof(HatchPattern))
            .Map(_ => new JointLine(way, (way.Across(from) + way.Across(to)) / 2d, double.Min(first, last), double.Max(first, last)));

        double Leaning(Direction held) => double.Abs(held.Across(to) - held.Across(from));
    }

    // --- [COURSES]

    internal static Seq<Seq<JointLine>> Courses(IEnumerable<JointLine> parallel, double slack)
        => toSeq(parallel.OrderBy(static line => line.Across).Segment((line, before, _) => line.Across - before.Across > slack)).Map(static course => toSeq(course).Strict()).Strict();

    internal static double Mean(Seq<JointLine> course) => course.Sum(static line => line.Across * line.Length) / course.Sum(static line => line.Length);

    internal static Seq<(double From, double To)> Joined(Seq<(double From, double To)> spans, double gap)
        => toSeq(spans.OrderBy(static span => span.From)).Fold(Seq<(double From, double To)>(), (held, span) => held.Last.Filter(last => span.From <= last.To + gap).Match(
            Some: last => held.Take(held.Count - 1).Add((last.From, double.Max(last.To, span.To))),
            None: () => held.Add(span)));

    internal static Seq<LineString> Unbroken(Seq<LineString> lines, double slack) {
        Seq<(LineString Line, Option<JointLine> Straight)> read = lines.Map(line => (line, Of(line, slack).ToOption())).Strict();
        return (toSeq(read.Choose(static row => row.Straight).GroupBy(static line => line.Way)).Bind(parallel => Courses(parallel, slack))
                .Bind(course => Joined(course.Map(static line => (line.From, line.To)), slack).Map(span => (course[0] with { Across = Mean(course), From = span.From, To = span.To }).Line))
            + read.Filter(static row => row.Straight.IsNone).Map(static row => row.Line)).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class BondLines {
    internal const int Repeats = 2;

    private const double Slack = 2e-4;
    private const double Turn = 5d;

    internal static double SlackOver(double side) => Slack / side;

    // --- [READING]

    internal static IO<MaterialPieces> Read(MaterialFinish finish, Envelope repeats) {
        double formed = finish.Formed.Meters.ToDouble();
        return MaterialBake.InBackground(MaterialPieces.Of(finish.Design,
            new LayoutRequest(new LayoutFace(Corner(repeats.MinX, repeats.MinY), Corner(repeats.MaxX, repeats.MaxY))) { Tile = Some((finish.Formed, finish.Formed)) }));

        Vector3 Corner(double across, double up) => new((float)(across * formed), (float)(up * formed), 0f);
    }

    internal static IO<MaterialPieces> Read(MaterialFinish finish) => Read(finish, new Envelope(0d, Repeats, 0d, Repeats));

    // --- [LINES]

    internal static Seq<LineString> Drawn(Seq<MaterialPiece> pieces, Seq<LayoutJoint> joints, bool middles, double side = 1d)
        => middles ? Middles(joints, side)
            : pieces.Bind(static piece => piece.Outline.Shell.Cons(piece.Outline.Holes).Zip(piece.Outline.Rings)).Bind(static ring => Uncut(ring.First, ring.Second))
                .Filter(static path => path.Count > 1).Map(path => Line(path, side)).Strict();

    internal static Seq<LineString> Middles(Seq<LayoutJoint> joints, double side = 1d)
        => JointLine.Unbroken(joints.Map(joint => Line(joint.Line.Spans.Bind(static span => span.Segment is VectorSegment.Arc arc
            ? arc.Centered(span.Start).Map(static held => Stepped(held.Sweep, held.At)).IfNone(Seq(span.Start))
            : Seq(span.Start)).Add(joint.Line.Segments[^1].End), side)).Strict(), SlackOver(side));

    private static LineString Line(Seq<Complex> path, double side)
        => GeometryFactory.Default.CreateLineString([.. path.Map(at => new Coordinate(at.Real / side, at.Imaginary / side))]);

    private static Seq<Seq<Complex>> Uncut(Seq<ArcVertex> ring, Seq<(Complex From, Complex To, Option<CircularArc> Arc)> sides) {
        Seq<(bool Cut, Seq<Complex> Path)> walked = ring.Zip(sides, static (vertex, side) =>
            (vertex.IsCut, side.Arc.Map(static arc => Stepped(arc.Sweep, arc.At)).IfNone(Seq(side.From)))).Strict();
        return toSeq(Range(0, walked.Count)).Find(at => walked[at].Cut).Match(
            Some: at => toSeq((walked.Skip(at + 1) + walked.Take(at + 1)).Segment(static (_, before, _) => before.Cut)).Map(static run => toSeq(run).Strict())
                .Map(static run => run.Init.Bind(static side => side.Path).Add(run[^1].Path[0]).Strict()).Strict(),
            None: () => Seq(walked.Bind(static side => side.Path).Add(walked[0].Path[0]).Strict()));
    }

    private static Seq<Complex> Stepped(double sweep, Func<double, Complex> at) {
        int count = int.Max(1, (int)double.Ceiling(double.Abs(sweep) / double.DegreesToRadians(Turn)));
        return toSeq(Range(0, count)).Map(step => at((double)step / count)).Strict();
    }
}
