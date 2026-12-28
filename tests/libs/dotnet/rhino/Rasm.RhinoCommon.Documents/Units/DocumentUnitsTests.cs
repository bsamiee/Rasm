using CsCheck;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.UI;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentUnitsTests {
    [Theory]
    [InlineData(true, false)]
    [InlineData(true, true)]
    [InlineData(false, false)]
    public async Task ScalingFromFeetToMetersRefusedHalfwayLeavesUnitsTolerancesAndObjectsAsTheyWere(bool recording, bool joined) {
        Error refusal = Error.New(nameof(ScalingFromFeetToMetersRefusedHalfwayLeavesUnitsTolerancesAndObjectsAsTheyWere));
        Point3d location = new(2d, 3d, 5d);
        DocumentUnits feet = DocumentUnits.Validated(LengthUnit.Feet, Tolerances.Validated(0.01d, 0.02d, double.Pi / 90d).ThrowIfFail(), DistanceDisplayMode.FeetInches, 4)
            .ThrowIfFail();
        DocumentUnits meters = feet.In(LengthUnit.Meters, display: DistanceDisplayMode.Decimal).ThrowIfFail();
        (Fin<Committed<Unit>> attempted, DocumentUnits units, Point3d kept, Point3d basepoint) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from measured in feet.Write(doc)
            from based in DocumentUnits.WriteBasepoint(doc, location)
            let id = doc.Objects.AddPoint(location)
            from record in IO.lift(() => {
                doc.UndoRecordingEnabled = recording;
                return joined ? doc.BeginUndoRecord("Survey") : 0u;
            })
            from attempted in Commits.Record(doc, "Survey in meters",
                meters.Write(doc, scale: true)
                    >> IO.lift(() => RhinoHost.PointsClose(new Point3d(0.6096d, 0.9144d, 1.524d),
                        Assert.IsType<Point>(doc.Objects.FindGeometry(id)).Location, meters.Tolerances.Absolute))
                    >> IO.fail<Unit>(refusal), new Redraw.Silent()).Try().Run().As()
            from ended in when(joined, Calls.Accepted(() => doc.EndUndoRecord(record))).As()
            from units in DocumentUnits.Read(doc)
            select (attempted, units, Assert.IsType<Point>(doc.Objects.FindGeometry(id)).Location, doc.ModelBasepoint)));

        Assert.Same(refusal, attempted.RequireFailure());
        Assert.Equal((feet, location), (units, kept));
        RhinoHost.PointsClose(location, basepoint, feet.Tolerances.Absolute);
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
                    from written in settings.Write(doc, scale: scale)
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
    public async Task UndoingAPageEditRestoresPageTolerancesWithoutChangingModelPrecision() {
        Tolerances tolerances = Tolerances.Validated(0.125, 0.025, Math.PI / 90).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from held in IO.lift(() => (Model: Model(doc), Page: Page(doc)))
            let precision = held.Page.Precision is 5 ? 4 : 5
            from written in DocumentUnits.Validated(LengthUnit.Inches, tolerances, DistanceDisplayMode.Fractional, precision).ThrowIfFail().Write(doc, Space.Page)
            from changed in IO.lift(() => {
                Assert.Equal((LengthUnit.Inches, tolerances.Absolute, tolerances.Relative, tolerances.Angle, DistanceDisplayMode.Fractional, precision), Page(doc));
                Assert.Equal(held.Model, Model(doc));
            })
            from undone in Calls.Accepted(doc.Undo)
            from restored in IO.lift(() => Assert.Equal(held.Page, Page(doc)))
            select unit));

        static (LengthUnit Unit, double Absolute, double Relative, double Angle, DistanceDisplayMode Display, int Precision) Model(RhinoDoc doc)
            => (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians, doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision);

        static (LengthUnit Unit, double Absolute, double Relative, double Angle, DistanceDisplayMode Display, int Precision) Page(RhinoDoc doc)
            => (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians, doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision);
    }

    [Fact]
    public void AFractionalLengthReadsInLowestTermsWithTheSymbolOfItsUnit()
        => Assert.Equal($"1 1/4 {LengthUnit.Inches.DisplaySymbol}",
            DocumentUnits.Validated(LengthUnit.Inches, ModelGrid.Model, DistanceDisplayMode.Fractional, 5).ThrowIfFail().Format(1.25d));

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
