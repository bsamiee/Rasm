using Rasm.Testing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Media;
using Wacton.Unicolour.Datasets;
using Xunit;

namespace Rasm.UI.Tests.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PathEffectTests {

    [Fact]
    public void ValidatorsEnforceDashStampAndCornerContracts() {
        Expect.FailedReason(PathEffect.Dash.Validated([]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f, 2f, 1f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([0f, 0f]), UIReason.Range);
        Expect.FailedReason(PathEffect.Dash.Validated([4f, -2f]), UIReason.Range);

        PathEffect.Dash dash = PathEffect.Dash.Validated([4f, 2f]).ThrowIfFail() with { Drift = 1f };
        Assert.True(dash.Timed);
        Assert.True(new Stroke(new ColorValue.Fixed(Css.Black)) { Patterns = [[dash]] }.Timed);
        Assert.False(new Stroke(new ColorValue.Fixed(Css.Black)) { Patterns = [[dash with { Drift = 0f }]] }.Timed);

        Shape.Outlined dot = Shape.Outlined.Validated("M 0 0 L 2 0 L 2 2 L 0 2 Z").ThrowIfFail();
        Expect.FailedReason(Factor.Validated(0f).Map(advance => new PathEffect.Stamp(dot, advance)), UIReason.Range);
        Expect.FailedReason(Factor.Validated(0f).Map(static radius => new PathEffect.Corner(radius)), UIReason.Range);
        Assert.True(Factor.Validated(4f).Map(advance => new PathEffect.Stamp(dot, advance)).IsSucc);
        Assert.True(Factor.Validated(3f).Map(static radius => new PathEffect.Corner(radius)).IsSucc);
    }
}
