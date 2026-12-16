using System.Globalization;
using Xunit;

namespace Rasm.Geometry.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ErrorsTests {
    [Theory]
    [InlineData(-1.5d, null)]
    [InlineData(-1.5d, 2.75d)]
    public void RejectedMeasurementsKeepTheirDecimalPointsInACommaDecimalCulture(double first, double? second) {
        CultureInfo previous = CultureInfo.CurrentCulture;
        try {
            CultureInfo.CurrentCulture = CultureInfo.GetCultureInfo("de-DE");
            (GeometryError Refusal, Seq<double> Measurements) diagnostic = second is double end
                ? (new GeometryError.Range<(double, double)>((first, end)), [first, end])
                : (new GeometryError.Range<double>(first), [first]);

            Assert.All(diagnostic.Measurements, measurement =>
                Assert.Contains(measurement.ToString(CultureInfo.InvariantCulture), diagnostic.Refusal.Message, StringComparison.Ordinal));
        } finally {
            CultureInfo.CurrentCulture = previous;
        }
    }
}
