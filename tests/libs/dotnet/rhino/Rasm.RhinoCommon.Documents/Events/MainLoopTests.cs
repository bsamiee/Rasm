using System.Reflection;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class MainLoopTests {
    [Fact]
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
    public async Task EachPostOfATurnRunsInTheSessionThatPostedItPastOneThatThrows() {
        Atom<Seq<Assembly>> ran = Atom(Seq<Assembly>());
        IO<Unit> post = MainLoop.Post(IO.lift(static () => Session.Assembly).Bind(owner => ran.SwapIO(held => held.Add(owner))).Map(unit));
        Assembly first = await RhinoHost.RunAsync(RhinoHost.Bound(
            from owner in IO.lift(static () => Session.Assembly)
            from posted in (MainLoop.Post(IO.lift(static Unit () => throw new InvalidOperationException())) >> post
                >> Session.Use(Guid.NewGuid(), typeof(Enumerable).Assembly, NullLogger.Instance, post >> MainLoop.Turn)).OnMainThread
            select owner));
        Assert.Equal(Seq(first, typeof(Enumerable).Assembly), ran.Value);
    }
}
