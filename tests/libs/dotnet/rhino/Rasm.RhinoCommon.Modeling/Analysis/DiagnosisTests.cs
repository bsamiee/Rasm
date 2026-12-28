using CsCheck;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DiagnosisTests {
    [Fact]
    public Task OnlyAGapWithinModelToleranceIsDiagnosedAndClosedOnACopy()
        => ModelGrid.Size.Select(ModelGrid.Size, Gen.Int[1, 999], Gen.Bool).SampleAsync(static async (width, depth, deviation, beyond) => {
            double gap = ModelGrid.Model.Absolute * (1d + (beyond ? deviation : -deviation) / 1000d);
            using PolylineCurve open = new([Point3d.Origin, new(width, 0, 0), new(width, depth, 0), new(0, depth, 0), new(0, 0, gap)]);
            Diagnosis<Curve> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open));
            using Curve repaired = await RhinoHost.RunAsync(diagnosis.Repair.Run(ModelGrid.Model, open));
            Assert.Equal(!beyond, diagnosis.Defects.Exists(static defect => defect.Kind == DefectKind.OpenCurve));
            Assert.Equal((!beyond, false), (repaired.IsClosed, open.IsClosed));
            Assert.Equal(2d * (width + depth), repaired.GetLength(), 2d * ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AnInvalidBrepReportsItsValidityLogAloneAndNoEdgeOrOrientationDefect() {
        using Brep broken = new BoundingBox(0, 0, 0, 6, 4, 2).ToBrep();
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValidWithLog(out string log));
        Diagnosis<Brep> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, broken));
        Assert.Equal(Some(log), diagnosis.Log);
        Assert.Equal(DefectKind.Invalid, Assert.Single(diagnosis.Defects).Kind);
    }

    [Fact]
    public async Task ASheetJoinedAcrossAGapIsNakedAtItsPerimeterAndLooseAtItsSeam() {
        double gap = 4d * ModelGrid.Model.Absolute;
        using Brep left = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(3, 0, 0), new Point3d(3, 2, 0), new Point3d(0, 2, 0), ModelGrid.Model.Absolute);
        using Brep right = Brep.CreateFromCornerPoints(
            new Point3d(3 + gap, 0, 0), new Point3d(7, 0, 0), new Point3d(7, 2, 0), new Point3d(3 + gap, 2, 0), ModelGrid.Model.Absolute);
        using Brep sheet = Assert.Single(Brep.JoinBreps([left, right], 2d * gap));
        ILookup<bool, int> edges = sheet.Edges.ToLookup(edge => Math.Abs(edge.PointAt(edge.Domain.Mid).X - 3) <= 2d * gap, static edge => edge.EdgeIndex);
        Assert.Collection((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, sheet))).Defects,
            naked => {
                Assert.Equal((DefectKind.NakedEdges, 6), (naked.Kind, naked.Count));
                Assert.Equal(edges[false].Order(), naked.At.Select(static at => at.Index).Order());
            },
            loose => {
                Assert.Equal(DefectKind.LooseEdges, loose.Kind);
                Assert.Equal(new ComponentIndex(ComponentIndexType.BrepEdge, Assert.Single(edges[true])), Assert.Single(loose.At));
            });
    }

    [Fact]
    public async Task ALidLyingOffItsBoxIsDiagnosedWithTheWidthOfTheGap() {
        using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
        int top = Assert.Single(box.Faces, static face => face.GetBoundingBox(accurate: true).Min.Z is 4d).FaceIndex;
        using Brep open = box.DuplicateSubBrep(Enumerable.Range(0, box.Faces.Count).Where(face => face != top));
        using Brep lid = box.Faces[top].DuplicateFace(duplicateMeshes: false);
        Assert.True(lid.Translate(0.25 * Vector3d.ZAxis));
        open.Append(lid);
        Defect<Brep> naked = Assert.Single((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open))).Defects, static defect => defect.Kind == DefectKind.NakedEdges);
        Assert.Equal(8, naked.Count);
        Assert.Equal(0.25, naked.Gap.IfNone(0d), ModelGrid.Model.Absolute / 10d);
    }

    [Theory]
    [InlineData(1)]
    [InlineData(4)]
    public async Task AnOpenBoxWithAFinAndTurnedFacesIsRepairedToASolidFacingOut(int turned) {
        using Mesh box = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        box.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: true);
        MeshFace lid = box.Faces[0];
        MeshFace far = Assert.Single(box.Faces, face => !Seq(face.A, face.B, face.C, face.D).Exists(corner => corner == lid.A || corner == lid.B || corner == lid.C || corner == lid.D));
        Assert.Equal(1, box.Faces.DeleteFaces([0]));
        Range(0, turned).Iter(index => box.Faces.SetFace(index, box.Faces[index].Flip()));
        box.Faces.AddFace(far.A, far.B, box.Vertices.Add(new Point3d(9, 9, 9)));
        Diagnosis<Mesh> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, box));
        using Mesh repaired = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, box));
        Assert.True(repaired.IsClosed);
        Assert.Equal(1, repaired.SolidOrientation());
        Assert.Equal(24d, Math.Abs(repaired.Volume()), 52d * ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task UnusedVerticesAreNamedAndRemovedWithoutTheOnesTheFacesUse() {
        using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 4, 3, 2), 1, 1, 1);
        mesh.TextureCoordinates.Clear();
        mesh.VertexColors.Clear();
        Point3d[] used = [.. mesh.Vertices.ToPoint3dArray()];
        Seq(new Point3d(9, 9, 9), new Point3d(-5, 0, 0)).Iter(point => {
            mesh.Vertices.Add(point);
            mesh.Normals.Add(Vector3d.ZAxis);
        });
        Diagnosis<Mesh> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, mesh));
        Defect<Mesh> stray = Assert.Single(found.Defects);
        using Mesh repaired = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, mesh));
        Assert.Equal(DefectKind.UnusedVertices, stray.Kind);
        Assert.Equal([used.Length, used.Length + 1], stray.At.Select(static at => at.Index).Order());
        Assert.Equal(used.Order(), repaired.Vertices.ToPoint3dArray().Order());
        Assert.Equal((6, used.Length + 2), (repaired.Faces.Count, mesh.Vertices.Count));
    }
}
