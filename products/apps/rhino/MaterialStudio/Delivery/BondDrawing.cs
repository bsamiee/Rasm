using System.Numerics;
using MaterialStudio.Surfaces;
using Rasm.Drafting;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Materials;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BondDrawing {
    private static LineWidth Pen { get; } = LineGroup.Group035.Width(LineWeight.Narrow);

    private static readonly UnitsNet.Length s_slack = UnitsNet.Length.FromMillimeters(0.2m);

    private static readonly WallGeometry s_lines = new("Joints", "joints-of") { Style = [Step.Set(static (Layer held) => held.PlotWeight, PlotWeight.Of(Pen).ToHost())] };

    internal static Group<StudioState> Rows { get; } = new(
        Row.Of(Property.Of(static (StudioState state) => state.Bench.Delivery.Drawn) with { Domain = static state => new Domain<DrawingScale>.Offered(DeliverySettings.Series(state.Units).Members) }) with {
            Name = "Drawing scale",
            Face = static (state, scale) => new Item<DrawingScale>(DeliverySettings.Named(state.Units, scale)),
        },
        Row.Of(static (StudioState state) => state.Bench.Delivery.Units) with {
            Name = "Bricks",
            Face = static (_, units) => new Item<MaterialUnitState>(units is MaterialUnitState.Laid ? "As fired and laid" : "As set out"),
            Help = "Draw and model the actual gaps, turns and uneven edges left by firing and laying. The order stays the same.",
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
        (RhinoDoc doc, DrawingScale scale, JointLines joints) = (state.Document, state.Bench.Delivery.Drawn, state.Bench.Delivery.Joints);
        return (from reached in target.Reached(doc).Map(static rows => rows.Filter(static row => row.Placed.Shows()).Strict())
                from surface in Placement.Surface(state, finish, reached, Some(scale.ToModel(Pen.Width) / 2))
                from run in LaidRun.Read(finish, surface, state.Bench.Delivery.Units)
                let middles = joints switch {
                    JointLines.ByScale => scale.ToPaper(UnitsNet.Length.FromMeters(Quantities.Exact(run.Widest * finish.Scale))) < Pen.Width * 2,
                    JointLines.BothEdges => false,
                    JointLines.Middle => true,
                }
                from drawn in IO.lift(() => run.Drawn(middles)).OffMainThread
                from walls in drawn.MapM(face => from sides in Scopes.Acquired(IO.lift(() => face.Lines.Map<Curve>(static line => new PolylineCurve(line)).Strict()))
                                                 from joined in face.Meshed ? Scopes.Acquired(Calls.Many(() => Curve.JoinCurves(sides, doc.ModelAbsoluteTolerance), minimum: 0)) : IO.pure(sides)
                                                 select (Wall: face.Wall.ToString(), Parts: joined.Map(static curve => (Shape: (GeometryBase)curve, Drawn: Option<Action<ObjectAttributes>>.None)).Strict()))
                from written in Commits.Commit(doc, $"Joints at {scale}", s_lines.Replace(doc, reached.Map(static row => row.Placed.Owner.Id.ToString()), walls))
                from told in Notice.Tell(LocalText.Write(middles ? "{count, number} joint lines are on the layer Joints, one down the middle of each joint at {scale}."
                        : "{count, number} joint lines are on the layer Joints, both edges of each joint at {scale}.", ("count", written), ("scale", DeliverySettings.Named(state.Units, scale)))
                    + (run.LacksShapes ? " Pieces shaped by a picture are drawn as rectangles." : "")
                    + LaidSurface.Told(run.Left, "nothing says how the bond runs over it"))
                select unit).Bracket();
    }

    // --- [HATCH]

    private static IO<Unit> Pattern(StudioState state, MaterialFinish finish) {
        return from laid in MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)), State = state.Bench.Delivery.Units }).OffMainThread
               from fill in IO.lift(() => HatchFill.Lined.Repeating((finish.Width, finish.Width),
                   Shown(laid.Pieces.Map(static piece => double.Min(piece.Size.Length, piece.Size.Height)).Min(finish.Formed.Meters.ToDouble())),
                   laid.Middles().Filter(static line => line[0].Bulge is 0d).Map(line => (Placed(line[0].Position), Placed(line[1].Position))).Strict(), trueSize: true, tolerance: Some(s_slack)))
               from row in IO.lift(HatchPatterns.Standard(state.Title, fill).ToFin(Fault.Of(RhinoReason.Unsupported, nameof(HatchPattern))))
               from pattern in HatchPatterns.Table.Put(state.Document, row.Key, row.Edits)
               from current in HatchPatterns.Table.MakeCurrent(state.Document, pattern.Id)
               from told in Notice.Tell(LocalText.Write("The hatch pattern {name} is in the model at true size, and Hatch uses it next.", ("name", pattern.Name))
                   + (LaidSurface.IsRounded(laid) ? " Its joints along an arc are missing, as a hatch has straight lines alone." : ""))
               select unit;

        UnitsNet.Length Shown(double meters) => UnitsNet.Length.FromMeters(Quantities.Exact(meters * finish.Scale));

        (UnitsNet.Length X, UnitsNet.Length Y) Placed(Complex at) => (Shown(at.Real), Shown(at.Imaginary));
    }
}
