using System.Numerics;
using MaterialStudio.Delivery;
using MaterialStudio.Editing;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
using Xunit;

namespace MaterialStudio.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class BrickSolidsTests(Fixtures fixtures) {
    private const double Joint = 0.0095;
    private const double Thickness = 0.1025;

    private static ArcPolygon Arch => new([new(new(-0.5, 0d)), new(new(0.5, 0d)), new(new(0.5, 1.5), 1d), new(new(-0.5, 1.5))]);

    [Fact]
    public async Task BricksAroundAnArchAreClosedSolidsAJointClearOfItsRingInsideTheirWall() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Seq<(Seq<Complex> Outline, bool Cut)> bricks, Seq<(bool Solid, BoundingBox Box)> solids, double metre) = await RhinoHost.RunAsync((
            from units in DocumentUnits.Read(doc)
            let metre = Quantities.As(UnitsNet.Length.FromMeters(1d), units.Length)
            from wall in IO.lift(() => {
                using Brep shape = new Box(Plane.WorldXY, new Interval(-2d * metre, 2d * metre), new Interval(0d, Thickness * metre), new Interval(0d, 3d * metre)).ToBrep();
                return doc.Objects.AddBrep(shape);
            })
            from stated in SolidBrick.Openings.Save(doc, new ObjectTarget.Ids([wall]),
                [new Placed<MasonryOpening>(Point3d.Origin, metre * Vector3d.XAxis, metre * Vector3d.ZAxis, metre * Vector3d.YAxis, new MasonryOpening(Arch))])
            from worn in new MaterialTarget.Surfaces([SurfaceTarget.Whole(wall)]).Assign(doc, new MaterialFinish(MaterialDesign.Of("wall", MaterialPresets.material_fired_clay_extruded).ThrowIfFail()))
            from selected in Calls.Accepted(() => doc.Objects.Select(wall))
            from state in StudioState.Read(doc)
            from read in SolidBrick.Read(state, Assert.Single(state.Finish.ToSeq()), state.Laid[0].Placed, state.Laid[0].Overrides)
            from made in Scopes.Acquired(Scopes.Transfer(read.Filter(static brick => brick.Piece.IsCut).Map(brick => brick.Solid.Run(units.Tolerances, brick.Piece.Outline)).Strict()))
            select (
                read.Map(brick => (Outline: brick.Piece.Outline.Flattened(1e-4).Flatten().Map(at => brick.Solid.Frame.PointAt(at.Real * brick.Solid.Scale, at.Imaginary * brick.Solid.Scale))
                    .Map(at => new Complex(at.X / metre, at.Z / metre)).Strict(), Cut: brick.Piece.IsCut)).Strict(),
                made.Map(static solid => (solid.IsSolid, solid.GetBoundingBox(accurate: true))).Strict(), metre)).Bracket().OnMainThread);

        ArcPolygon clear = Arch.Inflated(0.98 * Joint);
        ArcPolygon near = Arch.Inflated(1.05 * Joint);
        double slack = 1e-3 * metre;

        Assert.All(bricks, brick => Assert.All(brick.Outline, at => Assert.False(clear.Contains(at))));
        Assert.True(bricks.Count(brick => brick.Cut && brick.Outline.Exists(near.Contains)) > 20);
        Assert.All(solids, solid => {
            Assert.True(solid.Solid);
            Assert.InRange(solid.Box.Min.Y, -slack, slack);
            Assert.InRange(solid.Box.Max.Y, 0d, Thickness * metre + slack);
        });
    }
}
