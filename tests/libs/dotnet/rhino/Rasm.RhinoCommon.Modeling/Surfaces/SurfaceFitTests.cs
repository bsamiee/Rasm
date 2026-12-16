using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Surfaces;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SurfaceFitTests {

    // --- [POINT_GRIDS]

    [Fact]
    public void AnIncompleteRowCannotBeSilentlyDroppedFromAPointGrid()
        => Gen.Int[2, 12].Select(Gen.Int[2, 12]).Sample(static (columns, rows) => {
            Seq<Point3d> points = toSeq(Enumerable.Range(0, columns * rows - 1)
                .Select(index => new Point3d(index % columns, index / columns, 0d)));

            _ = Expect.FailedReason(PointGrid.Validated(points, columns), RhinoReason.OutOfRange);
        });

    // --- [CORNERS]

    [Fact]
    public Task ACornerPatchUsesTheSecondIndexForVAndInterpolatesTheBilinearTwist()
        => ModelGrid.Frame.Select(ModelGrid.Fraction, ModelGrid.Fraction).SampleAsync(static async (frame, u, v) => {
            PointGrid grid = PointGrid.Validated([frame.Origin, frame.PointAt(0, 3), frame.PointAt(8, 0), frame.PointAt(8, 3, 5)], 2).ThrowIfFail();

            using Surface patch = await RhinoHost.RunAsync(new SurfaceFit.Corners().Run(ModelGrid.Model, grid).Bind(static made => made.Only));

            Point3d point = patch.PointAt(patch.Domain(0).ParameterAt(u), patch.Domain(1).ParameterAt(v));
            RhinoHost.PointsClose(frame.PointAt(8d * u, 3d * v, 5d * u * v), point, ModelGrid.Model.Absolute);
        }, iter: 16);
}
