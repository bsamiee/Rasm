using System.Reflection;
using System.Runtime.Loader;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

public sealed class PlatformsAndLengthsTests {

    [Fact]
    public void AllPlugInTypesLoadWhenTheMacFrameworkIsAbsent() {
        Assembly plugIn = typeof(PlugInDefinition).Assembly;
        Without isolated = new("Windows", ["Microsoft.macOS"]);
        try {
            Assembly loaded = isolated.LoadFromAssemblyPath(plugIn.Location);
            Assert.Contains(loaded.GetTypes(), static type => type.MetadataToken == typeof(PlugInDefinition).MetadataToken);
        } finally {
            isolated.Unload();
        }
    }

    public static TheoryData<double, double, double> RejectedToleranceLimits
        => [
        .. Seq(0d, -double.Epsilon, double.NaN, double.PositiveInfinity, double.NegativeInfinity)
            .Bind(static value => Seq((value, 0.01d, 0.1d), (0.01d, value, 0.1d), (0.01d, 0.01d, value))),
        (0.01d, 1d, 0.1d),
        (0.01d, Math.BitIncrement(1d), 0.1d),
        (0.01d, 0.01d, Math.BitIncrement(Math.PI)),
    ];

    [Theory]
    [MemberData(nameof(RejectedToleranceLimits))]
    public void TolerancesRejectOutOfDomainAndNonFiniteValues(double absolute, double relative, double angle)
        => _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, -1)]
    [InlineData(DistanceDisplayMode.Fractional, 9)]
    public void DocumentUnitsRejectOutOfRangePrecision(DistanceDisplayMode display, int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(DocumentUnits.Validated(default, valid, display, precision), RhinoReason.OutOfRange);
    }

    [Fact]
    public void DocumentUnitsRejectAnUnknownDisplayAsUnsupported() {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(DocumentUnits.Validated(default, valid, (DistanceDisplayMode)99, 4), RhinoReason.Unsupported);
    }

    [Theory]
    [InlineData(DistanceDisplayMode.FeetInches, 0, 1)]
    [InlineData(DistanceDisplayMode.Fractional, 8, 256)]
    public void FractionalPrecisionCountsHalvingsOfAnInch(DistanceDisplayMode display, int precision, int denominator) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        DocumentUnits units = DocumentUnits.Validated(default, valid, display, precision).ThrowIfFail();
        Assert.Equal(UnitsNet.Length.FromInches(1d / denominator), units.Resolution.Length);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => _ = Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);

    private sealed class Without(string platform, string[] absent) : AssemblyLoadContext(platform, isCollectible: true) {
        protected override Assembly? Load(AssemblyName assemblyName)
            => absent.Contains(assemblyName.Name, StringComparer.Ordinal) ? throw new FileLoadException(assemblyName.FullName) : null;
    }
}
