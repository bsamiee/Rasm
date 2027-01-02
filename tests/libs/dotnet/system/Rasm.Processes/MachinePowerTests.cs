using Rasm.Testing;
using Xunit;

namespace Rasm.Processes.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MachinePowerTests {
    [Fact]
    public void AnOperatingSystemRefusalAndAChildExitWithTheSameStatusAreDistinctFailures() {
        ProcessReason.Exited exit = new("worker", 1);
        ProcessReason.Refused refusal = new(exit.Command, exit.Status);

        Assert.False(exit.Is(refusal));
        Assert.False(refusal.Is(exit));
        Assert.False(exit.Is(Error.New(exit.Status, "unrelated failure")));
        Assert.True(exit.Is(new ProcessReason.Exited(exit.Command, exit.Status)));
    }

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("line1\nline2")]
    [InlineData("bad\0reason")]
    public void PowerReasonRejectsBlankAndControlInputs(string invalid) {
        ProcessReason.Invalid rejection = PowerReason.From(invalid).RequireFailure().Single<ProcessReason.Invalid>();

        Assert.Equal(nameof(PowerReason), rejection.Parameter);
    }

    [Fact]
    public void PowerReasonEnforcesMaximumLengthAndTrimsValidInput() {
        string limit = new('a', 128);
        PowerReason accepted = PowerReason.From($"  {limit}  ").ThrowIfFail();
        Assert.Equal(limit, accepted.To());

        ProcessReason.Invalid tooLong = PowerReason.From(new string('a', 129)).RequireFailure().Single<ProcessReason.Invalid>();
        Assert.Equal(nameof(PowerReason), tooLong.Parameter);
    }

    [Theory]
    [InlineData("   ", AwakeScope.System, nameof(PowerReason))]
    [InlineData("Rasm.Processes.Tests invalid scope", (AwakeScope)99, "scope")]
    public async Task AwakeRejectsInvalidInputWithoutRunningBody(string reason, AwakeScope scope, string parameter) {
        Atom<bool> ran = Atom(value: false);
        ProcessReason.Invalid rejection = (await MachinePower.Awake(reason, ran.SwapIO(static _ => true).Map(static _ => 1), scope).RequireFailureAsync())
            .Single<ProcessReason.Invalid>();

        Assert.Equal(parameter, rejection.Parameter);
        Assert.False(ran.Value);
    }

    [Fact]
    public async Task AwakePropagatesBodyFailure() {
        Error expected = Error.New(503, "render aborted");
        Error failure = await MachinePower.Awake("Rasm.Processes.Tests failure release", IO.fail<int>(expected)).RequireFailureAsync();

        Assert.True(failure.Is(expected));
    }

    [Fact]
    public async Task ShutDownRejectsNegativeDelayBeforeInvokingHost() {
        MachinePower power = new MachinePower.ShutDown(-new TelemetryOptions().ShutdownTimeout);
        ProcessReason.Invalid rejection = (await power.RunWith(TimeProvider.System).RequireFailureAsync()).Single<ProcessReason.Invalid>();

        Assert.Equal(nameof(MachinePower.ShutDown.Delay), rejection.Parameter);
    }
}
