using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class DocumentUnitsTests {

    // --- [DOCUMENT]

    [Fact]
    public Task CommittedUnitsAndTolerancesReadBackAsWritten()
        => s_settings.Select(s_spaces).SampleAsync(static async (written, space) =>
            Assert.Equal(written, await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                Commits.Commit(doc, nameof(DocumentUnits), written.Write(doc, space), new Redraw.Silent()) >> DocumentUnits.Read(doc, space)))));

    [Fact]
    public Task UndoOfAUnitsWriteRestoresThePriorSettings()
        => s_settings.Select(s_spaces).SampleAsync(static async (written, space) => {
            (DocumentUnits prior, DocumentUnits restored, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from before in DocumentUnits.Read(doc, space)
                from committed in Commits.Commit(doc, nameof(DocumentUnits), written.Write(doc, space), new Redraw.Silent())
                from undone in Products.Accepted(doc.Undo)
                from after in DocumentUnits.Read(doc, space)
                select (before, after, RhinoHost.Audit(doc))));
            Assert.Equal(prior, restored);
            Assert.True(audit.Valid, audit.Log);
        });

    [Fact]
    public Task AdjustingUnitsWithoutScalingLeavesAnExistingPointInPlace()
        => s_units.Select(s_units, ModelGrid.Point).SampleAsync(static async (origin, target, point) => {
            (LengthUnit units, Point3d placed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from held in DocumentUnits.Read(doc)
                from start in IO.lift(DocumentUnits.Validated(origin.Unit, held.Tolerances, held.Display, held.Precision))
                    .Bind(next => Commits.Commit(doc, nameof(DocumentUnits), next.Write(doc), new Redraw.Silent()))
                let id = doc.Objects.AddPoint(point)
                from adjusted in IO.lift(DocumentUnits.Validated(target.Unit, held.Tolerances, held.Display, held.Precision))
                    .Bind(next => Commits.Commit(doc, nameof(DocumentUnits), next.Write(doc, scale: false), new Redraw.Silent()))
                select (doc.ModelUnits, Assert.IsType<Rhino.DocObjects.PointObject>(doc.Objects.FindId(id)).PointGeometry.Location)));
            Assert.Equal(target.Unit, units);
            Assert.Equal(point, placed);
        });

    [Fact]
    public Task AdjustingUnitsWithScalingPreservesThePhysicalPointLocation()
        => s_units.Select(s_units, ModelGrid.Point).SampleAsync(static async (origin, target, point) => {
            (LengthUnit units, Point3d placed) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from held in DocumentUnits.Read(doc)
                from start in IO.lift(DocumentUnits.Validated(origin.Unit, held.Tolerances, held.Display, held.Precision))
                    .Bind(next => Commits.Commit(doc, nameof(DocumentUnits), next.Write(doc), new Redraw.Silent()))
                let id = doc.Objects.AddPoint(point)
                from adjusted in IO.lift(DocumentUnits.Validated(target.Unit, held.Tolerances, held.Display, held.Precision))
                    .Bind(next => Commits.Commit(doc, nameof(DocumentUnits), next.Write(doc, scale: true), new Redraw.Silent()))
                select (doc.ModelUnits, Assert.IsType<Rhino.DocObjects.PointObject>(doc.Objects.FindId(id)).PointGeometry.Location)));
            double scale = RhinoMath.UnitScale(origin.System, target.System);
            Point3d expected = new(point.X * scale, point.Y * scale, point.Z * scale);
            Assert.Equal(target.Unit, units);
            Assert.InRange(placed.DistanceTo(expected), 0d, ModelGrid.Model.Absolute);
        });

    // --- [RESOLUTION]

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, 0, 1d)]
    [InlineData(DistanceDisplayMode.Decimal, 3, 0.001d)]
    [InlineData(DistanceDisplayMode.Fractional, 0, 25.4d)]
    [InlineData(DistanceDisplayMode.Fractional, 3, 3.175d)]
    public void ResolutionIsOneDisplayedIncrement(DistanceDisplayMode display, int precision, double millimeters)
        => Assert.Equal(UnitsNet.Length.FromMillimeters((decimal)millimeters), Resolution.Of(display, precision, LengthUnit.Millimeters).Length);

    [Theory]
    [InlineData(DistanceDisplayMode.Decimal, 1d, 0)]
    [InlineData(DistanceDisplayMode.Decimal, 0.1d, 1)]
    [InlineData(DistanceDisplayMode.Decimal, 0.09d, 2)]
    [InlineData(DistanceDisplayMode.Fractional, 25.4d, 0)]
    [InlineData(DistanceDisplayMode.Fractional, 12.7d, 1)]
    [InlineData(DistanceDisplayMode.Fractional, 12d, 2)]
    [InlineData(DistanceDisplayMode.Fractional, 3.175d, 3)]
    public void PrecisionChoosesTheCoarsestIncrementNotGreaterThanResolution(DistanceDisplayMode display, double millimeters, int precision)
        => Assert.Equal(precision, Resolution.Validated(UnitsNet.Length.FromMillimeters((decimal)millimeters)).ThrowIfFail().Precision(display, LengthUnit.Millimeters));

    // --- [QUANTITIES]

    [Fact]
    public void LengthConvertsBetweenUnitsByRhinoUnitScale()
        => s_units.Select(s_units, Gen.Int[-1_000_000, 1_000_000]).Sample(static (origin, target, steps) => {
            double value = steps * ModelGrid.Model.Absolute;
            double converted = value * RhinoMath.UnitScale(origin.System, target.System);
            Assert.Equal(converted, Quantities.As(Quantities.From(value, origin.Unit), target.Unit), RhinoMath.SqrtEpsilon * Math.Max(1d, Math.Abs(converted)));
        });

    // --- [GENERATORS]

    private static readonly Gen<(UnitSystem System, LengthUnit Unit)> s_units =
        Gen.OneOf(UnitSystem.Millimeters, UnitSystem.Centimeters, UnitSystem.Meters, UnitSystem.Inches, UnitSystem.Feet).Select(static system => (system, LengthUnit.FromKnownUnitSystem(system)));

    private static readonly Gen<Space> s_spaces = Gen.OneOf(Space.Model, Space.Page);

    private static readonly Gen<DocumentUnits> s_settings =
        s_units.Select(Gen.Int[1, 1000], Gen.Int[1, 9999], Gen.Int[1, 1800], Gen.OneOf(DistanceDisplayMode.Decimal, DistanceDisplayMode.Fractional), Gen.Int[0, 8], static (units, absolute, relative, angle, display, precision) =>
            DocumentUnits.Validated(units.Unit, Tolerances.Validated(absolute * 1e-4, relative * 1e-4, angle * RhinoMath.DefaultAngleTolerance / 10d).ThrowIfFail(), display, precision).ThrowIfFail());

}
