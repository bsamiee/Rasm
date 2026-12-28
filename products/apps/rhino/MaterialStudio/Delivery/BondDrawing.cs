using MaterialStudio.Surfaces;
using NetTopologySuite.Geometries;
using Rasm.Drafting;
using Rasm.Drafting.Linework;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record HatchRow(double Angle, Vector2d Base, Vector2d Offset, Seq<double> Dashes) {
    private const double Smallest = 1e-9;

    internal static Fin<Seq<HatchRow>> Of(Seq<LineString> lines, double slack)
        => lines.Filter(line => line.Length > slack).Traverse(line => JointLine.Of(line, slack)).As()
            .Map(read => toSeq(read.Map(static line => Lowered(line, (int)double.Floor(line.Across / line.Way.Spacing))).GroupBy(static line => line.Way))
                .Bind(parallel => Courses(parallel.Key, JointLine.Courses(parallel, slack), slack))
                .Map(course => Of(course[0].Way, JointLine.Mean(course), Joined(course.Map(static line => (line.From, line.To)), course[0].Way.Period, slack))).Strict());

    private static JointLine Lowered(JointLine line, int courses)
        => line with { Across = line.Across - courses * line.Way.Spacing, From = line.From - courses * line.Way.Shift, To = line.To - courses * line.Way.Shift };

    private static Seq<Seq<JointLine>> Courses(JointLine.Direction way, Seq<Seq<JointLine>> courses, double slack)
        => courses.Count > 1 && courses[^1][^1].Across - way.Spacing + slack >= courses[0][0].Across
            ? (courses[^1].Map(static line => Lowered(line, 1)) + courses[0]).Strict().Cons(courses.Skip(1).Take(courses.Count - 2)).Strict()
            : courses;

    private static Seq<(double From, double To)> Joined(Seq<(double From, double To)> spans, double period, double gap) {
        Seq<(double From, double To)> joined = JointLine.Joined(spans.Map(span => (From: span.From - Turned(span.From), To: span.To - Turned(span.From))), gap);
        return joined.Count > 1 && joined[^1].To - period + gap >= joined[0].From
            ? (joined[^1].From - period, double.Max(joined[0].To, joined[^1].To - period)).Cons(joined.Skip(1).Take(joined.Count - 2)).Strict()
            : joined;

        double Turned(double from) => double.Floor(from / period) * period;
    }

    private static HatchRow Of(JointLine.Direction way, double across, Seq<(double From, double To)> spans) {
        double start = spans[0].From;
        Seq<double> dashes = spans.Zip(spans.Tail.Add((start + way.Period, 0d)), static (span, next) => Seq(span.To - span.From, span.To - next.From)).Flatten().Strict();
        return new HatchRow(double.Atan2(way.Along.Y, way.Along.X), way.At(start, across), new Vector2d(way.Shift, way.Spacing), dashes.Exists(static dash => dash < -Smallest) ? dashes : []);
    }

    internal IO<HatchLine> Line(double width)
        => from line in use(() => new HatchLine { Angle = Angle, BasePoint = new Point2d(Base * width), Offset = Offset * width })
           from dashed in IO.lift(() => line.SetDashes(Dashes.Map(dash => dash * width)))
           select line;
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BondDrawing {
    private static LineWidth Pen { get; } = LineGroup.Group035.Width(LineWeight.Narrow);

    private static readonly WallGeometry s_lines = new("Joints", "joints-of") { Style = [Step.Set(static (Layer held) => held.PlotWeight, PlotWeight.Of(Pen).ToHost())] };

    private static UnitsNet.Length Detail(DrawingScale scale) => scale.ToModel(Pen.Width) / 2;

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
        (RhinoDoc doc, DeliverySettings asked, double formed) = (state.Document, state.Bench.Delivery, finish.Formed.Meters.ToDouble());
        return from reached in target.Reached(doc).Map(static rows => rows.Filter(static row => row.Placed.Shows()).Strict())
               from flat in Flat(state, finish, reached)
               from bent in WallSurface.Of(doc, finish, reached, Detail(asked.Drawn))
               let widest = (flat.Bind(static wall => wall.Face.Joints) + bent.Bind(static wall => wall.Laid.Joints)).Map(static joint => joint.Width).Max(0d)
               let middles = OneLine(asked, UnitsNet.Length.FromMeters(Quantities.Exact(widest * finish.Scale)))
               from drawn in MaterialBake.InBackground(IO.lift(() => (
                   flat.Map(wall => (wall.Owner, Lines: BondLines.Drawn(wall.Face.Pieces, wall.Face.Joints, middles).Map(line => Standing(line, wall.Face.Standing)).Strict(), Bent: false))
                   + bent.Map(wall => (wall.Owner, Lines: wall.Drawn(BondLines.Drawn(wall.Laid.Pieces, wall.Laid.Joints, middles, formed)), Bent: true))).Strict()))
               from written in Commits.Commit(doc, $"Joints at {asked.Drawn}", Written(doc, drawn))
               from told in Notice.Tell(middles
                   ? $"{written.Value} joint lines are on the layer Joints, one down the middle of each joint at {asked.Drawn}."
                   : $"{written.Value} joint lines are on the layer Joints, both edges of each joint at {asked.Drawn}.")
               select unit;

        static Polyline Standing(LineString line, Transform standing) => new(line.Coordinates.Select(at => standing * new Point3d(at.X, at.Y, 0d)));
    }

    private static IO<Seq<(Guid Owner, LaidFace Face)>> Flat(StudioState state, MaterialFinish finish, Seq<ReachedSurface> reached)
        => toSeq(reached.GroupBy(static row => row.Placed.Owner.Id)).MapM(wall => Placement.Laid(state, finish, toSeq(wall).Strict()).Map(run => run.Faces
            .Filter(face => wall.Any(row => row.Placed.Object.Id == face.Face.Target.Object)).Map(face => (Owner: wall.Key, Face: face)).Strict())).Map(static walls => walls.Flatten().Strict());

    private static IO<int> Written(RhinoDoc doc, Seq<(Guid Owner, Seq<Polyline> Lines, bool Bent)> walls)
        => (from drawn in walls.MapM(wall => from sides in Scopes.Acquired(IO.lift(() => wall.Lines.Map<Curve>(static line => new PolylineCurve(line)).Strict()))
                                             from joined in wall.Bent
                                                 ? Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(sides, doc.ModelAbsoluteTolerance), minimum: 0))
                                                 : IO.pure(sides)
                                             select (Wall: wall.Owner.ToString(), Parts: joined.Map(static curve => (Shape: (GeometryBase)curve, Drawn: (Action<ObjectAttributes>)(static _ => { }))).Strict()))
            from written in s_lines.Replace(doc, drawn)
            select written).Bracket();

    // --- [HATCH]

    private static IO<Unit> Pattern(StudioState state, MaterialFinish finish)
        => from laid in BondLines.Read(finish)
           let formed = finish.Formed.Meters.ToDouble()
           from rows in IO.lift(() => HatchRow.Of(BondLines.Middles(laid.Joints, formed), BondLines.SlackOver(formed)))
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
