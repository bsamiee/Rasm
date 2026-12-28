using Rasm.Materials.Layouts;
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

public sealed class MaterialOverridesTests(Fixtures fixtures) {
    private const string Repair = "Repoint strokes";

    private static readonly SurfaceStroke s_stroke = new(new Guid("0c9f5d34-7a1e-4e06-8b52-3d6f9a2c4b71"),
        [new StrokePoint(new Point3d(1, 0, 1), -Vector3d.YAxis, 0.2, 1d), new StrokePoint(new Point3d(3, 0, 1), -Vector3d.YAxis, 0.2, 0.5)]);

    private static Brep Wall() => new Box(Plane.WorldXY, new Interval(0, 4), new Interval(0, 0.2), new Interval(0, 3)).ToBrep();

    private static IO<Seq<PlacedObject>> Pieces(RhinoDoc doc, params Seq<Guid> instances)
        => IO.lift(() => instances.Map(id => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)).Strict()).Bind(static found => Instances.Placed(found));

    private static MaterialOverrides Marked(MaterialOverrides held)
        => held.Paint(Repair, s_stroke) with { Stated = Some(MaterialSeed.Named("7")), Units = [new LayoutChoice(new LayoutPlace(3, 5))] };

    private static IO<Unit> Marked(RhinoDoc doc, Seq<PlacedObject> on) => MaterialOverrides.Edit(doc, on, static (_, held) => Marked(held)).Map(static _ => unit);

    private static Point3d First(MaterialOverrides held) => Assert.Single(held.Strokes).Stroke.Points[0].At;

    [Fact]
    public async Task AWallPaintedBeforeItBecameABlockShowsItsStrokeWhereEachInstanceStands() {
        Transform moved = Transform.Translation(10, 5, 0);
        Transform turned = Transform.Rotation(double.Pi / 2d, Vector3d.ZAxis, Point3d.Origin);
        Seq<(PlacedObject Placed, MaterialOverrides Overrides)> read = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from wall in use(Wall)
             from attributes in use(static () => new ObjectAttributes())
             from painted in Marked(new MaterialOverrides(MaterialSeed.Of([]))).Attributes.IterM(step => step.Run(attributes))
             from definition in Definitions.Add(doc, new DefinitionMetadata("Wall"), Point3d.Origin, [new GeometryPair(wall, Some(attributes))])
             from placed in Instances.Place(doc, definition, [moved, turned])
             from pieces in Pieces(doc, placed)
             from found in MaterialOverrides.Read(pieces)
             select found).Bracket()));

        Assert.Equal(2, read.Count);
        Assert.All(Seq(moved, turned).Zip(read), static pair => RhinoHost.PointsClose(pair.First * s_stroke.Points[0].At, First(pair.Second.Overrides), RhinoMath.SqrtEpsilon));
    }

    [Fact]
    public async Task WhatOneInstanceStatesGoesWithItsCopyAndItsMoveAndOneUndoTakesItAway() {
        string file = await fixtures.PathAsync("painted.3dm");
        Transform move = Transform.Translation(0, 7, 0);
        (Seq<(PlacedObject Placed, MaterialOverrides Overrides)> read, int steps, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> undone) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            (from wall in use(Wall)
             from definition in Definitions.Add(doc, new DefinitionMetadata("Wall"), Point3d.Origin, [new GeometryPair(wall, None)])
             from placed in Instances.Place(doc, definition, [Transform.Identity, Transform.Translation(10, 0, 0)])
             from pieces in Pieces(doc, placed)
             let before = doc.GetUndoRecords().Length
             from marked in Marked(doc, pieces.Take(1).Strict())
             let steps = doc.GetUndoRecords().Length - before
             from reverted in IO.lift(() => Assert.True(doc.Undo()))
             from cleared in Pieces(doc, placed).Bind(MaterialOverrides.Read)
             from again in Pieces(doc, placed).Bind(held => Marked(doc, held.Take(1).Strict()))
             from copy in IO.lift(() => Assert.IsType<RhinoObject>(doc.Objects.FindId(doc.Objects.Transform(placed[0], move, deleteOriginal: false)), exactMatch: false).Id)
             from found in Pieces(doc, placed.Add(copy)).Bind(MaterialOverrides.Read)
             from saved in RhinoHost.Write(doc, file)
             select (found, steps, cleared)).Bracket()));
        Seq<(PlacedObject Placed, MaterialOverrides Overrides)> reopened = await RhinoHost.RunAsync((
            from doc in use(() => Assert.IsType<RhinoDoc>(RhinoDoc.OpenHeadless(file)))
            from pieces in Pieces(doc, read.Map(static row => row.Placed.Owner.Id).Strict())
            from found in MaterialOverrides.Read(pieces)
            select found).Bracket());

        Assert.Equal(1, steps);
        Assert.All(undone.Add(read[1]), static row => Assert.Equal(new MaterialOverrides(row.Overrides.Usual), row.Overrides));
        Assert.Equal(Marked(undone[0].Overrides), read[0].Overrides);
        RhinoHost.PointsClose(move * s_stroke.Points[0].At, First(read[2].Overrides), RhinoMath.SqrtEpsilon);
        Assert.Equal(read.Map(static row => row.Overrides).Strict(), reopened.Map(static row => row.Overrides).Strict());
    }
}
