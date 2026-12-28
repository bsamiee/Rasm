using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeoreferenceTests {
    [Theory]
    [InlineData(double.MaxValue)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NaN)]
    public async Task AnUnrepresentableElevationIsInvalidEvenAtTheAnchorLatitudeAndLongitude(double height) {
        EarthAnchor anchor = new(EarthLocation.From(30d, -97d, 0d).ThrowIfFail(), EarthCoordinateSystem.MeanSeaLevel, Plane.WorldXY);
        Georeference projection = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Kilometers, scale: false))
            from placed in anchor.Write(doc)
            from read in Georeference.Read(doc)
            select Assert.Single(read.ToSeq())));

        Fault<RhinoReason> fault = Expect.FailedReason(projection.ToEarth(new Point3d(0d, 0d, height)), RhinoReason.Invalid);
        Assert.Equal(height, Assert.IsType<Point3d>(fault.Subject).Z);
    }

    [Fact]
    public async Task AQuarterTurnCompassProjectsModelEastOntoLongitude() {
        const double MetersPerDegreeOfLongitudeAtThirtyNorth = 96_486d;
        Point3d origin = new(2000, 3000, 5000);
        EarthLocation location = EarthLocation.From(30d, -97d, 150d).ThrowIfFail();
        EarthAnchor anchor = new(location, EarthCoordinateSystem.MeanSeaLevel, new Plane(origin, Vector3d.YAxis, -Vector3d.XAxis));
        Georeference projection = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in when(doc.ModelUnits != LengthUnit.Millimeters, Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))).As()
            from placed in anchor.Write(doc)
            from read in Georeference.Read(doc)
            select Assert.Single(read.ToSeq())));

        EarthLocation east = projection.ToEarth(origin + Vector3d.YAxis * 1000d + Vector3d.ZAxis * 1000d).ThrowIfFail();
        Assert.Equal(1d, (east.Place.Longitude.Degrees.ToDouble() + 97d) * MetersPerDegreeOfLongitudeAtThirtyNorth, 0.01d);
        Assert.Equal(30d, east.Place.Latitude.Degrees.ToDouble(), RhinoMath.SqrtEpsilon);
        Assert.Equal(151d, east.Elevation.Meters.ToDouble(), RhinoMath.SqrtEpsilon);
    }
}
