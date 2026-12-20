using System.Globalization;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeometryReasonTests {
    [Fact]
    public void ARefusedNestedMeasurementKeepsEveryDecimalPointInACommaDecimalCulture() {
        CultureInfo previous = CultureInfo.CurrentCulture;
        try {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("de-DE");

            Assert.Contains("((-1.5, 2.75), 0.125)", new GeometryReason.Range<((double, double), double)>(((-1.5d, 2.75d), 0.125d)).Message, StringComparison.Ordinal);
        } finally {
            CultureInfo.CurrentCulture = previous;
        }
    }
}
