using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Commands;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HistoriesTests {
    private sealed class Construction : Command {
        public override string EnglishName => nameof(Construction);

        protected override Result RunCommand(RhinoDoc doc, RunMode mode) => throw new InvalidOperationException();
    }

    [Fact]
    public async Task AnInvalidSecondResultReleasesBothPairsAndPlacesNeither() {
        (Fin<Seq<Guid>> outcome, int placed, (bool First, bool Second, bool Attributes) released) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from first in use(static () => new Point(Point3d.Origin))
            from second in use(static () => new LineCurve(Point3d.Origin, Point3d.Origin))
            from attributes in use(static () => new ObjectAttributes())
            let definition = new HistoryDefinition<int>(1, HistoryKey.Int, _ => IO.pure(Seq(new GeometryPair(first, Some(attributes)), new GeometryPair(second, None))))
            from result in definition.Run(doc, new Construction(), 7).Try().Run().As()
            select (result, doc.Objects.Count, (first.Disposed, second.Disposed, attributes.Disposed))));

        Fault<RhinoReason> failure = Expect.FailedReason(outcome, RhinoReason.Invalid);
        Assert.Equal(Some(1), failure.Index);
        Assert.Equal(ObjectType.Curve, failure.Subject);
        Assert.Equal(0, placed);
        Assert.Equal((true, true, true), released);
    }

    [Fact]
    public async Task AFailureInsideAnInnerPauseLeavesHistoryPausedUntilTheOuterOneEnds() {
        (Fin<Unit> inner, bool during, bool after) = await RhinoHost.RunAsync((
            from initial in Scopes.Changed(static () => HistorySettings.UpdateEnabled, static value => HistorySettings.UpdateEnabled = value, value: true)
            from paused in Histories.PauseReplay(Histories.PauseReplay(IO.fail<Unit>(Errors.Closed)).Try().Run().As()
                .Map(static failed => (Inner: failed, During: HistorySettings.UpdateEnabled)))
            select (paused.Inner, paused.During, HistorySettings.UpdateEnabled)).Bracket().OnMainThread);

        Assert.Equal(Errors.Closed, inner.RequireFailure());
        Assert.Equal((false, true), (during, after));
    }
}
