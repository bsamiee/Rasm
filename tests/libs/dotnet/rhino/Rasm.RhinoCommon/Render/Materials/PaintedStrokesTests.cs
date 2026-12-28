using System.Numerics;
using Rasm.Imaging.Shading;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Render.Materials;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PaintedStrokesTests(Fixtures fixtures) {
    private const string Repair = "Repoint strokes";

    private static readonly SurfaceStroke s_stroke = new(new Guid("0c9f5d34-7a1e-4e06-8b52-3d6f9a2c4b71"),
        [new StrokePoint(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d), new StrokePoint(new Point3d(3, 0, 1), -Vector3d.YAxis, 0.2, 0.5)]);

    private static Brep Wall() => new Box(Plane.WorldXY, new Interval(0, 4), new Interval(0, 0.2), new Interval(0, 3)).ToBrep();

    private static IO<Seq<PlacedObject>> Pieces(RhinoDoc doc, params Seq<Guid> instances)
        => IO.lift(() => instances.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Strict()).Bind(static found => Instances.Placed(found));

    private static IO<Unit> Painted(RhinoDoc doc, Seq<PlacedObject> on, SurfaceStroke stroke)
        => PaintedStrokes.Edit(doc, on, (_, held) => held.Add(Repair, stroke)).Map(static _ => unit);

    private static Point3d First(PlacedValue<Seq<PaintedStroke>> row) => Assert.Single(row.Value).Stroke.Points[0].At;

    [Fact]
    public async Task AWallPaintedBeforeItBecameABlockShowsItsStrokeWhereEachInstanceStands() {
        Transform moved = Transform.Translation(10, 5, 0);
        Transform turned = Transform.Rotation(double.Pi / 2d, Vector3d.ZAxis, Point3d.Origin);
        Seq<PlacedValue<Seq<PaintedStroke>>> read = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from wall in use(Wall)
             from attributes in use(static () => new ObjectAttributes())
             from painted in PaintedStrokes.Record.Store("", Some(Seq(new PaintedStroke(Repair, s_stroke)))).Run(attributes)
             from definition in Definitions.Add(doc, new DefinitionMetadata("Wall"), Point3d.Origin, [new GeometryPair(wall, Some(attributes))])
             from placed in Instances.Place(doc, definition, [moved, turned])
             from pieces in Pieces(doc, placed)
             from found in PaintedStrokes.Record.Read(pieces)
             select found).Bracket()));

        Assert.Equal(2, read.Count);
        Assert.All(Seq(moved, turned).Zip(read), static pair => RhinoHost.PointsClose(pair.First * s_stroke.Points[0].At, First(pair.Second), RhinoMath.SqrtEpsilon));
    }

    [Fact]
    public async Task AStrokeOnOneInstanceGoesWithItsCopyAndItsMoveAndOneUndoTakesItAway() {
        string file = await fixtures.PathAsync("painted.3dm");
        Transform move = Transform.Translation(0, 7, 0);
        (Seq<PlacedValue<Seq<PaintedStroke>>> read, int steps, Seq<PlacedValue<Seq<PaintedStroke>>> undone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from wall in use(Wall)
             from definition in Definitions.Add(doc, new DefinitionMetadata("Wall"), Point3d.Origin, [new GeometryPair(wall, None)])
             from placed in Instances.Place(doc, definition, [Transform.Identity, Transform.Translation(10, 0, 0)])
             from pieces in Pieces(doc, placed)
             let before = doc.GetUndoRecords().Length
             from painted in Painted(doc, pieces.Take(1).Strict(), s_stroke)
             let steps = doc.GetUndoRecords().Length - before
             from reverted in IO.lift(() => Assert.True(doc.Undo()))
             from cleared in Pieces(doc, placed).Bind(PaintedStrokes.Record.Read)
             from again in Pieces(doc, placed).Bind(held => Painted(doc, held.Take(1).Strict(), s_stroke))
             from copy in IO.lift(() => Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.Transform(placed[0], move, deleteOriginal: false)), exactMatch: false).Id)
             from found in Pieces(doc, placed.Add(copy)).Bind(PaintedStrokes.Record.Read)
             from saved in RhinoHost.Write(doc, file)
             select (found, steps, cleared)).Bracket()));
        Seq<PlacedValue<Seq<PaintedStroke>>> reopened = await RhinoHost.RunAsync((
            from doc in use(() => Assert.IsType<RhinoDoc>(RhinoDoc.OpenHeadless(file)))
            from pieces in Pieces(doc, read.Map(static row => row.Placed.Owner.Id).Strict())
            from found in PaintedStrokes.Record.Read(pieces)
            select found).Bracket());

        Assert.Equal(1, steps);
        Assert.All(undone, static row => Assert.Empty(row.Value));
        Assert.Empty(read[1].Value);
        Assert.Equal(s_stroke.Points[0].At, First(read[0]));
        RhinoHost.PointsClose(move * s_stroke.Points[0].At, First(read[2]), RhinoMath.SqrtEpsilon);
        Assert.Equal(read.Map(static row => row.Value).Strict(), reopened.Map(static row => row.Value).Strict());
    }

    [Fact]
    public Task StrokesOfOneFieldReachItsRowsAsSeparatePathsInMetersOfTheMaterial()
        => RhinoHost.RunAsync(RhinoHost.Headless(static _ => IO.lift(static () => {
            SurfaceStroke dab = new(Guid.Empty, [s_stroke.Points[0]]);
            HashMap<string, Seq<field_waypoint>> formed = new PaintedStrokes([]).Add(Repair, s_stroke).Add(Repair, dab).On(static at => new Vector3((float)at.X, (float)-at.Z, (float)-at.Y) / 2f);
            Seq<field_waypoint> rows = Assert.Single(formed.AsIterable()).Value;

            Assert.Equal([uint.MaxValue, 0u, uint.MaxValue, 2u], rows.Map(static row => row.from));
            Assert.All(rows, static row => Assert.Equal(0.05f, row.width, 6));
            Assert.All(rows, static row => Assert.Equal(1f, row.facing.Z, 6));
            Assert.Equal([1f, 0.5f], rows.Take(2).Map(static row => row.pressure));
        })));
}
