using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.Loader;
using Rasm.RhinoCommon.Document.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests;

using UnitsNet;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PlatformsAndLengthsTests {

    // --- [PLATFORM_ISOLATION]

    [Theory]
    [InlineData("Windows", new[] { "Microsoft.macOS" })]
    [InlineData("macOS", new[] { "PresentationCore", "PresentationFramework", "WindowsBase" })]
    public void EveryTypeOfThePlugInAssemblyLoadsWhenOtherPlatformFrameworkIsAbsent(string platform, string[] absent) {
        Assembly plugIn = typeof(Session).Assembly;
        HashSet<string> referenced = toHashSet(toSeq(plugIn.GetReferencedAssemblies()).Choose(static name => Optional(name.Name)));
        Assert.All(absent, name => Assert.True(referenced.Contains(name)));

        Without isolated = new(platform, absent);
        try {
            Exception? thrown = Record.Exception(() => isolated.LoadFromAssemblyPath(plugIn.Location).GetTypes());
            Assert.True(thrown is null, thrown is ReflectionTypeLoadException loadFailure
                ? $"LoaderExceptions for {platform}:{Environment.NewLine}{string.Join(Environment.NewLine, loadFailure.LoaderExceptions.OfType<Exception>().Select(static ex => ex.Message))}"
                : thrown?.ToString());
        } finally {
            isolated.Unload();
        }
    }

    // --- [TOLERANCES_BOUNDARIES]

    public static TheoryData<double, double, double> AcceptedToleranceLimits => new() {
        { double.Epsilon, 0.01d, 0.1d },
        { double.MaxValue, 0.01d, 0.1d },
        { 0.01d, double.Epsilon, 0.1d },
        { 0.01d, Math.BitDecrement(1d), 0.1d },
        { 0.01d, 0.01d, double.Epsilon },
        { 0.01d, 0.01d, Math.BitDecrement(Math.PI) },
        { 0.01d, 0.01d, Math.PI },
    };

    [Theory]
    [MemberData(nameof(AcceptedToleranceLimits))]
    public void TolerancesAcceptDomainLimits(double absolute, double relative, double angle) {
        Tolerances valid = Tolerances.Validated(absolute, relative, angle).ThrowIfFail();
        Assert.Equal(absolute, valid.Absolute);
        Assert.Equal(relative, valid.Relative);
        Assert.Equal(angle, valid.Angle);
    }

    public static TheoryData<double, double, double> RejectedToleranceLimits => new() {
        { 0d, 0.01d, 0.1d },
        { -double.Epsilon, 0.01d, 0.1d },
        { double.NaN, 0.01d, 0.1d },
        { double.PositiveInfinity, 0.01d, 0.1d },
        { double.NegativeInfinity, 0.01d, 0.1d },
        { 0.01d, 0d, 0.1d },
        { 0.01d, -double.Epsilon, 0.1d },
        { 0.01d, 1d, 0.1d },
        { 0.01d, Math.BitIncrement(1d), 0.1d },
        { 0.01d, double.NaN, 0.1d },
        { 0.01d, double.PositiveInfinity, 0.1d },
        { 0.01d, double.NegativeInfinity, 0.1d },
        { 0.01d, 0.01d, 0d },
        { 0.01d, 0.01d, -double.Epsilon },
        { 0.01d, 0.01d, Math.BitIncrement(Math.PI) },
        { 0.01d, 0.01d, double.NaN },
        { 0.01d, 0.01d, double.PositiveInfinity },
        { 0.01d, 0.01d, double.NegativeInfinity },
    };

    [Theory]
    [MemberData(nameof(RejectedToleranceLimits))]
    public void TolerancesRejectOutOfDomainAndNonFiniteValues(double absolute, double relative, double angle)
        => _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);

    // --- [RESOLUTION_AND_UNITS]

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, -1)]
    [InlineData(DistanceDisplayMode.Fractional, 9)]
    [InlineData((DistanceDisplayMode)99, 4)]
    public void UnitsAndTolerancesRejectUnknownDisplayOrOutOfRangePrecision(DistanceDisplayMode display, int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(UnitsAndTolerances.Validated(default, valid, display, precision), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, 0)]
    [InlineData(DistanceDisplayMode.Fractional, 8)]
    public void UnitsAndTolerancesAcceptInclusivePrecisionLimits(DistanceDisplayMode display, int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        UnitsAndTolerances accepted = UnitsAndTolerances.Validated(default, valid, display, precision).ThrowIfFail();
        Assert.Equal(precision, accepted.Precision);
        Assert.Equal(display, accepted.Display);
    }

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.1d)]
    [InlineData(double.NaN)]
    [InlineData(double.PositiveInfinity)]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengths(double millimeters)
        => _ = Expect.FailedReason(Resolution.Validated(Length.FromMillimeters(millimeters)), RhinoReason.OutOfRange);

    // --- [LOADER]

    private sealed class Without(string platform, string[] absent) : AssemblyLoadContext(platform, isCollectible: true) {
        protected override Assembly? Load(AssemblyName assemblyName)
            => absent.Contains(assemblyName.Name, StringComparer.Ordinal) ? AssemblyBuilder.DefineDynamicAssembly(assemblyName, AssemblyBuilderAccess.RunAndCollect) : null;
    }
}
