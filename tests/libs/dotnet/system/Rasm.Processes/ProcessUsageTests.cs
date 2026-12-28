using Rasm.Testing;
using Xunit;

namespace Rasm.Processes.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ProcessUsageTests {
    [Fact]
    public async Task TwoReadsOfUserTimeBracketTheRuntimesOwnReadingTakenBetweenThem() {
        IO<TimeSpan> user = ProcessUsage.Read().Map(static usage => usage.User.ToTimeSpan());

        TimeSpan before = await user.RunAsync(TestContext.Current.CancellationToken);
        TimeSpan stated = Environment.CpuUsage.UserTime;
        TimeSpan after = await user.RunAsync(TestContext.Current.CancellationToken);

        Assert.InRange(stated, before - TimeSpan.FromMicroseconds(1), after + TimeSpan.FromMicroseconds(1));
    }

    [Theory]
    [InlineData(0)]
    [InlineData(-1)]
    [InlineData(int.MinValue)]
    public async Task NonPositiveProcessIdentifiersAreRejectedAsInvalid(int invalidId) {
        ProcessReason.Invalid parsed = ProcessIdentifier.From(invalidId).RequireFailure().Single<ProcessReason.Invalid>();
        Assert.Equal(nameof(ProcessIdentifier), parsed.Parameter);

        ProcessReason.Invalid read = (await ProcessUsage.Read(Some(invalidId)).RequireFailureAsync()).Single<ProcessReason.Invalid>();
        Assert.Equal(nameof(ProcessIdentifier), read.Parameter);
    }

    [Fact]
    public async Task QueryingAMissingProcessReturnsMissingProcessFailure() {
        ProcessReason.MissingProcess missing = (await ProcessUsage.Read(Some(int.MaxValue)).RequireFailureAsync()).Single<ProcessReason.MissingProcess>();

        Assert.Equal(int.MaxValue, missing.ProcessId);
    }

    [Fact]
    public async Task MeasureCapturesConsistentUsageAndDeltaForCurrentProcess() {
        (int value, ProcessUsage before, ProcessUsage after, ProcessUsageDelta delta) = await ProcessUsage
            .Measure(IO.lift(static () => 42), Some(ProcessIdentifier.Current))
            .RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal(42, value);
        Assert.Equal(Environment.ProcessId, before.ProcessId);
        Assert.Equal(Environment.ProcessId, after.ProcessId);
        Assert.True(before.EffectiveBytes > 0);
        Assert.True(after.EffectiveBytes > 0);
        Assert.True(after.PeakBytes.IsSome);
        Assert.Equal(after.User + after.System, after.TotalCpu);
        Assert.Equal(delta.User + delta.System, delta.TotalCpu);
        Assert.True(delta.User.ToTimeSpan() >= TimeSpan.Zero);
        Assert.True(delta.System.ToTimeSpan() >= TimeSpan.Zero);
        Assert.Equal(after.ResidentBytes - before.ResidentBytes, delta.ResidentBytesDelta);
        Assert.Equal(after.EffectiveBytes - before.EffectiveBytes, delta.EffectiveBytesDelta);
    }

    [Fact]
    public async Task SinceRejectsSnapshotsFromDifferentProcesses() {
        ProcessUsage sample = await ProcessUsage.Read().RunAsync(TestContext.Current.CancellationToken);
        ProcessReason.Invalid mismatch = sample.Since(sample with { ProcessId = sample.ProcessId + 1 }).RequireFailure().Single<ProcessReason.Invalid>();

        Assert.Equal("baseline", mismatch.Parameter);
    }
}
