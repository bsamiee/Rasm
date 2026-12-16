using CsCheck;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Clouds;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Planar;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Modeling.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ModelingPropertyTests {

    // --- [REFUSALS]

    [Fact]
    public async Task EveryFallibleOperationRefusesInputThatHasNoAnswer() {
        using Curve line = new LineCurve(Point3d.Origin, new Point3d(8d, 0d, 0d));
        using Brep sheet = Sheet(new Interval(0d, 8d), new Interval(0d, 6d));
        using Brep solid = new Box(new BoundingBox(0, 0, 0, 8, 6, 4)).ToBrep();
        using Mesh? created = Mesh.CreateFromBox(new BoundingBox(0, 0, 0, 8, 6, 4), 2, 2, 2);
        Mesh mesh = Assert.IsType<Mesh>(created);
        using SubD? converted = SubD.CreateFromMesh(mesh);
        SubD subd = Assert.IsType<SubD>(converted);
        using PointCloud cloud = new([Point3d.Origin, new Point3d(1d, 2d, 3d)]);
        using TextDot dot = new("a", Point3d.Origin);
        using PolyCurve straight = new();
        Assert.True(straight.Append(new Line(new Point3d(-5d, 0d, 0d), Point3d.Origin)) && straight.Append(new Arc(Point3d.Origin, Vector3d.XAxis, new Point3d(3d, 3d, 0d))));
        using Brep pieces = Sheet(new Interval(0d, 8d), new Interval(0d, 6d));
        using Brep neighbor = Sheet(new Interval(8d, 16d), new Interval(0d, 6d));
        pieces.Append(neighbor);
        Seq<(string Name, IO<Unit> Operation)> operations =
            (from subject in Seq<GeometryBase>(line, sheet.Faces[0], sheet.Surfaces[0], solid, mesh, subd, cloud)
             from limit in Seq(0d, -0d, -1d, double.NaN)
             select Operation($"{subject.ObjectType} within {limit}", new Closest.ToPoint(new Point3d(1d, 2d, 9d)) { Within = Some(limit) }.Run(subject)))
            + Seq(double.NaN, double.PositiveInfinity).Map(level => Operation($"level {level}",
                MeshField.Validated(mesh, MeshVertexSpace.Vertex, toSeq(mesh.Vertices.Select(static at => (double)at.Z))).ThrowIfFail().Levels(ModelGrid.Model, mesh, [level])))
            + Seq(Point3d.Unset, new Point3d(double.NaN, 0d, 0d)).Bind(lost => {
                Morph morph = new Morph.Function(_ => lost);
                return Seq(
                    Operation($"point moved to {lost}", morph.Points(ModelGrid.Model, [Point3d.Origin])),
                    Operation($"plane moved to {lost}", morph.Planes(ModelGrid.Model, [Plane.WorldXY])),
                    Operation($"curve moved to {lost}", new Deformed<Curve>(morph).Run(ModelGrid.Model, line)));
            })
            + Seq(
                Operation($"evolute of a straight span", new CurveEdit.Evolute().Run(ModelGrid.Model, straight)),
                Operation($"distance to a text dot", GeometryFields.Distance(dot, static _ => IO.pure(unit))),
                Operation($"cells of equal sites", new PlanarBoundary.Cells(new Interval(0d, 10d), new Interval(0d, 6d))
                    .Run(ModelGrid.Model, new PlanarSubject(Plane.WorldXY) { Points = [new(2, 3, 0), new(7, 1, 0), new(2, 3, 0)] })),
                Operation($"one joined pair of two", new BrepEdit.JoinEdges([
                    (EdgeAt(pieces, new Point3d(8d, 3d, 0d), skip: 0), EdgeAt(pieces, new Point3d(8d, 3d, 0d), skip: 1)),
                    (EdgeAt(pieces, new Point3d(0d, 3d, 0d), skip: 0), EdgeAt(pieces, new Point3d(16d, 3d, 0d), skip: 0)),
                ]).Run(ModelGrid.Model, pieces)));
        Seq<(string Name, Fin<Unit> Answer)> answers = await Products.Each(operations.Map(static operation =>
                IO.liftAsync(async _ => (operation.Name, Answer: await RhinoHost.RunSafeAsync(operation.Operation)))))
            .RunAsync(TestContext.Current.CancellationToken);
        Assert.Empty(answers.Filter(static answer => answer.Answer.IsSucc).Map(static answer => answer.Name));
    }

    // --- [PLACEMENTS]

    [Fact]
    public void DistanceIsZeroOnTheBoundaryAloneWhateverBoundsTheInterior()
        => s_placement.Select(Gen.OneOf(0d, 0.1, 0.5, 1d, 2d, 1000d), Gen.Bool).Sample(static (placement, multiple, inside) => {
            double offset = (inside ? -multiple : multiple) * ModelGrid.Model.Absolute;
            using Brep solid = new Box(placement, new Interval(-8, 8), new Interval(-6, 6), new Interval(-4, 4)).ToBrep();
            using Mesh mesh = Mesh.CreateFromBox(new BoundingBox(-8, -6, -4, 8, 6, 4), 1, 1, 1);
            using Curve outline = new Rectangle3d(placement, new Interval(-8, 8), new Interval(-6, 6)).ToNurbsCurve();
            Point3d local = new(8d + offset, 1d, 0d);
            double planar = Math.Max(Math.Abs(local.X) - 8d, Math.Abs(local.Y) - 6d);
            double spatial = Math.Max(planar, Math.Abs(local.Z) - 4d);
            double tolerance = Math.Max(RhinoMath.ZeroTolerance, 0.01 * Math.Abs(offset));
            Assert.Equal(spatial, Interior.Solid.Validated(solid).ThrowIfFail().Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y, local.Z)).ThrowIfFail(), tolerance);
            Assert.Equal(spatial, Interior.Closed.Validated(mesh).ThrowIfFail().Distance(ModelGrid.Model, local).ThrowIfFail(), tolerance);
            Assert.Equal(planar, Interior.Planar.Validated(outline, placement).ThrowIfFail()
                .Distance(ModelGrid.Model, placement.PointAt(local.X, local.Y)).ThrowIfFail(), tolerance);
        });

    [Fact]
    public Task EachUnionedRegionNamesExactlyTheOperandsItCovers()
        => s_placement.Select(Gen.Int[2, 4]).SampleAsync(static async (placement, count) => {
            Transform place = Transform.PlaneToPlane(Plane.WorldXY, placement);
            Seq<Interval> spans = toSeq(Enumerable.Range(0, 2 * count))
                .Map(static index => new Interval(index % 2 * 100 + index / 2 * 3, index % 2 * 100 + index / 2 * 3 + 4))
                .Strict();
            Seq<Brep> sheets = spans.Map(static span => Sheet(span, new Interval(0d, 5d))).Strict();
            Seq<Brep> boxes = spans.Map(static span => new Box(Plane.WorldXY, span, new Interval(0d, 5d), new Interval(0d, 2d)).ToBrep()).Strict();
            try {
                Assert.All(sheets + boxes, operand => Assert.True(operand.Transform(place)));
                using Shapes<Brep> flat = await RhinoHost.RunAsync(
                    new SolidBoolean(SetOperation.Union) { Planar = placement }.Run(ModelGrid.Model, new Operands<Brep>(sheets.Take(count), sheets.Skip(count))));
                using Shapes<Brep> solid = await RhinoHost.RunAsync(
                    new SolidBoolean(SetOperation.Union).Run(ModelGrid.Model, new Operands<Brep>(boxes.Take(count), boxes.Skip(count))));
                Assert.All(Seq(flat, solid), regions => Assert.Equal(
                    Seq(toSeq(Enumerable.Range(0, count)).Map(static step => 2 * step), toSeq(Enumerable.Range(0, count)).Map(static step => 2 * step + 1)),
                    toSeq(regions.Sources.Map(static owners => toSeq(owners.Order())).OrderBy(static owners => owners[0]))));
            } finally {
                (sheets + boxes).Iter(static operand => operand.Dispose());
            }
        }, iter: 10);

    [Fact]
    public Task NormalsOfAClosedScanPointOutwardUnderAnyPlacement()
        => s_placement.SampleAsync(static async placement => {
            const int Count = 600;
            Point3d[] scan = [.. Enumerable.Range(0, Count).Select(index => {
                double height = 1d - 2d * (index + 0.5) / Count;
                (double sin, double cos) = double.SinCos(index * Math.PI * (3d - Math.Sqrt(5d)));
                double radius = Math.Sqrt(1d - height * height);
                return placement.PointAt(9d * radius * cos, 7d * radius * sin, 6d * height);
            })];
            using PointCloud cloud = new();
            cloud.AddRange(scan);
            using PointCloud oriented = await RhinoHost.RunAsync(new CloudEdit.Normals(12).Run(ModelGrid.Model, cloud).Bind(static made => made.Only));
            Assert.All(oriented, item => Assert.True(item.Normal * (item.Location - placement.Origin) > 0d));
        }, iter: 10);

    // --- [GEOMETRY]

    private static readonly Gen<Plane> s_placement = ModelGrid.Offset.Select(ModelGrid.Turn, static (offset, turn) => {
        Plane plane = Plane.WorldXY;
        return plane.Rotate(turn.Angle, turn.Axis) && plane.Translate(offset) ? plane : Plane.WorldXY;
    });

    private static (string Name, IO<Unit> Operation) Operation<T>(FormattableString name, IO<T> operation) => (FormattableString.Invariant(name), operation.Map(static _ => unit));

    private static Brep Sheet(Interval x, Interval y) {
        using PlaneSurface surface = new(Plane.WorldXY, x, y);
        return surface.ToBrep();
    }

    private static int EdgeAt(Brep brep, Point3d middle, int skip)
        => brep.Edges.Where(edge => edge.PointAt(edge.Domain.Mid).DistanceTo(middle) <= ModelGrid.Model.Absolute).Skip(skip).First().EdgeIndex;
}
