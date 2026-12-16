using System.Reflection;
using System.Runtime.Loader;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlatformsAndLengthsTests {

    // --- [PLATFORM_ISOLATION]

    [Theory]
    [InlineData("Windows", new[] { "Microsoft.macOS" })]
    public void EveryTypeOfThePlugInAssemblyLoadsWhenOtherPlatformFrameworkIsAbsent(string platform, string[] absent) {
        Assembly plugIn = typeof(PlugInDefinition).Assembly;
        AssemblyName[] references = plugIn.GetReferencedAssemblies();
        Assert.All(absent, name => Assert.Contains(references, reference => string.Equals(reference.Name, name, StringComparison.Ordinal)));

        Without isolated = new(platform, absent);
        try {
            Type[] types = isolated.LoadFromAssemblyPath(plugIn.Location).GetTypes();
            Assert.Contains(types, static type => string.Equals(type.FullName, typeof(PlugInDefinition).FullName, StringComparison.Ordinal));
        } finally {
            isolated.Unload();
        }
    }

    // --- [TOLERANCES_BOUNDARIES]

    public static MatrixTheoryData<double, double, double> AcceptedToleranceLimits
        => new(
        [double.Epsilon, 0.01d, double.MaxValue],
        [double.Epsilon, 0.01d, Math.BitDecrement(1d)],
        [double.Epsilon, 0.1d, Math.BitDecrement(Math.PI), Math.PI]);

    [Theory]
    [MemberData(nameof(AcceptedToleranceLimits))]
    public void TolerancesAcceptDomainLimits(double absolute, double relative, double angle) {
        Tolerances valid = Tolerances.Validated(absolute, relative, angle).ThrowIfFail();
        Assert.Equal(absolute, valid.Absolute);
        Assert.Equal(relative, valid.Relative);
        Assert.Equal(angle, valid.Angle);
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

    // --- [RESOLUTION_AND_UNITS]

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
    [InlineData(DistanceDisplayMode.Decimal, 0)]
    [InlineData(DistanceDisplayMode.FeetInches, 4)]
    [InlineData(DistanceDisplayMode.Fractional, 8)]
    public void DocumentUnitsAcceptInclusivePrecisionLimits(DistanceDisplayMode display, int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        DocumentUnits accepted = DocumentUnits.Validated(default, valid, display, precision).ThrowIfFail();
        Assert.Equal(precision, accepted.Precision);
        Assert.Equal(display, accepted.Display);
    }

    [Fact]
    public void ResolutionPreservesPositiveLengths() {
        UnitsNet.Length length = UnitsNet.Length.FromMillimeters(0.125);
        Assert.Equal(length, Resolution.Validated(length).ThrowIfFail().Length);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.NegativeInfinity)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => _ = Expect.FailedReason(Resolution.Validated(UnitsNet.Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);

    // --- [LOADER]

    private sealed class Without(string platform, string[] absent) : AssemblyLoadContext(platform, isCollectible: true) {
        protected override Assembly? Load(AssemblyName assemblyName)
            => absent.Contains(assemblyName.Name, StringComparer.Ordinal) ? throw new FileLoadException(assemblyName.FullName) : null;
    }
}
