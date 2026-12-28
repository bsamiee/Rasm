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
            Diagnosis diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open));
            using GeometryBase copy = await RhinoHost.RunAsync(diagnosis.Repair.Run(ModelGrid.Model, open));
            Curve repaired = Assert.IsType<Curve>(copy, exactMatch: false);
            Assert.Equal(!beyond, diagnosis.Defects.Exists(static defect => defect.Kind == DefectKind.OpenCurve));
            Assert.Equal((!beyond, false), (repaired.IsClosed, open.IsClosed));
            Assert.Equal(2d * (width + depth), repaired.GetLength(), 2d * ModelGrid.Model.Absolute);
        }, iter: 16);

    [Fact]
    public async Task AnInvalidBrepReportsItsValidityLogAloneAndNoEdgeOrOrientationDefect() {
        using PlaneSurface sheet = new(Plane.WorldXY, new Interval(0, 6), new Interval(0, 4));
        using Brep broken = Assert.IsType<Brep>(sheet.ToBrep());
        _ = broken.Faces.Add(0);
        Assert.False(broken.IsValidWithLog(out string log));
        Diagnosis diagnosis = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, broken));
        Assert.Equal(Some(log), diagnosis.Log);
        Assert.Equal(DefectKind.Invalid, Assert.Single(diagnosis.Defects).Kind);
    }

    [Fact]
    public async Task OnlyThePerimeterEdgesOfAJoinedSheetAreNaked() {
        using Brep left = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(3, 0, 0), new Point3d(3, 2, 0), new Point3d(0, 2, 0), ModelGrid.Model.Absolute);
        using Brep right = Brep.CreateFromCornerPoints(new Point3d(3, 0, 0), new Point3d(7, 0, 0), new Point3d(7, 2, 0), new Point3d(3, 2, 0), ModelGrid.Model.Absolute);
        using Brep sheet = Assert.Single(Assert.IsType<Brep[]>(Brep.JoinBreps([left, right], ModelGrid.Model.Absolute)));
        Defect naked = Assert.Single((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, sheet))).Defects);
        int[] outer = [.. sheet.Edges.Where(static edge => Math.Abs(edge.PointAt(edge.Domain.Mid).X - 3) > ModelGrid.Model.Absolute).Select(static edge => edge.EdgeIndex)];
        Assert.Equal((DefectKind.NakedEdges, 6), (naked.Kind, naked.Count));
        Assert.Equal(outer.Order(), naked.At.Map(static at => at.Index).Order());
        Assert.All(naked.At, static at => Assert.Equal(ComponentIndexType.BrepEdge, at.ComponentIndexType));
    }

    [Fact]
    public Task OnlyACoherentlyWoundTetrahedronHasASolidOrientation()
        => Assert.AllAsync<(int Reversed, Seq<DefectKind> Expected)>([(0, []), (1, [DefectKind.RandomNormals]), (4, [DefectKind.InwardSolid])], static async row => {
            using Mesh tetrahedron = new();
            tetrahedron.Vertices.AddVertices([Point3d.Origin, new Point3d(2, 0, 0), new Point3d(0, 3, 0), new Point3d(0, 0, 5)]);
            MeshFace[] faces = [new(0, 2, 1), new(0, 1, 3), new(1, 2, 3), new(2, 0, 3)];
            tetrahedron.Faces.AddFaces(faces.Select((face, index) => index < row.Reversed ? new MeshFace(face.A, face.C, face.B) : face));
            Diagnosis found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, tetrahedron));
            Assert.Equal(row.Expected, found.Defects.Map(static defect => defect.Kind).Filter(static kind => kind == DefectKind.RandomNormals || kind == DefectKind.InwardSolid));
        });

    [Fact]
    public Task RemovingUnusedVerticesPreservesEveryVertexUsedByTheFaces()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Point.Array[1, 12]).SampleAsync(static async (x, y, z, strays) => {
            using Mesh mesh = Assert.IsType<Mesh>(Mesh.CreateFromBox(new BoundingBox(0, 0, 0, x, y, z), 1, 1, 1));
            mesh.TextureCoordinates.Clear();
            mesh.VertexColors.Clear();
            Point3d[] used = [.. mesh.Vertices.ToPoint3dArray()];
            toSeq(strays).Iter(stray => {
                mesh.Vertices.Add(stray);
                mesh.Normals.Add(Vector3d.ZAxis);
            });
            Diagnosis found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, mesh));
            Defect stray = Assert.Single(found.Defects);
            Assert.Equal(DefectKind.UnusedVertices, stray.Kind);
            Assert.Equal(Enumerable.Range(used.Length, strays.Length).Select(static index => new ComponentIndex(ComponentIndexType.MeshVertex, index)),
                stray.At.OrderBy(static at => at.Index));
            using GeometryBase copy = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, mesh));
            Mesh repaired = Assert.IsType<Mesh>(copy);
            Assert.Equal(used.Order(), repaired.Vertices.ToPoint3dArray().Order());
            Assert.Equal((6, used.Length + strays.Length), (repaired.Faces.Count, mesh.Vertices.Count));
        }, iter: 16);
}
