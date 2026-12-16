using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Modeling.Meshes;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Meshes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MeshSelectionTests {
    [Fact]
    public async Task RidgeGrowthReportsAnInvalidPreviousPickEvenWhenTheNewEdgeExists() {
        using Mesh sheet = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, 4), new Interval(0, 3), 1, 1);
        MeshSelection selection = new MeshSelection.EdgeRidge(1, [0, sheet.TopologyEdges.Count]) { Iterative = true };
        Fault<RhinoReason> fault = await Expect.FailReasonAsync(selection.Extended(sheet), RhinoReason.OutOfRange);
        Assert.Equal(Some(1), fault.Index);
    }

    [Fact]
    public Task IterativeFaceSelectionContinuesAwayFromThePreviousPickUntilTheBoundary()
        => Gen.Int[5, 12].Select(Gen.Int[5, 12], Gen.Bool, Gen.Bool).SampleAsync(static async (width, height, across, forward) => {
            using Mesh mesh = Mesh.CreateFromPlane(Plane.WorldXY, new Interval(0, width), new Interval(0, height), width, height);
            Vector3d step = (forward ? 1d : -1d) * (across ? Vector3d.XAxis : Vector3d.YAxis);
            Point3d center = new(width / 2 + 0.5, height / 2 + 0.5, 0);
            int[] faces = [.. Enumerable.Range(0, mesh.Faces.Count)];
            int start = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center - step);
            int selected = faces.Single(face => mesh.Faces.GetFaceCenter(face) == center);
            Seq<int> extension = await RhinoHost.RunAsync(new MeshSelection.FaceLoop(selected, [start]) { Iterative = true }.Extended(mesh));
            Point3d[] expected = [.. faces.Select(mesh.Faces.GetFaceCenter)
                .Where(point => (point - center) * step > 0d && Vector3d.CrossProduct(point - center, step).IsZero)
                .OrderBy(point => point.DistanceTo(center))];
            Assert.Equal(expected, extension.Select(mesh.Faces.GetFaceCenter));
        }, iter: 24);
}
