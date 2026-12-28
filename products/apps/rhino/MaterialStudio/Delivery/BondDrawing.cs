using System.Numerics;
using MaterialStudio.Surfaces;
using NetTopologySuite.Geometries;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Scales;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record HatchRow(double Angle, Vector2d Base, Vector2d Offset, Seq<double> Dashes) {
    private const int Steepest = 4;

    private static readonly Seq<Direction> s_directions = [
        .. from up in Enumerable.Range(0, Steepest + 1)
           from along in Enumerable.Range(-Steepest, 2 * Steepest + 1)
           where BigInteger.GreatestCommonDivisor(along, up).IsOne && (up > 0 || along > 0)
           select Direction.Of(along, up),
    ];

    private sealed record Direction(Vector2d Along, double Period, double Shift) {
        internal double Spacing => 1d / Period;

        internal double Across(Coordinate at) => at.Y * Along.X - at.X * Along.Y;

        internal double Station(Coordinate at) => at.X * Along.X + at.Y * Along.Y;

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

    internal static Fin<Seq<HatchRow>> Of(Seq<LineString> lines, double tolerance)
        => lines.Bind(static line => toSeq(line.Coordinates.Zip(line.Coordinates.Skip(1)))).Filter(pair => pair.First.Distance(pair.Second) > 4d * tolerance)
            .Traverse(pair => Lying(pair.First, pair.Second, tolerance)).As()
            .Map(rows => toSeq(rows.GroupBy(static row => (row.Direction, row.Row))).Map(same => Of(same.Key.Direction, same.Key.Row * Pitch(same.Key.Direction, tolerance),
                Merged(toSeq(same).Map(static row => (row.From, row.To)), same.Key.Direction.Period, 4d * tolerance))).Strict());

    private static double Pitch(Direction direction, double tolerance) => direction.Spacing / double.Max(1d, double.Round(direction.Spacing / (4d * tolerance)));

    private static Fin<(Direction Direction, int Row, double From, double To)> Lying(Coordinate from, Coordinate to, double tolerance) {
        Direction direction = s_directions.Fold(s_directions[0], (nearest, held) => Leaning(held) < Leaning(nearest) ? held : nearest);
        double pitch = Pitch(direction, tolerance);
        int rows = (int)double.Round(direction.Spacing / pitch);
        int place = (int)double.Round((direction.Across(from) + direction.Across(to)) / 2d / pitch);
        int course = (int)double.Floor((double)place / rows);
        (double first, double last) = (direction.Station(from) - course * direction.Shift, direction.Station(to) - course * direction.Shift);
        return Fault.Unless(Leaning(direction) <= 4d * tolerance, RhinoReason.Unsupported, nameof(HatchPattern))
            .Map(_ => (direction, place - course * rows, double.Min(first, last), double.Max(first, last)));

        double Leaning(Direction held) => double.Abs(held.Across(to) - held.Across(from));
    }

    private static Seq<(double From, double To)> Merged(Seq<(double From, double To)> spans, double period, double gap) {
        Seq<(double From, double To)> joined = toSeq(spans.Map(span => (From: span.From - Turned(span.From), To: span.To - Turned(span.From))).OrderBy(static span => span.From))
            .Fold(Seq<(double From, double To)>(), (held, span) => held.Last.Filter(last => span.From <= last.To + gap).Match(
                Some: last => held.Take(held.Count - 1).Add((last.From, double.Max(last.To, span.To))),
                None: () => held.Add(span)));
        return joined.Count > 1 && joined[^1].To - period + gap >= joined[0].From
            ? (joined[^1].From - period, double.Max(joined[0].To, joined[^1].To - period)).Cons(joined.Skip(1).Take(joined.Count - 2)).Strict()
            : joined;

        double Turned(double from) => double.Floor(from / period) * period;
    }

    private static HatchRow Of(Direction direction, double across, Seq<(double From, double To)> spans) {
        double start = spans[0].From;
        Seq<double> dashes = spans.Zip(spans.Tail.Add((start + direction.Period, 0d)), static (span, next) => Seq(span.To - span.From, span.To - next.From)).Flatten().Strict();
        return new HatchRow(double.Atan2(direction.Along.Y, direction.Along.X), new Vector2d(start * direction.Along.X - across * direction.Along.Y, start * direction.Along.Y + across * direction.Along.X),
            new Vector2d(direction.Shift, direction.Spacing), dashes.Exists(static dash => dash < 0d) ? dashes : []);
    }

    internal IO<HatchLine> Line(double width)
        => from line in use(() => new HatchLine { Angle = Angle, BasePoint = new Point2d(Base * width), Offset = Offset * width })
           from dashed in IO.lift(() => line.SetDashes(Dashes.Map(dash => dash * width)))
           select line;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BondDrawing {
    private const string Drawn = "joints-of";

    private static LineWidth Pen { get; } = LineGroup.Group035.Width(LineWeight.Narrow);

    internal static UnitsNet.Length Detail(DrawingScale scale) => scale.ToModel(Pen.Width) / 2;

    internal static bool OneLine(DeliverySettings asked, UnitsNet.Length joint) => asked.Joints switch {
        JointLines.ByScale => asked.Drawn.ToPaper(joint) < Pen.Width * 2,
        JointLines.BothEdges => false,
        JointLines.Middle => true,
    };

    internal static Group<StudioState> Rows { get; } = new(
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Drawn) with { Domain = static state => new Domain<DrawingScale>.Offered(DeliverySettings.Series(state.Units).Members) }) with {
            Name = "Drawing scale",
            Face = static (state, scale) => new Item<DrawingScale>(DeliverySettings.Series(state.Units).Notation(scale).IfNone(scale.ToString)),
        },
        Row.Of(static (StudioState state) => state.Bench.Delivery.Joints) with {
            Name = "Joint lines",
            Help = "By scale draws both edges of a joint while a pen leaves white between them, and one line down its middle when it does not.",
        },
        Row.Run<StudioState>("Draw True Joints", static state => MaterialFiles.OnTarget(state, Joints)) with {
            Help = "The joints of this wall as it is laid, cut at corners and openings, on the layer Joints. Drawing again replaces them.",
        },
        Row.Run<StudioState>("Make a Hatch", static state => MaterialFiles.Formed(state, finish => Pattern(state, finish))) with {
            Help = "One repeat of the bond at true size, in the model and in every detail. Rhino’s Hatch command uses it next.",
        }) { Name = "Drawing", Shown = static state => state.Finish.IsSome };

    // --- [JOINTS]

    private static IO<Unit> Joints(StudioState state, MaterialFinish finish, MaterialTarget target) {
        (RhinoDoc doc, DeliverySettings asked) = (state.Document, state.Bench.Delivery);
        return from read in LaidUnits.Read(doc, finish, Detail(asked.Drawn))
               from walls in WallSurface.Of(doc, finish, target)
               let middles = OneLine(asked, read.Laid.Joint)
               from drawn in MaterialBake.InBackground(IO.lift(() => walls.Map(wall => (wall.Owner, Lines: wall.Flats.Bind(flat => flat.Drawn(read.Laid, middles)).Strict(), Curved: wall.Flats.Count > 1)).Strict()))
               from written in Commits.Commit(doc, $"Joints at {asked.Drawn}", Written(doc, drawn))
               from told in Notice.Tell(middles
                   ? $"{written.Value} joint lines are on the layer Joints, one down the middle of each joint at {asked.Drawn}."
                   : $"{written.Value} joint lines are on the layer Joints, both edges of each joint at {asked.Drawn}.")
               select unit;
    }

    private static IO<int> Written(RhinoDoc doc, Seq<(Guid Owner, Seq<Polyline> Lines, bool Curved)> walls)
        => from layer in Layers.Table.Put(doc, "Joints", [
               Step.Set<Layer, double>(static held => held.PlotWeight, static (held, weight) => held.PlotWeight = weight, PlotWeight.Of(Pen).ToHost()),
           ])
           from earlier in walls.Map(static wall => wall.Owner).Distinct().Strict().MapM(owner => new ObjectTarget.UserString(Drawn, Some(owner.ToString())).In(doc)
               .Map(static found => found.Map(static line => line.Id).Strict()))
           let stale = earlier.Flatten().Strict()
           from cleared in unless(stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           from added in walls.MapM(wall => Added(doc, layer.Index, wall.Owner, wall.Lines, wall.Curved))
           select added.Sum(static held => held);

    private static IO<int> Added(RhinoDoc doc, int layer, Guid owner, Seq<Polyline> lines, bool curved)
        => (from attributes in use(doc.CreateDefaultAttributes)
            from stated in Calls.Accepted(() => {
                attributes.LayerIndex = layer;
                return attributes.SetUserString(Drawn, owner.ToString());
            })
            from curves in Scopes.Acquired(IO.lift(() => lines.Map<Curve>(static line => new PolylineCurve(line)).Strict()))
            from joined in curved
                ? Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(curves, doc.ModelAbsoluteTolerance), minimum: 0))
                : IO.pure(curves)
            from added in ObjectEdits.Add(doc, joined.Map(curve => new GeometryPair(curve, Some(attributes))).Strict())
            select added.Count).Bracket();

    // --- [HATCH]

    private static IO<Unit> Pattern(StudioState state, MaterialFinish finish)
        => from read in LaidUnits.Read(state.Document, finish, Detail(state.Bench.Delivery.Drawn))
           from rows in IO.lift(() => HatchRow.Of(read.Laid.Middles, (Detail(state.Bench.Delivery.Drawn) / finish.Width).ToDouble()))
           from pattern in HatchPatterns.Table.Put(state.Document, state.Title, [
               Step.Write<HatchPattern>(held => (from lines in rows.MapM(row => row.Line(finish.Width.Meters.ToDouble()))
                                                 from stated in IO.lift(() => {
                                                     (held.FillType, held.PatternUnitSystem, held.AlwaysModelDistances) = (HatchPatternFillType.Lines, UnitSystem.Meters, true);
                                                     return Fault.Unless(held.SetHatchLines(lines) == lines.Count, RhinoReason.Declined, nameof(HatchPattern.SetHatchLines));
                                                 })
                                                 select stated).Bracket()),
           ])
           from current in HatchPatterns.Table.MakeCurrent(state.Document, pattern.Id)
           from told in Notice.Tell($"The hatch pattern {pattern.Name} is in the model at true size, and Hatch uses it next.")
           select unit;
}
