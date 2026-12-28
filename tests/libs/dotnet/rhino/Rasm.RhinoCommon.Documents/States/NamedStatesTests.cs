using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.States;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NamedStatesTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task CancellingDuringASecondNamedSaveRestoresTheFirstAndSkipsTheRemainingSaves() {
        (Fin<Unit> attempt, Seq<string> reached, string[] names, Guid original, Guid restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc => (
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from scope in use(() => EnvIO.New(token: source.Token))
            from original in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from replacement in IO.lift(() => doc.Objects.AddPoint(new Point3d(2d, 3d, 5d)))
            from seeded in Calls.Accepted(() => doc.NamedSelections.Save("Steel", [original]))
            from reached in atomIO(Seq<string>())
            from attempt in Commits.Write(doc, Seq("Steel", "Glass", "Timber").IterM(name =>
                from read in reached.SwapIO(names => names.Add(name))
                from canceled in when(name is "Glass", IO.lift(source.Cancel)).As()
                from saved in new SelectionState(name) { Members = SelectionSet.OfObjects([replacement]) }.Save(doc)
                select saved)).Scoped(Some(scope)).Try().Run().As()
            from selected in Calls.Accepted(() => doc.NamedSelections.Select("Steel") > 0)
            select (attempt, reached.Value, doc.NamedSelections.Names, original,
                Assert.Single(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: false)).Id)).Bracket()));

        Assert.True(attempt.RequireFailure().Is(Errors.Cancelled));
        Assert.Equal(Seq("Steel", "Glass"), reached);
        Assert.Equal("Steel", Assert.Single(names));
        Assert.Equal(original, restored);
    }
}
