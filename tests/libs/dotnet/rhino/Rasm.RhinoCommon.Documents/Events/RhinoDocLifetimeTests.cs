using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class RhinoDocLifetimeTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ClosingADocumentEndsWhatFollowsItAndNothingThatFollowsAnother() {
        Atom<Seq<uint>> ended = Atom(Seq<uint>());
        (uint open, uint closed, Seq<uint> atClose, bool live) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(kept =>
            from scope in IO.env
            from held in Following(kept)
            from closing in RhinoHost.Headless(doc => Following(doc).Scoped(Some(scope)).Map(_ => doc.RuntimeSerialNumber))
            let first = ended.Value
            from released in held.Release
            select (kept.RuntimeSerialNumber, closing, first, RhinoDoc.Live(closing).IsSome))));

        Assert.False(live);
        Assert.Equal(Seq(closed), atClose);
        Assert.Equal(Seq(closed, open), ended.Value);

        IO<Owned<Unit>> Following(RhinoDoc doc) {
            uint serial = doc.RuntimeSerialNumber;
            return doc.Follow(Scopes.Released(() => ignore(ended.Swap(rows => rows.Add(serial)))));
        }
    }

    [Fact(Timeout = 30000)]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task WorkOnADocumentStopsWhenItClosesAndFailsNamingIt() {
        TaskCompletionSource entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        (uint closed, Fin<Unit> outcome) = await RhinoHost.RunAsync(RhinoHost.Bound(
            from started in RhinoHost.Headless(doc =>
                from work in IO.lift(() => Session.StartAsync(doc.WhileOpen(IO.liftAsync(async environment => {
                    entered.SetResult();
                    await Task.Delay(Timeout.InfiniteTimeSpan, environment.Token);
                    return unit;
                }))))
                from running in Session.Waited(token => entered.Task.WaitAsync(token).ToUnit())
                select (Serial: doc.RuntimeSerialNumber, Work: work))
            from result in Session.Waited(started.Work.WaitAsync)
            select (started.Serial, result)));

        Assert.Equal(closed, Assert.IsType<uint>(Expect.FailedReason(outcome, RhinoReason.Unfinished).Subject));
    }

    [Fact(Timeout = 30000)]
    public async Task ACallerWhoCancelsWorkOnAnOpenDocumentIsNotToldThatItClosed() {
        Fin<Unit> outcome = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from work in Scopes.Owned(unitIO)
            from cancelled in IO.lift(() => work.Scope.Source.Cancel())
            from result in doc.WhileOpen(IO.liftAsync(static environment => Task.Delay(Timeout.InfiniteTimeSpan, environment.Token).ToUnit()))
                .Scoped(Some(work.Scope)).Try().Run().As()
            select result));
        Assert.True(outcome.RequireFailure().Is(Errors.Cancelled));
    }
}
