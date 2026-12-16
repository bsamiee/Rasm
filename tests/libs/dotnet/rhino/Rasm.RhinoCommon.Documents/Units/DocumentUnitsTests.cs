using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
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
                    from prepared in when(doc.ModelUnits != start, Products.Accepted(() => doc.AdjustLengthUnits(true, start, scale: false))).As()
                    let id = doc.Objects.AddPoint(point)
                    from committed in Commits.Commit(doc, "Change model units", settings.Write(doc, scale: scale), new Redraw.Silent())
                    let position = Assert.IsType<Point>(doc.Objects.FindId(id).Geometry).Location
                    let units = doc.ModelUnits
                    from undone in Products.Accepted(doc.Undo)
                    select (position, units, Assert.IsType<Point>(doc.Objects.FindId(id).Geometry).Location, doc.ModelUnits)));

                double factor = scale ? RhinoMath.UnitScale(origin, target) : 1d;
                Assert.Equal((end, start), (system, previous));
                RhinoHost.PointsClose(new Point3d(point.X * factor, point.Y * factor, point.Z * factor), changed, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(point, restored, ModelGrid.Model.Absolute);
            });

    [Fact]
    public async Task UndoingAPageEditRestoresPageTolerancesWithoutChangingModelPrecision() {
        await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from model in IO.lift(() => (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision))
            let page = (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision)
            let tolerances = Tolerances.Validated(0.125, 0.025, Math.PI / 90).ThrowIfFail()
            let precision = page.PageDistanceDisplayPrecision == 5 ? 4 : 5
            let settings = DocumentUnits.Validated(LengthUnit.Inches, tolerances, DistanceDisplayMode.Fractional, precision).ThrowIfFail()
            from committed in Commits.Commit(doc, "Change paper units", settings.Write(doc, Space.Page), new Redraw.Silent())
            from changed in IO.lift(() => {
                Assert.Equal((LengthUnit.Inches, tolerances.Absolute, tolerances.Relative, tolerances.Angle, DistanceDisplayMode.Fractional, precision),
                    (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision));
                Assert.Equal(model,
                    (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision));
            })
            from undone in Products.Accepted(doc.Undo)
            from restored in IO.lift(() => Assert.Equal(page,
                (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision)))
            select unit));
    }

    [Fact]
    public async Task AQuarterTurnAnchorProjectsEastToLongitudeAndScalesVerticalMillimetersToMeters() {
        Point3d origin = new(2000, 3000, 5000);
        EarthLocation location = new(GeoCoordinate.From(30, -97).ThrowIfFail(), UnitsNet.Length.FromMeters(150));
        EarthAnchor anchor = new(location, EarthCoordinateSystem.MeanSeaLevel, EarthAnchor.Toward(UnitsNet.Angle.FromDegrees(90), origin));
        Georeference projection = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in when(doc.ModelUnits != LengthUnit.Millimeters, Products.Accepted(() => doc.AdjustLengthUnits(true, LengthUnit.Millimeters, scale: false))).As()
            from committed in Commits.Commit(doc, nameof(EarthAnchor), anchor.Write(doc), new Redraw.Silent())
            from read in Georeference.Read(doc)
            select Assert.Single(read.ToSeq())));

        EarthLocation east = projection.ToEarth(origin + Vector3d.YAxis * 1000).ThrowIfFail();
        Assert.True(east.Place.Longitude.Degrees.ToDouble() > -97);
        Assert.Equal(30d, east.Place.Latitude.Degrees.ToDouble(), RhinoMath.SqrtEpsilon);
        RhinoHost.PointsClose(origin + Vector3d.ZAxis * 1000, projection.ToModel(location with { Elevation = UnitsNet.Length.FromMeters(151) }), ModelGrid.Model.Absolute);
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
