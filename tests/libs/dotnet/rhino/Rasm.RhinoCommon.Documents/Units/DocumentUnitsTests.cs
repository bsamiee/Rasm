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

    // --- [DOCUMENT_EDITS]

    [Fact]
    public async Task ARefusedUnitChangeLeavesTheExistingGeometryAndUnitSystemIntact() {
        Point3d location = new(2000d, 3000d, 5000d);
        DocumentUnits settings = DocumentUnits.Validated(LengthUnit.Meters, ModelGrid.Model, DistanceDisplayMode.Decimal, 3).ThrowIfFail();
        (Fin<Unit> refused, LengthUnit units, Point3d kept) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from setup in when(doc.ModelUnits != LengthUnit.Millimeters, Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))).As()
            let id = doc.Objects.AddPoint(location)
            from disabled in IO.lift(() => { doc.UndoRecordingEnabled = false; })
            from attempted in settings.Write(doc, scale: true).Try().Run().As()
            select (attempted, doc.ModelUnits, Assert.IsType<Point>(doc.Objects.FindGeometry(id)).Location)));

        Assert.Equal(Some(RhinoReason.Declined), refused.RequireFailure().Single<Fault<RhinoReason>>().Reason);
        Assert.Equal((LengthUnit.Millimeters, location), (units, kept));
    }

    [Fact]
    public Task ChangingModelUnitsOnlyRescalesGeometryOnRequestAndUndoRestoresBoth()
        => Gen.OneOf((Unit: LengthUnit.Millimeters, Meters: 0.001d), (Unit: LengthUnit.Meters, Meters: 1d), (Unit: LengthUnit.Inches, Meters: 0.0254d))
            .Select(Gen.OneOf((Unit: LengthUnit.Centimeters, Meters: 0.01d), (Unit: LengthUnit.Feet, Meters: 0.3048d)), ModelGrid.Point, Gen.Bool)
            .SampleAsync(static async (origin, target, point, scale) => {
                LengthUnit start = origin.Unit;
                LengthUnit end = target.Unit;
                DocumentUnits settings = DocumentUnits.Validated(end, ModelGrid.Model, DistanceDisplayMode.Decimal, 3).ThrowIfFail();
                (Point3d changed, LengthUnit system, Point3d restored, LengthUnit previous) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                    from prepared in when(doc.ModelUnits != start, Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, start, scale: false))).As()
                    let id = doc.Objects.AddPoint(point)
                    from committed in Commits.Commit(doc, "Change model units", settings.Write(doc, scale: scale), new Redraw.Silent())
                    let position = Assert.IsType<Point>(doc.Objects.FindGeometry(id)).Location
                    let units = doc.ModelUnits
                    from undone in Calls.Accepted(doc.Undo)
                    select (position, units, Assert.IsType<Point>(doc.Objects.FindGeometry(id)).Location, doc.ModelUnits)));

                double factor = scale ? origin.Meters / target.Meters : 1d;
                Assert.Equal((end, start), (system, previous));
                RhinoHost.PointsClose(new Point3d(point.X * factor, point.Y * factor, point.Z * factor), changed, ModelGrid.Model.Absolute);
                RhinoHost.PointsClose(point, restored, ModelGrid.Model.Absolute);
            });

    [Fact]
    public async Task UndoingAPageEditRestoresPageTolerancesWithoutChangingModelPrecision()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from model in IO.lift(() => (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance,
                    doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision))
                let page = (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
                    doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision)
                let tolerances = Tolerances.Validated(0.125, 0.025, Math.PI / 90).ThrowIfFail()
                let precision = page.PageDistanceDisplayPrecision is 5 ? 4 : 5
                let settings = DocumentUnits.Validated(LengthUnit.Inches, tolerances, DistanceDisplayMode.Fractional, precision).ThrowIfFail()
                from committed in Commits.Commit(doc, "Change paper units", settings.Write(doc, Space.Page), new Redraw.Silent())
                from changed in IO.lift(() => {
                    Assert.Equal((LengthUnit.Inches, tolerances.Absolute, tolerances.Relative, tolerances.Angle, DistanceDisplayMode.Fractional, precision),
                        (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
                            doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision));
                    Assert.Equal($"1-1/4 {LengthUnit.Inches.DisplaySymbol}", settings.Format(1.25d));
                    Assert.Equal(model,
                        (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance,
                            doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision));
                })
                from undone in Calls.Accepted(doc.Undo)
                from restored in IO.lift(() => Assert.Equal(page,
                    (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance,
                        doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision)))
                select unit));

    // --- [DISPLAY_PRECISION]

    [Fact]
    public void PrecisionChoosesTheCoarsestDisplayIncrementWithinTheRequestedResolution()
        => Gen.OneOf(DistanceDisplayMode.Fractional, DistanceDisplayMode.Decimal, DistanceDisplayMode.FeetInches)
            .Select(Gen.OneOf((Length: LengthUnit.Millimeters, Meters: 0.001m), (Length: LengthUnit.Feet, Meters: 0.3048m), (Length: LengthUnit.Meters, Meters: 1m)),
                Gen.Int[0, 8], Gen.Int[1, 99])
            .Sample(static (display, unit, digits, remainder) => {
                decimal increment = display is DistanceDisplayMode.Decimal ? 1m / (decimal)Math.Pow(10, digits) : 1m / (1 << digits);
                decimal meters = increment * (display is DistanceDisplayMode.FeetInches ? 0.0254m : unit.Meters);
                DocumentUnits settings = DocumentUnits.Validated(unit.Length, ModelGrid.Model, display, digits).ThrowIfFail();
                UnitsNet.Length requested = UnitsNet.Length.FromMeters(meters * (1m + remainder / 100m));

                Assert.Equal(1d, settings.Resolution.Length.Meters.ToDouble() / (double)meters, precision: 12);
                Assert.Equal(digits, Resolution.Validated(requested).ThrowIfFail().Precision(display, unit.Length));
            });
}
