using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Types.Shapes;
using Rasm.Geometry.Splines;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Sampling : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x33eac3e4, 0x7341, 0x4366, 0x95, 0x79, 0x1e, 0x9c, 0xfa, 0x49, 0x2d, 0x51),
        static (BezierVolume volume) => {
            Vector3D<double> point = volume.At(new(0.25, 0.5, 0.75));
            return (Sample: new Point3d(point.X, point.Y, point.Z), Doubled: BezierVolume.Validated(
                volume.UDegree, volume.VDegree, volume.WDegree, volume.Controls.Map(static control => control * 2d)).ThrowIfFail());
        });
}

internal sealed class ReverseRotation : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xf5857601, 0x1980, 0x48fe, 0xbb, 0x81, 0x95, 0x19, 0x65, 0x53, 0xb1, 0x37),
        static (Quaternion orientation) => orientation.Inverse);
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class HostValueTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task AnAsymmetricCageKeepsItsQuadraticAxisOnBothSidesOfTheComponent() {
        Cage cage = new(2, 3, 2, [
            [new(0, 0, 0), new(0, 0, 20)], [new(0, 0, 0), new(0, 0, 20)], [new(0, 12, 0), new(0, 12, 20)],
            [new(8, 0, 0), new(8, 0, 20)], [new(8, 0, 0), new(8, 0, 20)], [new(8, 12, 0), new(8, 12, 20)],
        ]);
        await RhinoHost.RunAsync((
            from graph in Definition.With<Sampling>(Garden.TreeFromList([cage]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Point3d sample = Assert.Single(Definition.Output<Point3d>(graph.Component).AllItems);
                RhinoHost.PointsClose(new Point3d(2, 3, 15), sample, ModelGrid.Model.Absolute);
                Cage enlarged = Assert.Single(Definition.Output<Cage>(graph.Component, 1).AllItems);
                Assert.Equal((2, 3, 2), (enlarged.UCount, enlarged.VCount, enlarged.WCount));
                RhinoHost.PointsClose(new Point3d(12, 1.5, 20), enlarged.PointAt(0.75, 0.25, 0.5), ModelGrid.Model.Absolute);
            })
            select unit).Bracket());
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AScaleCannotMasqueradeAsARotationOrDiscardTheAdjacentQuarterTurn()
        => RhinoHost.RunAsync((
            from graph in Definition.With<ReverseRotation>(Garden.TreeFromList([
                Transform.Scale(Point3d.Origin, 2), Transform.Rotation(Math.PI / 2, Vector3d.ZAxis, Point3d.Origin),
            ]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                (IDocumentObject Object, Message Message) problem = Assert.Single(solved.Messages, static row => row.Message.Level is MessageLevel.Error);
                Assert.Same(graph.Component, problem.Object);
                Assert.Contains(RhinoReason.Mismatched.Message, problem.Message.Text, StringComparison.Ordinal);
                Transform reverse = Assert.Single(Definition.Output<Transform>(graph.Component).NonNullItems);
                RhinoHost.PointsClose(new Point3d(0, -1, 0), reverse * new Point3d(1, 0, 0), ModelGrid.Model.Absolute);
            })
            select unit).Bracket());
}
