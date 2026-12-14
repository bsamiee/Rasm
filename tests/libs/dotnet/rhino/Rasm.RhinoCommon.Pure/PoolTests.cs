using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PoolTests {
    [Fact]
    public void DisplayPoolCommitsFilledRowsAndClearsAbandonedStorage() {
        Pool<double> values = new(default);
        Assert.Equal(0u, values.Add(4d));
        Assert.Throws<InvalidOperationException>(() => values.Add(2, static (sample, target) => {
            target[0] = sample;
            throw new InvalidOperationException();
        }, 7d));

        values.Reserve(2);
        values.Add(2, static (sample, target) => target[0] = sample, 3d);
        values.Add(Seq(4d, 5d), static sample => sample * 2d);
        Assert.Equal([4d, 0d, 0d, 3d, 0d, 8d, 10d], values.Rows);
    }
}
