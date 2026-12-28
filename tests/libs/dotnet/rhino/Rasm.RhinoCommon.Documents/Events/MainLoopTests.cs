using System.Reflection;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MainLoopTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task MailboxTurnsKeepTheLatestValuePerKeyAndForgetThePriorBatch() {
        Atom<Seq<HashMap<int, int>>> batches = Atom(Seq<HashMap<int, int>>());
        await RhinoHost.RunAsync(RhinoHost.Bound(
            from post in MainLoop.Mailbox<int, int>(rows => IO.lift(() => ignore(batches.Swap(prior => prior.Add(rows)))))
            from first in (post(1, 2) >> post(2, 3) >> post(1, 5) >> MainLoop.Turn).OnMainThread
            from second in (post(2, 7) >> post(3, 11) >> post(2, 13) >> MainLoop.Turn).OnMainThread
            select unit));

        Assert.Collection(batches.Value,
            static first => Assert.Equal(HashMap((1, 5), (2, 3)), first),
            static second => Assert.Equal(HashMap((2, 13), (3, 11)), second));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AThrowingPostLeavesTheRestOfItsIdleBatchToRun() {
        Point3d marker = new(2, 3, 5);
        Point3d placed = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            (MainLoop.Post(IO.lift(static Unit () => throw new InvalidOperationException()))
                >> MainLoop.Post(use(() => new Point(marker)).Bind(point => ObjectEdits.Add(doc, [new GeometryPair(point, None)])).Map(unit))
                >> MainLoop.Turn).OnMainThread
                .Bind(_ => IO.lift(() => Assert.IsType<PointObject>(Assert.Single(doc.Objects)).PointGeometry.Location).OnMainThread))));
        Assert.Equal(marker, placed);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task WorkPostedInOneTurnRunsInTheSessionThatPostedIt() {
        Atom<Seq<Assembly>> ran = Atom(Seq<Assembly>());
        IO<Unit> post = MainLoop.Post(IO.lift(static () => Session.Assembly).Bind(owner => ran.SwapIO(held => held.Add(owner))).Map(unit));
        Assembly first = await RhinoHost.RunAsync(RhinoHost.Bound(
            from owner in IO.lift(static () => Session.Assembly)
            from posted in (post
                >> Session.Use(Guid.NewGuid(), typeof(Enumerable).Assembly, NullLogger.Instance, post >> MainLoop.Turn)).OnMainThread
            select owner));
        Assert.Equal(Seq(first, typeof(Enumerable).Assembly), ran.Value);
    }
}
