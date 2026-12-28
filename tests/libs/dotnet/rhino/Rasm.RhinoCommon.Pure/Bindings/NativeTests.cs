using Rasm.RhinoCommon.Bindings;
using Rasm.Testing;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Bindings;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class NativeTests {
    [Fact]
    public void AnOptionalResultIsAbsentOnlyWhenEveryAttemptWasDeclined() {
        Fin<int> declined = Error.Many(Fault.Of(RhinoReason.Declined, 0), Fault.Of(RhinoReason.Declined, 1));
        Fin<int> failed = Error.Many(Fault.Of(RhinoReason.Declined, 0), Fault.Of(RhinoReason.Failed, 1));
        Assert.Equal(Option<int>.None, declined.Found.ThrowIfFail());
        Assert.Equal(1, Assert.IsType<int>(Expect.FailedReason(failed.Found, RhinoReason.Failed).Subject));
    }
}
