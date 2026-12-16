using System.Globalization;
using CsCheck;
using Rasm.RhinoCommon.Modeling.Analysis;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

public sealed class DiagnosisTests {
    [Fact]
    public Task RepairClosesOnlyTheSmallGapAndPreservesTheRectanglePerimeter()
        => ModelGrid.Size.Select(ModelGrid.Size, Gen.Int[1, 999]).SampleAsync(static async (width, depth, gap) => {
            using PolylineCurve open = new([
                new Point3d(0, 0, 0), new Point3d(width, 0, 0), new Point3d(width, depth, 0), new Point3d(0, depth, 0), new Point3d(0, 0, gap * ModelGrid.Model.Absolute / 1000d),
            ]);
            Diagnosis<Curve> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open));
            Assert.Equal([DefectKind.OpenCurve], found.Defects.Map(static defect => defect.Kind));
            using Shapes<Curve> repaired = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, open));
            Curve closed = Assert.Single(repaired.Values);
            Assert.Equal((false, true), (open.IsClosed, closed.IsClosed));
            Assert.Equal(2d * (width + depth), closed.GetLength(), 2d * ModelGrid.Model.Absolute);
        });

    [Fact]
    public Task PolylineOpenBeyondToleranceIsNotOfferedClosure()
        => ModelGrid.Size.Select(ModelGrid.Size, Gen.Int[1, 1000]).SampleAsync(static async (width, depth, excess) => {
            using PolylineCurve open = new([
                new Point3d(0, 0, 0),
                new Point3d(width, 0, 0),
                new Point3d(width, depth, 0),
                new Point3d(0, depth, 0),
                new Point3d(0, 0, ModelGrid.Model.Absolute * (1d + excess / 1000d)),
            ]);
            Assert.Empty((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, open))).Defects);
        });

    [Fact]
    public Task InwardBoxIsDiagnosedAndRepairedOutwardKeepingItsVolume()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Brep box = new Box(new BoundingBox(0, 0, 0, x, y, z)).ToBrep();
            box.Flip();
            Diagnosis<Brep> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, box));
            Assert.Equal([DefectKind.InwardSolid], found.Defects.Map(static defect => defect.Kind));
            using Shapes<Brep> made = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, box));
            Brep repaired = Assert.Single(made.Values);
            Assert.Equal((BrepSolidOrientation.Inward, BrepSolidOrientation.Outward), (box.SolidOrientation, repaired.SolidOrientation));
            Assert.Equal(x * y * z, repaired.GetVolume(), ModelGrid.Model.Absolute * (x * y + y * z + x * z) * 2d);
        });

    [Fact]
    public async Task JoinedSheetLocatesEachNakedEdgeAndNotTheSeamBetweenItsFaces() {
        using Brep left = Brep.CreateFromCornerPoints(new Point3d(0, 0, 0), new Point3d(3, 0, 0), new Point3d(3, 2, 0), new Point3d(0, 2, 0), ModelGrid.Model.Absolute);
        using Brep right = Brep.CreateFromCornerPoints(new Point3d(3, 0, 0), new Point3d(7, 0, 0), new Point3d(7, 2, 0), new Point3d(3, 2, 0), ModelGrid.Model.Absolute);
        using Brep sheet = Assert.Single(Brep.JoinBreps([left, right], ModelGrid.Model.Absolute));
        Defect<Brep> naked = Assert.Single((await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, sheet))).Defects);
        int[] outer = [.. sheet.Edges.Where(static edge => Math.Abs(edge.PointAt(edge.Domain.Mid).X - 3) > ModelGrid.Model.Absolute).Select(static edge => edge.EdgeIndex)];
        Assert.Equal((DefectKind.NakedEdges, 6), (naked.Kind, naked.Count));
        Assert.Equal(outer.Order(), naked.At.Map(static at => at.Index).Order());
        Assert.All(naked.At, static at => Assert.Equal(ComponentIndexType.BrepEdge, at.ComponentIndexType));
    }

    [Fact]
    public Task InwardMeshIsDiagnosedAndRepairedOutwardKeepingItsVolume()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size).SampleAsync(static async (x, y, z) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, x, y, z), 1, 1, 1);
            mesh.TextureCoordinates.Clear();
            mesh.VertexColors.Clear();
            mesh.Flip(vertexNormals: true, faceNormals: true, faceOrientation: true);
            Diagnosis<Mesh> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, mesh));
            Assert.Equal([DefectKind.InwardSolid], found.Defects.Map(static defect => defect.Kind));
            using Shapes<Mesh> made = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, mesh));
            Mesh repaired = Assert.Single(made.Values);
            Point3d center = new(x / 2, y / 2, z / 2);
            Assert.All(Enumerable.Range(0, repaired.Faces.Count), face => Assert.True(
                repaired.FaceNormals[face] * (repaired.Faces.GetFaceCenter(face) - center) > 0d,
                string.Create(CultureInfo.InvariantCulture, $"face {face} points inward")));
            Assert.Equal(x * y * z, repaired.Volume(), ModelGrid.Model.Absolute * (x * y + y * z + x * z) * 2d);
        });

    [Fact]
    public Task UnusedMeshVerticesAreCountedAndCulledByTheRepairWhichKeepsEveryFaceAndUsedVertex()
        => ModelGrid.Size.Select(ModelGrid.Size, ModelGrid.Size, ModelGrid.Point.Array[1, 12]).SampleAsync(static async (x, y, z, strays) => {
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, x, y, z), 1, 1, 1);
            mesh.TextureCoordinates.Clear();
            mesh.VertexColors.Clear();
            Point3d[] used = [.. mesh.Vertices.ToPoint3dArray()];
            toSeq(strays).Iter(stray => {
                mesh.Vertices.Add(stray);
                mesh.Normals.Add(Vector3d.ZAxis);
            });
            Diagnosis<Mesh> found = await RhinoHost.RunAsync(Diagnosis.Of(ModelGrid.Model, mesh));
            Defect<Mesh> stray = Assert.Single(found.Defects);
            Assert.Equal((DefectKind.UnusedVertices, strays.Length), (stray.Kind, stray.Count));
            Assert.Equal(Enumerable.Range(used.Length, strays.Length).Select(static index => new ComponentIndex(ComponentIndexType.MeshVertex, index)),
                stray.At.OrderBy(static at => at.Index));
            using Shapes<Mesh> made = await RhinoHost.RunAsync(found.Repair.Run(ModelGrid.Model, mesh));
            Mesh repaired = Assert.Single(made.Values);
            Assert.Equal(used.Order(), repaired.Vertices.ToPoint3dArray().Order());
            Assert.Equal(used.Length + strays.Length, mesh.Vertices.Count);
            Assert.Equal(6, repaired.Faces.Count);
            Assert.Equal(x * y * z, repaired.Volume(), ModelGrid.Model.Absolute * (x * y + y * z + x * z) * 2d);
        });
}
