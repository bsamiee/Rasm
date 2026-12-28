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

public interface ICurvePair : IDisposable {
    public LineCurve First { get; }
    public LineCurve Second { get; }
}

internal sealed record Elbow(LineCurve First, LineCurve Second) : IDefined<TypeDefinition>, ICurvePair {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Elbow>(
        new(0xaa91705b, 0x52a7, 0x4990, 0xb4, 0x54, 0xc6, 0xc2, 0x21, 0x80, 0x30, 0xab)) {
        Parts = static pear => [new ModelPart(pear.Item.First), new ModelPart(pear.Item.Second)],
        Geometry = new GeometryRole<Elbow>(
            static (elbow, matrix) => elbow.Mapped(point => matrix * point),
            static (elbow, morph) => elbow.Mapped(morph.MorphPoint)) {
            Metrics = [Metric.Length],
        },
    };

    private Elbow Mapped(Func<Point3d, Point3d> map)
        => this with {
            First = new LineCurve(map(First.PointAtStart), map(First.PointAtEnd)),
            Second = new LineCurve(map(Second.PointAtStart), map(Second.PointAtEnd)),
        };

    public void Dispose() {
        First.Dispose();
        Second.Dispose();
    }
}

internal sealed class Brace(Line first, Line second) : IDefined<TypeDefinition>, ICurvePair {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Brace>(
        new(0xb83cc108, 0xdea9, 0x4b3c, 0x89, 0x91, 0x96, 0xe7, 0x2b, 0x55, 0x3e, 0x6f)) {
        Parts = static pear => [new ModelPart(pear.Item.First), new ModelPart(pear.Item.Second)],
        Geometry = new GeometryRole<Brace>(
            static (brace, matrix) => brace.Mapped(point => matrix * point),
            static (brace, morph) => brace.Mapped(morph.MorphPoint)),
    };

    public LineCurve First { get; } = new(first);

    public LineCurve Second { get; } = new(second);

    private Brace Mapped(Func<Point3d, Point3d> map) => new(new Line(map(First.PointAtStart), map(First.PointAtEnd)), new Line(map(Second.PointAtStart), map(Second.PointAtEnd)));

    public void Dispose() {
        First.Dispose();
        Second.Dispose();
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class AssistantTests {
    public static TheoryData<Func<Line, Line, ICurvePair>> CurvePairs
        => new() {
            static (first, second) => new Elbow(new LineCurve(first), new LineCurve(second)),
            static (first, second) => new Brace(first, second),
        };

    [Theory]
    [MemberData(nameof(CurvePairs), DisableDiscoveryEnumeration = true)]
    public Task MovingBothCurvesOfACopyLeavesEachOriginalEndpointInPlace(Func<Line, Line, ICurvePair> made)
        => RhinoHost.RunAsync((
            from original in use(() => made(new Line(Point3d.Origin, new Point3d(3, 0, 0)), new Line(new Point3d(3, 0, 0), new Point3d(3, 4, 0))))
            from copy in use(() => Assert.IsType<ICurvePair>(
                Assert.IsType<ITypeAssistant>(TypeAssistantServer.FindByType(original.GetType()), exactMatch: false).Copy(original), exactMatch: false))
            from moved in IO.lift(() => Assert.Equal((true, true), (copy.First.Translate(0, 2, 0), copy.Second.Translate(0, 0, 5))))
            from observed in IO.lift(() => Assert.Equal((Point3d.Origin, new Point3d(3, 4, 0), new Point3d(0, 2, 0), new Point3d(3, 4, 5)),
                (original.First.PointAtStart, original.Second.PointAtEnd, copy.First.PointAtStart, copy.Second.PointAtEnd)))
            select unit).Bracket());

    [Fact]
    public Task RotatedBoundsExcludeTheMissingCornerAndLengthIncludesBothLegs()
        => RhinoHost.RunAsync(IO.lift(static () => {
            ITypeAssistant<Elbow> assistant = Assert.IsType<ITypeAssistant<Elbow>>(TypeAssistantServer.Find<Elbow>(), exactMatch: false);
            Transform turn = Transform.Rotation(Math.PI / 4, Vector3d.ZAxis, Point3d.Origin);
            ModelGrid.Size.Select(ModelGrid.Size).Sample((width, height) => {
                Point3d bend = new(width, 0, 0);
                using Elbow elbow = new(new LineCurve(Point3d.Origin, bend), new LineCurve(bend, new Point3d(width, height, 0)));
                using Elbow rotated = Assert.IsType<Elbow>(assistant.Transform(elbow, turn));
                BoundingBox box = assistant.TransformBox(elbow, turn);
                Point3d min = new(Math.Min(0, width - height) / Math.Sqrt(2), 0, 0);
                Point3d max = new(width / Math.Sqrt(2), (width + height) / Math.Sqrt(2), 0);
                RhinoHost.PointsClose(min, box.Min, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(max, box.Max, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(min, assistant.BoundingBox(rotated).Min, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(max, assistant.BoundingBox(rotated).Max, ModelGrid.Model.Absolute);
                Assert.True(assistant.Length(rotated, out double length));
                Assert.Equal(width + height, length, tolerance: ModelGrid.Model.Absolute);
                Assert.False(assistant.Area(rotated, out _));
            });
        }));

    [Fact]
    public Task ReopeningAMultipartBakeKeepsDistinctPartKeysInOneGroupWithoutConsumingTheSourceCurves()
        => RhinoHost.RunAsync((
            from file in use(static () => new File3dm())
            let bend = new Point3d(3, 0, 0)
            from elbow in use(() => new Elbow(new LineCurve(Point3d.Origin, bend), new LineCurve(bend, new Point3d(3, 4, 0))))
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
                Assert.Equal([(0, 3d), (1, 4d)], parts.Map(static part => (part.Part, part.Length)));
                Assert.Single(parts.Map(static part => part.Group).Distinct());
            })
            select unit).Bracket().OnMainThread);
}
