using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Events;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MainLoopTests {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OneMailboxTurnKeepsTheLatestValueForEachKey() {
        TaskCompletionSource<HashMap<int, int>> drained = new(TaskCreationOptions.RunContinuationsAsynchronously);
        HashMap<int, int> batch = await RhinoHost.RunAsync(RhinoHost.Bound(
            from post in MainLoop.Mailbox<int, int>(rows => IO.lift(() => drained.SetResult(rows)))
            from messages in post(1, 2) >> post(2, 3) >> post(1, 5)
            from result in Session.Waited(token => RhinoProcess.WaitForAsync(drained.Task, nameof(drained), TimeSpan.FromSeconds(10), token))
            select result));
        Assert.Equal(HashMap((1, 5), (2, 3)), batch);
    }
}
