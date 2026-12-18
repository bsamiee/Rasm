using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CurvatureSubjectTests {

    // --- [STATISTICS]

    [Fact]
    public async Task MeshesWithoutPrincipalCurvaturesCannotSupplyStatistics() {
        using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(-6, 3), new Interval(-1, 9), 2, 2);
        _ = await Expect.FailReasonAsync(CurvatureSubject.Statistics(CurvatureStyle.GaussianCurvature, mesh), RhinoReason.Missing);
    }

    // --- [SAMPLING]

    [Fact]
    public Task SamplingLeavesTheTrimmedStationEmptyAndKeepsTheNextStationInPlace()
        => Gen.Int[2, 12].SampleAsync(static async radius => {
            using ArcCurve boundary = new(new Circle(radius));
            using Brep trimmed = Brep.CreateTrimmedPlane(Plane.WorldXY, boundary);
            Assert.NotNull(trimmed);
            BrepFace face = trimmed.Faces[0];
            Assert.True(face.ClosestPoint(new Point3d(0.9 * radius, 0.9 * radius, 0), out double outsideU, out double outsideV));
            Assert.True(face.ClosestPoint(Point3d.Origin, out double centerU, out double centerV));

            Seq<Option<SurfaceCurvature>> samples = await RhinoHost.RunAsync(
                new CurvatureSubject.OnSurface(face, [new Point2d(outsideU, outsideV), new Point2d(centerU, centerV)]).Run(ModelGrid.Model));

            Assert.Collection(samples,
                static outside => Assert.True(outside.IsNone),
                static inside => {
                    using SurfaceCurvature curvature = Assert.Single(inside.ToSeq());
                    Assert.Equal(0d, curvature.Gaussian, RhinoMath.SqrtEpsilon);
                });
        }, iter: 12);
}
