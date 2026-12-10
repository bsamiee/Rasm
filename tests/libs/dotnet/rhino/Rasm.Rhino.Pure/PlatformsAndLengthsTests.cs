using System.Reflection;
using System.Reflection.Emit;
using System.Runtime.Loader;
using Rasm.Rhino.Document.Units;
using Rasm.Testing;
using Rhino.UI;
using Xunit;

namespace Rasm.Rhino.Pure.Tests;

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
            if (thrown is ReflectionTypeLoadException loadFailure) {
                string details = string.Join(Environment.NewLine, loadFailure.LoaderExceptions.OfType<Exception>().Select(static ex => ex.Message));
                Assert.Fail($"LoaderExceptions for {platform}:{Environment.NewLine}{details}");
            }
            Assert.Null(thrown);
        } finally {
            isolated.Unload();
        }
    }

    // --- [TOLERANCES_BOUNDARIES]

    [Theory]
    [InlineData(double.Epsilon, double.Epsilon, double.Epsilon)]
    [InlineData(0.01, 0.5, Math.PI)]
    [InlineData(1e-6, 0.999999, 1e-9)]
    public void TolerancesAcceptsValuesStrictlyInsideValidDomain(double absolute, double relative, double angle) {
        Tolerances valid = Tolerances.Validated(absolute, relative, angle).ThrowIfFail();
        Assert.Equal(absolute, valid.Absolute);
        Assert.Equal(relative, valid.Relative);
        Assert.Equal(angle, valid.Angle);
    }

    [Theory]
    [InlineData(0d, 0.01, 0.01)]
    [InlineData(-1e-9, 0.01, 0.01)]
    [InlineData(double.NaN, 0.01, 0.01)]
    [InlineData(double.PositiveInfinity, 0.01, 0.01)]
    [InlineData(0.01, 0d, 0.01)]
    [InlineData(0.01, 1d, 0.01)]
    [InlineData(0.01, double.NaN, 0.01)]
    [InlineData(0.01, 0.01, 0d)]
    [InlineData(0.01, 0.01, double.NaN)]
    [InlineData(0.01, 0.01, double.PositiveInfinity)]
    public void TolerancesRejectsBoundaryAndNonFiniteValues(double absolute, double relative, double angle) =>
        _ = Expect.FailedReason(Tolerances.Validated(absolute, relative, angle), RhinoReason.OutOfRange);

    [Fact]
    public void TolerancesRejectsNegativeZeroAndBitIncrementBeyondPiAndAcceptsBitDecrementBelowOne() {
        _ = Expect.FailedReason(Tolerances.Validated(-0d, 0.01, 0.01), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Tolerances.Validated(0.01, 0.01, double.BitIncrement(Math.PI)), RhinoReason.OutOfRange);
        Assert.True(Tolerances.Validated(0.01, double.BitDecrement(1d), Math.PI).IsSucc);
    }

    // --- [RESOLUTION_AND_UNITS]

    [Theory]
    [InlineData(-1)]
    [InlineData(9)]
    public void UnitsAndTolerancesRejectsPrecisionOutsideZeroThroughEight(int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        _ = Expect.FailedReason(UnitsAndTolerances.Validated(default, valid, DistanceDisplayMode.Decimal, precision), RhinoReason.OutOfRange);
    }

    [Theory]
    [InlineData(0)]
    [InlineData(4)]
    [InlineData(8)]
    public void UnitsAndTolerancesAcceptsPrecisionZeroThroughEight(int precision) {
        Tolerances valid = Tolerances.Validated(0.01, 0.01, 0.01).ThrowIfFail();
        UnitsAndTolerances accepted = UnitsAndTolerances.Validated(default, valid, DistanceDisplayMode.Decimal, precision).ThrowIfFail();
        Assert.Equal(precision, accepted.Precision);
        Assert.Equal(DistanceDisplayMode.Decimal, accepted.Display);
    }

    [Fact]
    public void ResolutionRejectsNonPositiveAndNonFiniteLengthsAndAcceptsPositiveLengths() {
        Assert.Equal(Length.FromMillimeters(0.5), Resolution.Validated(Length.FromMillimeters(0.5)).ThrowIfFail().Length);
        _ = Expect.FailedReason(Resolution.Validated(Length.Zero), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Resolution.Validated(Length.FromMillimeters(-0.1)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Resolution.Validated(Length.FromMillimeters(double.NaN)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Resolution.Validated(Length.FromMillimeters(double.PositiveInfinity)), RhinoReason.OutOfRange);
    }

    // --- [LOADER]

    private sealed class Without(string platform, string[] absent) : AssemblyLoadContext(platform, isCollectible: true) {
        protected override Assembly? Load(AssemblyName assemblyName) =>
            absent.Contains(assemblyName.Name, StringComparer.Ordinal) ? AssemblyBuilder.DefineDynamicAssembly(assemblyName, AssemblyBuilderAccess.RunAndCollect) : null;
    }
}
