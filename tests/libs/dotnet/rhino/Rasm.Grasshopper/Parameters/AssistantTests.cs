using CsCheck;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.FileIO;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record Rail(Curve Path) : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Rail>(
        new(0xb83cc108, 0xdea9, 0x4b3c, 0x89, 0x91, 0x96, 0xe7, 0x2b, 0x55, 0x3e, 0x6f));
}

internal sealed record Elbow(LineCurve First, LineCurve Second) : IDefined<TypeDefinition>, IDisposable {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Elbow>(
        new(0xaa91705b, 0x52a7, 0x4990, 0xb4, 0x54, 0xc6, 0xc2, 0x21, 0x80, 0x30, 0xab)) {
        Parts = static pear => [new ModelPart(pear.Item.First), new ModelPart(pear.Item.Second)],
        Geometry = new GeometryRole<Elbow>(
            static (elbow, matrix) => elbow.Mapped(point => matrix * point),
            static (elbow, morph) => elbow.Mapped(morph.MorphPoint)) { Metrics = [Metric.Length] },
    };

    internal static Elbow Of(double width, double height)
        => new(new LineCurve(Point3d.Origin, new Point3d(width, 0, 0)), new LineCurve(new Point3d(width, 0, 0), new Point3d(width, height, 0)));

    private Elbow Mapped(Func<Point3d, Point3d> map)
        => new(new LineCurve(map(First.PointAtStart), map(First.PointAtEnd)), new LineCurve(map(Second.PointAtStart), map(Second.PointAtEnd)));

    public void Dispose() {
        First.Dispose();
        Second.Dispose();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AssistantTests {
    [Fact]
    public Task ACopyOfARecordOwnsItsGeometry()
        => RhinoHost.RunAsync((
            from path in use(static () => new LineCurve(Point3d.Origin, new Point3d(3, 0, 0)))
            from copy in use(() => TypeAssistantServer.Find<Rail>().Copy(new Rail(path)).Path)
            from moved in IO.lift(() => Assert.True(copy.Translate(0, 2, 0)))
            from observed in IO.lift(() => Assert.Equal((Point3d.Origin, new Point3d(0, 2, 0)), (path.PointAtStart, copy.PointAtStart)))
            select unit).Bracket());

    [Fact]
    public Task RotatedBoundsExcludeTheMissingCornerAndLengthIncludesBothLegs()
        => RhinoHost.RunAsync(IO.lift(static () => {
            ITypeAssistant<Elbow> assistant = TypeAssistantServer.Find<Elbow>();
            Transform turn = Transform.Rotation(double.Pi / 4, Vector3d.ZAxis, Point3d.Origin);
            ModelGrid.Size.Select(ModelGrid.Size).Sample((width, height) => {
                using Elbow elbow = Elbow.Of(width, height);
                using Elbow rotated = Assert.IsType<Elbow>(assistant.Transform(elbow, turn));
                Point3d min = new(double.Min(0, width - height) / double.Sqrt(2), 0, 0);
                Point3d max = new(width / double.Sqrt(2), (width + height) / double.Sqrt(2), 0);
                Assert.All([assistant.TransformBox(elbow, turn), assistant.BoundingBox(rotated)], box => {
                    RhinoHost.PointsClose(min, box.Min, ModelGrid.Model.Absolute);
                    RhinoHost.PointsClose(max, box.Max, ModelGrid.Model.Absolute);
                });
                Assert.True(assistant.Length(rotated, out double length));
                Assert.Equal(width + height, length, tolerance: ModelGrid.Model.Absolute);
                Assert.False(assistant.Area(rotated, out _));
            });
        }));

    [Fact]
    public Task TheShapesOfOneValueBakeAsNumberedPartsOfOneGroup()
        => RhinoHost.RunAsync((
            from file in use(static () => new File3dm())
            from elbow in use(static () => Elbow.Of(3, 4))
            from baked in new Bake("rail", Guid.NewGuid(), Garden.TreeFromList([elbow])).Into(file)
            from read in use(() => Assert.IsType<File3dm>(File3dm.FromByteArray(file.ToByteArray())))
            from observed in IO.lift(() => {
                Assert.True(elbow.First.IsValid && elbow.Second.IsValid);
                Assert.Equal(2, read.Objects.Count);
                Seq<(int Part, int Group, double Length)> parts = baked.Objects.Map(id => {
                    File3dmObject row = Assert.IsType<File3dmObject>(read.Objects.FindId(id));
                    Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(row, out BakeKey key));
                    return (key.PartIndex, Assert.Single(Assert.IsType<int[]>(row.Attributes.GetGroupList())), Assert.IsType<Curve>(row.Geometry, exactMatch: false).GetLength());
                }).Strict();
                Assert.Equal([(0, parts[0].Group, 3d), (1, parts[0].Group, 4d)], parts);
            })
            select unit).Bracket().OnMainThread);
}
