using CsCheck;
using Rasm.Rhino.Document;
using Rasm.Rhino.Document.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.Rhino.Tests.Document.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class LengthsTests {

    // --- [DOCUMENT]

    [Fact]
    public Task CommittedUnitsAndTolerancesReadBackAsWritten() =>
        s_settings.Select(s_spaces).SampleAsync(static async (written, space) =>
            Assert.Equal(written, await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                Commits.Commit(doc, nameof(UnitsAndTolerances), new RedrawPolicy.Silent(), written.Write(doc, space)) >> IO.lift(() => space.Read(doc))))));

    [Fact]
    public Task UndoOfAUnitsWriteRestoresThePriorSettings() =>
        s_settings.Select(s_spaces).SampleAsync(static async (written, space) => {
            (UnitsAndTolerances prior, UnitsAndTolerances restored, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from before in IO.lift(() => space.Read(doc))
                from committed in Commits.Commit(doc, nameof(UnitsAndTolerances), new RedrawPolicy.Silent(), written.Write(doc, space))
                from undone in Products.Accepted(doc.Undo)
                select (before, space.Read(doc), RhinoHost.Audit(doc))));
            Assert.Equal(prior, restored);
            Assert.True(audit.Valid, audit.Log);
        });

    [Fact]
    public Task AdjustingUnitsWithoutScalingLeavesAnExistingPointInPlace() =>
        s_units.Select(s_units, ModelGrid.Point).SampleAsync(static async (origin, target, point) => {
            (LengthUnit units, Point3d placed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from start in UnitsAndTolerances.Adjust(doc, Space.Model, origin.Unit, scale: false)
                let id = doc.Objects.AddPoint(point)
                from adjusted in UnitsAndTolerances.Adjust(doc, Space.Model, target.Unit, scale: false)
                select (doc.ModelUnits, ((Point)doc.Objects.FindId(id).Geometry).Location)));
            Assert.Equal(target.Unit, units);
            Assert.Equal(point, placed);
        });

    [Fact]
    public Task AdjustingUnitsWithScalingPreservesThePhysicalPointLocation() =>
        s_units.Select(s_units, ModelGrid.Point).SampleAsync(static async (origin, target, point) => {
            (LengthUnit units, Point3d placed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from start in UnitsAndTolerances.Adjust(doc, Space.Model, origin.Unit, scale: false)
                let id = doc.Objects.AddPoint(point)
                from adjusted in UnitsAndTolerances.Adjust(doc, Space.Model, target.Unit, scale: true)
                select (doc.ModelUnits, ((Point)doc.Objects.FindId(id).Geometry).Location)));
            double scale = RhinoMath.UnitScale(origin.System, target.System);
            Point3d expected = new(point.X * scale, point.Y * scale, point.Z * scale);
            Assert.Equal(target.Unit, units);
            Assert.InRange(placed.DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });

    // --- [LIMITS]

    public static TheoryData<double, double, double, bool> ToleranceLimits => new() {
        { 0d, 0.01d, 0.1d, false },
        { -0d, 0.01d, 0.1d, false },
        { -double.Epsilon, 0.01d, 0.1d, false },
        { double.Epsilon, 0.01d, 0.1d, true },
        { double.MaxValue, 0.01d, 0.1d, true },
        { double.NaN, 0.01d, 0.1d, false },
        { double.PositiveInfinity, 0.01d, 0.1d, false },
        { double.NegativeInfinity, 0.01d, 0.1d, false },
        { 0.01d, 0d, 0.1d, false },
        { 0.01d, -0d, 0.1d, false },
        { 0.01d, -double.Epsilon, 0.1d, false },
        { 0.01d, double.Epsilon, 0.1d, true },
        { 0.01d, Math.BitDecrement(1d), 0.1d, true },
        { 0.01d, 1d, 0.1d, false },
        { 0.01d, Math.BitIncrement(1d), 0.1d, false },
        { 0.01d, double.NaN, 0.1d, false },
        { 0.01d, double.PositiveInfinity, 0.1d, false },
        { 0.01d, double.NegativeInfinity, 0.1d, false },
        { 0.01d, 0.01d, 0d, false },
        { 0.01d, 0.01d, -0d, false },
        { 0.01d, 0.01d, -double.Epsilon, false },
        { 0.01d, 0.01d, double.Epsilon, true },
        { 0.01d, 0.01d, Math.BitDecrement(Math.PI), true },
        { 0.01d, 0.01d, Math.PI, true },
        { 0.01d, 0.01d, Math.BitIncrement(Math.PI), false },
        { 0.01d, 0.01d, double.NaN, false },
        { 0.01d, 0.01d, double.PositiveInfinity, false },
        { 0.01d, 0.01d, double.NegativeInfinity, false },
    };

    [Theory]
    [MemberData(nameof(ToleranceLimits))]
    public void ToleranceLimitsAreInclusiveOnlyWhereSpecified(double absolute, double relative, double angle, bool accepted) {
        Fin<Tolerances> result = Tolerances.Validated(absolute, relative, angle);
        Assert.Equal(
            accepted ? Right<Option<RhinoReason>, (double, double, double)>((absolute, relative, angle)) : Left<Option<RhinoReason>, (double, double, double)>(RhinoReason.OutOfRange),
            result.Match(
                Succ: static held => Right<Option<RhinoReason>, (double, double, double)>((held.Absolute, held.Relative, held.Angle)),
                Fail: _ => Left<Option<RhinoReason>, (double, double, double)>(Expect<Fault<RhinoReason>>.Failed(result).Reason)));
    }

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, -1, false)]
    [InlineData(DistanceDisplayMode.Decimal, 0, true)]
    [InlineData(DistanceDisplayMode.Fractional, 8, true)]
    [InlineData(DistanceDisplayMode.Fractional, 9, false)]
    [InlineData((DistanceDisplayMode)99, 4, false)]
    public void DisplayRequiresAKnownModeAndPrecisionFromZeroToEight(DistanceDisplayMode display, int precision, bool accepted) {
        Fin<UnitsAndTolerances> result = UnitsAndTolerances.Validated(LengthUnit.Millimeters, ModelGrid.Model, display, precision);
        Assert.Equal(
            accepted ? Right<Option<RhinoReason>, (DistanceDisplayMode, int)>((display, precision)) : Left<Option<RhinoReason>, (DistanceDisplayMode, int)>(RhinoReason.OutOfRange),
            result.Match(
                Succ: static held => Right<Option<RhinoReason>, (DistanceDisplayMode, int)>((held.Display, held.Precision)),
                Fail: _ => Left<Option<RhinoReason>, (DistanceDisplayMode, int)>(Expect<Fault<RhinoReason>>.Failed(result).Reason)));
    }

    // --- [RESOLUTION]

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, 0, 1d)]
    [InlineData(DistanceDisplayMode.Decimal, 3, 0.001d)]
    [InlineData(DistanceDisplayMode.Fractional, 0, 25.4d)]
    [InlineData(DistanceDisplayMode.Fractional, 3, 3.175d)]
    public void ResolutionIsOneDisplayedIncrement(DistanceDisplayMode display, int precision, double millimeters) =>
        Assert.Equal(Length.FromMillimeters((decimal)millimeters), Resolution.Of(display, precision, LengthUnit.Millimeters).Length);

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, 1d, 0)]
    [InlineData(DistanceDisplayMode.Decimal, 0.1d, 1)]
    [InlineData(DistanceDisplayMode.Decimal, 0.09d, 2)]
    [InlineData(DistanceDisplayMode.Decimal, 0.011d, 2)]
    [InlineData(DistanceDisplayMode.Fractional, 25.4d, 0)]
    [InlineData(DistanceDisplayMode.Fractional, 12.7d, 1)]
    [InlineData(DistanceDisplayMode.Fractional, 12d, 2)]
    [InlineData(DistanceDisplayMode.Fractional, 3.175d, 3)]
    public void PrecisionChoosesTheCoarsestIncrementNotGreaterThanResolution(DistanceDisplayMode display, double millimeters, int precision) =>
        Assert.Equal(precision, Resolution.Validated(Length.FromMillimeters((decimal)millimeters)).ThrowIfFail().Precision(display, LengthUnit.Millimeters));

    [Theory]
    [InlineData(0d)]
    [InlineData(-0.001d)]
    public void NonPositiveResolutionIsOutOfRange(double millimeters) =>
        Assert.Equal(RhinoReason.OutOfRange, Expect<Fault<RhinoReason>>.Failed(Resolution.Validated(Length.FromMillimeters((decimal)millimeters))).Reason);

    // --- [QUANTITIES]

    [Fact]
    public void LengthConvertsBetweenUnitsByRhinoUnitScale() =>
        s_units.Select(s_units, Gen.Int[-1_000_000, 1_000_000]).Sample(static (origin, target, steps) => {
            double value = steps * ModelGrid.Model.Absolute;
            double converted = value * RhinoMath.UnitScale(origin.System, target.System);
            Assert.Equal(converted, Quantities.As(Quantities.From(value, origin.Unit), target.Unit), RhinoMath.SqrtEpsilon * Math.Max(1d, Math.Abs(converted)));
        });

    // --- [GENERATORS]

    private static readonly Gen<(UnitSystem System, LengthUnit Unit)> s_units =
        Gen.OneOf(UnitSystem.Millimeters, UnitSystem.Centimeters, UnitSystem.Meters, UnitSystem.Inches, UnitSystem.Feet).Select(static system => (system, LengthUnit.FromKnownUnitSystem(system)));

    private static readonly Gen<Space> s_spaces = Gen.OneOf(Space.Model, Space.Page);

    private static readonly Gen<UnitsAndTolerances> s_settings =
        s_units.Select(Gen.Int[1, 1000], Gen.Int[1, 9999], Gen.Int[1, 1800], Gen.OneOf(DistanceDisplayMode.Decimal, DistanceDisplayMode.Fractional), Gen.Int[0, 8], static (units, absolute, relative, angle, display, precision) =>
            UnitsAndTolerances.Validated(units.Unit, Tolerances.Validated(absolute * 1e-4, relative * 1e-4, angle * RhinoMath.DefaultAngleTolerance / 10d).ThrowIfFail(), display, precision).ThrowIfFail());

}
