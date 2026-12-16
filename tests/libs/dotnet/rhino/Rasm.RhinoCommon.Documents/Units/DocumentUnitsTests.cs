using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

public sealed class DocumentUnitsTests {
    [Fact]
    public Task ChangingModelUnitsOnlyRescalesGeometryOnRequestAndUndoRestoresBoth()
        => Gen.OneOf(UnitSystem.Millimeters, UnitSystem.Meters, UnitSystem.Inches)
            .Select(Gen.OneOf(UnitSystem.Centimeters, UnitSystem.Feet), ModelGrid.Point, Gen.Bool)
            .SampleAsync(static async (origin, target, point, scale) => {
                LengthUnit start = LengthUnit.FromKnownUnitSystem(origin);
                LengthUnit end = LengthUnit.FromKnownUnitSystem(target);
                DocumentUnits settings = DocumentUnits.Validated(end, ModelGrid.Model, DistanceDisplayMode.Decimal, 3).ThrowIfFail();
                (Point3d changed, LengthUnit system, Point3d restored, LengthUnit previous) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                    from prepared in Products.Accepted(() => doc.AdjustLengthUnits(true, start, scale: false))
                    let id = doc.Objects.AddPoint(point)
                    from committed in Commits.Commit(doc, "Change model units", settings.Write(doc, scale: scale), new Redraw.Silent())
                    let position = Assert.IsType<Point>(doc.Objects.FindId(id).Geometry).Location
                    let units = doc.ModelUnits
                    from undone in Products.Accepted(doc.Undo)
                    select (position, units, Assert.IsType<Point>(doc.Objects.FindId(id).Geometry).Location, doc.ModelUnits)));

                double factor = scale ? RhinoMath.UnitScale(origin, target) : 1d;
                Assert.Equal((end, start), (system, previous));
                Assert.Equal(0d, changed.DistanceTo(new Point3d(point.X * factor, point.Y * factor, point.Z * factor)), ModelGrid.Model.Absolute);
                Assert.Equal(0d, restored.DistanceTo(point), ModelGrid.Model.Absolute);
            });

    [Fact]
    public async Task UndoingAPageEditRestoresPageTolerancesWithoutChangingModelPrecision() {
        (bool isolated, bool restored) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from settings in IO.lift(() => DocumentUnits.Validated(LengthUnit.Inches, ModelGrid.Model, DistanceDisplayMode.Fractional, 5))
            let model = (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelDistanceDisplayPrecision)
            let page = (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayPrecision)
            from committed in Commits.Commit(doc, "Change paper units", settings.Write(doc, Space.Page), new Redraw.Silent())
            let intact = model.Equals((doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelDistanceDisplayPrecision)) && doc.PageDistanceDisplayPrecision != page.PageDistanceDisplayPrecision
            from undone in Products.Accepted(doc.Undo)
            select (intact, page.Equals((doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayPrecision)))));
        Assert.True(isolated);
        Assert.True(restored);
    }

    [Fact]
    public void PrecisionChoosesTheCoarsestDisplayIncrementWithinTheRequestedResolution()
        => Gen.OneOf(DistanceDisplayMode.Fractional, DistanceDisplayMode.Decimal).Select(Gen.Int[1, 8], Gen.Int[0, 99])
            .Sample(static (display, digits, remainder) => {
                decimal increment = display == DistanceDisplayMode.Fractional ? 25.4m / (1 << digits) : 1m / (decimal)Math.Pow(10, digits);
                UnitsNet.Length requested = UnitsNet.Length.FromMillimeters(increment * (1m + remainder / 100m));
                Assert.Equal(digits, Resolution.Validated(requested).ThrowIfFail().Precision(display, LengthUnit.Millimeters));
            });
}
