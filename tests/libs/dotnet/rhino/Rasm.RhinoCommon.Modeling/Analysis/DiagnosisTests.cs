using CsCheck;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests.Analysis;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DiagnosisTests {
    [Fact]
    public Task OnlyAGapWithinModelToleranceIsDiagnosedAsAnOpenCurve()
        => ModelGrid.Size.Select(ModelGrid.Size, Gen.Int[1, 999], Gen.Bool).SampleAsync(static async (width, depth, deviation, beyond) => {
            double gap = ModelGrid.Model.Absolute * (1d + (beyond ? deviation : -deviation) / 1000d);
            using PolylineCurve open = new([
                Point3d.Origin, new(width, 0, 0), new(width, depth, 0), new(0, depth, 0), new(0, 0, gap),
            ]);

            Diagnosis<Curve> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open));

            Assert.Equal(!beyond, diagnosis.Defects.Exists(static defect => defect.Kind == DefectKind.OpenCurve));
        }, iter: 16);

    [Fact]
    public Task ClosureRepairClosesAGapWithinToleranceAndLeavesTheOriginalOpen()
        => ModelGrid.Size.Select(ModelGrid.Size, Gen.Int[1, 999]).SampleAsync(static async (width, depth, deviation) => {
            using PolylineCurve open = new([
                Point3d.Origin, new(width, 0, 0), new(width, depth, 0), new(0, depth, 0), new(0, 0, ModelGrid.Model.Absolute * (1d - deviation / 1000d)),
            ]);
            Diagnosis<Curve> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open));
            using Curve closed = await RhinoHost.RunAsync(diagnosis.Repair.Single(ModelGrid.Model, open));
            Assert.True(closed.IsClosed);
            Assert.False(open.IsClosed);
            Assert.Equal(2d * (width + depth), closed.GetLength(), 2d * ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AnInvalidBrepReportsItsValidityLogAloneAndNoEdgeOrOrientationDefect() {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 6), new Interval(0, 4));
        using Brep broken = sheet.ToBrep();
        Assert.NotNull(broken);
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValidTopology(out _));
        Assert.False(broken.IsValidWithLog(out string log));
        Diagnosis<Brep> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, broken));
        Assert.Equal(Some(log), diagnosis.Log);
        Assert.Equal(DefectKind.Invalid, Assert.Single(diagnosis.Defects).Kind);
    }

    [Fact]
    public async Task OnlyThePerimeterEdgesOfAJoinedSheetAreNaked() {
        using Brep left = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(3, 0, 0), new Point3d(3, 2, 0), new Point3d(0, 2, 0), ModelGrid.Model.Absolute);
        using Brep right = Brep.CreateFromCornerPoints(new Point3d(3, 0, 0), new Point3d(7, 0, 0), new Point3d(7, 2, 0), new Point3d(3, 2, 0), ModelGrid.Model.Absolute);
        using Brep sheet = Assert.Single(Assert.IsType<Brep[]>(Brep.JoinBreps([left, right], ModelGrid.Model.Absolute)));
        Defect<Brep> naked = Assert.Single((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, sheet))).Defects);
        int[] outer = [.. sheet.Edges.Where(static edge => Math.Abs(edge.PointAt(edge.Domain.Mid).X - 3) > ModelGrid.Model.Absolute).Select(static edge => edge.EdgeIndex)];
        Assert.Equal((DefectKind.NakedEdges, 6), (naked.Kind, naked.Count));
        Assert.Equal(outer.Order(), naked.At.Map(static at => at.Index).Order());
        Assert.All(naked.At, static at => Assert.Equal(ComponentIndexType.BrepEdge, at.ComponentIndexType));
    }

    [Fact]
    public Task ALidLyingOffItsBoxIsDiagnosedWithTheWidthOfTheGap()
        => Gen.Int[5, 500].SampleAsync(static async width => {
            double gap = width * ModelGrid.Model.Absolute;
            using Brep box = new BoundingBox(0, 0, 0, 8, 6, 4).ToBrep();
            Assert.NotNull(box);
            int top = Assert.Single(box.Faces, static face => face.GetBoundingBox(accurate: true).Min.Z is 4d).FaceIndex;
            using Brep open = box.DuplicateSubBrep(Enumerable.Range(0, box.Faces.Count).Where(face => face != top));
            using Brep lid = box.Faces[top].DuplicateFace(duplicateMeshes: false);
            Assert.True(lid.Translate(gap * Vector3d.ZAxis));
            open.Append(lid);
            Defect<Brep> naked = Assert.Single((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open))).Defects, static defect => defect.Kind == DefectKind.NakedEdges);
            Assert.Equal(8, naked.Count);
            Assert.Equal(gap, naked.Gap.IfNone(0d), ModelGrid.Model.Absolute / 10d);
        }, iter: 8);

    [Fact]
    public async Task ASeamJoinedAcrossAGapIsLooseUnderATighterTolerance() {
        double gap = 4d * ModelGrid.Model.Absolute;
        using Brep left = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(3, 0, 0), new Point3d(3, 2, 0), new Point3d(0, 2, 0), ModelGrid.Model.Absolute);
        using Brep right = Brep.CreateFromCornerPoints(
            new Point3d(3 + gap, 0, 0), new Point3d(7, 0, 0), new Point3d(7, 2, 0), new Point3d(3 + gap, 2, 0), ModelGrid.Model.Absolute);
        using Brep sheet = Assert.Single(Assert.IsType<Brep[]>(Brep.JoinBreps([left, right], 2d * gap)));
        BrepEdge seam = Assert.Single(sheet.Edges, static edge => edge.Valence is EdgeAdjacency.Interior);
        Diagnosis<Brep> diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, sheet));
        Defect<Brep> loose = Assert.Single(diagnosis.Defects, static defect => defect.Kind == DefectKind.LooseEdges);
        Assert.Equal(seam.EdgeIndex, Assert.Single(loose.At).Index);
    }

    [Fact]
    public Task RemovingUnusedVerticesPreservesEveryVertexUsedByTheFaces()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Point.Array[1, 12]).SampleAsync(static async (x, y, z, strays) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, x, y, z), 1, 1, 1);
            Assert.NotNull(mesh);
            mesh.TextureCoordinates.Clear();
            mesh.VertexColors.Clear();
            Point3d[] used = [.. mesh.Vertices.ToPoint3dArray()];
            toSeq(strays).Iter(stray => {
                mesh.Vertices.Add(stray);
                mesh.Normals.Add(Vector3d.ZAxis);
            });
            Diagnosis<Mesh> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, mesh));
            Defect<Mesh> stray = Assert.Single(found.Defects);
            Assert.Equal(DefectKind.UnusedVertices, stray.Kind);
            Assert.Equal(Enumerable.Range(used.Length, strays.Length).Select(static index => new ComponentIndex(ComponentIndexType.MeshVertex, index)),
                stray.At.OrderBy(static at => at.Index));
            using Shapes<Mesh> made = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, mesh));
            Mesh repaired = Assert.Single(made.Values);
            Assert.Equal(used.Order(), repaired.Vertices.ToPoint3dArray().Order());
            Assert.Equal(used.Length + strays.Length, mesh.Vertices.Count);
            Assert.Equal(6, repaired.Faces.Count);
        }, iter: 16);
}
