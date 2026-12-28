using Rasm.Testing;
using Xunit;

namespace Rasm.Processes.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MachinePowerTests {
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

    [Fact]
    public async Task AwakeRejectsBlankReasonWithoutRunningBody() {
        Atom<bool> ran = Atom(value: false);
        ProcessReason.Invalid rejection = (await MachinePower.Awake("   ", ran.SwapIO(static _ => true).Map(static _ => 1)).RequireFailureAsync())
            .Single<ProcessReason.Invalid>();

        Assert.Equal(nameof(PowerReason), rejection.Parameter);
        Assert.False(ran.Value);
    }

    [Fact]
    public async Task AwakeRejectsUndefinedScopeWithoutRunningBody() {
        Atom<bool> ran = Atom(value: false);
        ProcessReason.Invalid rejection = (await MachinePower.Awake("Rasm.Processes.Tests invalid scope", ran.SwapIO(static _ => true).Map(static _ => 1), (AwakeScope)99).RequireFailureAsync())
            .Single<ProcessReason.Invalid>();

        Assert.Equal("scope", rejection.Parameter);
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
