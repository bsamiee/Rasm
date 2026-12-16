using Rasm.RhinoCommon.Documents.History;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Host;
using Rasm.Testing;
using Rhino;
using Rhino.Commands;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.History;

public sealed class HistoriesTests {
    [Fact]
    public async Task AnInvalidSecondHistoryResultReleasesBothPairsBeforeRecordingOrPlacingTheFirst() {
        var (outcome, remaining, released) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new Point(Point3d.Origin))
            from second in use(static () => new LineCurve(Point3d.Origin, Point3d.Origin))
            from attributes in use(static () => new ObjectAttributes())
            let definition = new HistoryDefinition<int>(1, HistoryKey.Int, _ => IO.pure(Seq(new GeometryPair(first, Some(attributes)), new GeometryPair(second, None))))
            from result in definition.Run(doc, new Construction(), 7).Try().Run().As()
            select (result, doc.Objects.GetObjectList(ObjectType.AnyObject).Select(static obj => obj.Id).ToArray(), first.Disposed && second.Disposed && attributes.Disposed)));

        var failure = Expect.FailedReason(outcome, RhinoReason.Invalid);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(ObjectType.Curve, failure.Subject);
        Assert.Empty(remaining);
        Assert.True(released);
    }

    private sealed class Construction : Command {
        public override string EnglishName => nameof(Construction);

        protected override Result RunCommand(RhinoDoc doc, RunMode mode) => throw new InvalidOperationException();
    }
}
