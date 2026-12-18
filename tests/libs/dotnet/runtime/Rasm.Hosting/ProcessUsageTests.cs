using Xunit;

namespace Rasm.Hosting.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ProcessUsageTests {
    [Fact]
    public async Task TwoReadsOfUserTimeBracketTheRuntimesOwnReadingTakenBetweenThem() {
        IO<TimeSpan> user = ProcessUsage.Read().Map(static usage => usage.User.ToTimeSpan());

        TimeSpan before = await user.RunAsync(TestContext.Current.CancellationToken);
        TimeSpan stated = Environment.CpuUsage.UserTime;
        TimeSpan after = await user.RunAsync(TestContext.Current.CancellationToken);

        Assert.InRange(stated, before - TimeSpan.FromMicroseconds(1), after + TimeSpan.FromMicroseconds(1));
    }
}
