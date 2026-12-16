using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NativeTests {
    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void AnOptionalResultIsAbsentOnlyWhenEveryAttemptWasDeclined(bool bothDeclined) {
        RhinoReason second = bothDeclined ? RhinoReason.Declined : RhinoReason.Failed;
        Fin<int> result = Error.Many(Fault.Of(RhinoReason.Declined, 0), Fault.Of(second, 1));
        Fin<Option<int>> found = result.Found;
        if (bothDeclined)
            Assert.Equal(Option<int>.None, found.ThrowIfFail());
        else
            Assert.Equal(1, Assert.IsType<int>(Expect.FailedReason(found, second).Subject));
    }
}
