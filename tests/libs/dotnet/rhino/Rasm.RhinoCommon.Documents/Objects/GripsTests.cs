using CsCheck;
using Rasm.RhinoCommon.Documents.Objects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] -----------------------------------------------------------------------

public sealed class GripsTests {
    [Fact]
    public Task AnUnknownGripCommitIsRefusedBeforeResolvingAnyOwners()
        => Gen.Int.Where(static value => !Enum.IsDefined((GripCommit)value)).SampleAsync(static async value => {
            GripCommit commit = (GripCommit)value;
            Fault<RhinoReason> fault = await Expect.FailReasonAsync(RhinoHost.Headless(doc =>
                Grips.Commit(doc, new ObjectTarget.Ids([Guid.NewGuid()]), commit)), RhinoReason.Unsupported);
            Assert.Equal(commit, Assert.IsType<GripCommit>(fault.Subject));
        });
}
