using System.Globalization;
using Rasm.Unicode;
using Xunit;

namespace Rasm.Typography.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VisualOrderTests {
    [Fact]
    public void ALineSeparatorEndsALineThatRunsFromRightToLeft()
        => Assert.Equal("\uFEE1\uFEFC\uFEB3\u2028\uFE8F\uFEEE\uFEA7", VisualOrder.Of("سلام\u2028خوب", CultureInfo.GetCultureInfo("fa-IR")));
}
