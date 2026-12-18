using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GeoreferenceTests {
    [Theory]
    [InlineData(double.MaxValue)]
    [InlineData(double.PositiveInfinity)]
    [InlineData(double.NaN)]
    public async Task AnUnrepresentableElevationIsInvalidEvenAtTheAnchorLatitudeAndLongitude(double height) {
        Georeference projection = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from units in Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Kilometers, scale: false))
            from anchor in use(() => doc.EarthAnchorPoint)
            from placed in IO.lift(() => {
                anchor.EarthBasepointLatitude = 30d;
                anchor.EarthBasepointLongitude = -97d;
                anchor.EarthBasepointElevation = 0d;
                anchor.ModelBasePoint = Point3d.Origin;
                anchor.ModelEast = Vector3d.XAxis;
                anchor.ModelNorth = Vector3d.YAxis;
                doc.EarthAnchorPoint = anchor;
            })
            from read in Georeference.Read(doc)
            select Assert.Single(read.ToSeq())));

        Point3d point = new(0d, 0d, height);
        Fault<RhinoReason> fault = Expect.FailedReason(projection.ToEarth(point), RhinoReason.Invalid);
        Assert.Equal(height, Assert.IsType<Point3d>(fault.Subject).Z);
    }

    [Fact]
    public async Task AQuarterTurnCompassProjectsModelEastOntoLongitude() {
        Point3d origin = new(2000, 3000, 5000);
        EarthLocation location = new(GeoCoordinate.From(30d, -97d).ThrowIfFail(), UnitsNet.Length.FromMeters(150));
        EarthAnchor anchor = new(location, EarthCoordinateSystem.MeanSeaLevel, new Plane(origin, Vector3d.YAxis, -Vector3d.XAxis));
        Georeference projection = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from units in when(doc.ModelUnits != LengthUnit.Millimeters, Calls.Accepted(() => doc.AdjustLengthUnits(modelUnits: true, LengthUnit.Millimeters, scale: false))).As()
            from placed in Commits.Commit(doc, nameof(EarthAnchor), anchor.Write(doc), new Redraw.Silent())
            from read in Georeference.Read(doc)
            select Assert.Single(read.ToSeq())));

        EarthLocation east = projection.ToEarth(origin + Vector3d.YAxis * 1000d + Vector3d.ZAxis * 1000d).ThrowIfFail();
        Assert.True(east.Place.Longitude.Degrees > location.Place.Longitude.Degrees);
        Assert.Equal(30d, east.Place.Latitude.Degrees.ToDouble(), RhinoMath.SqrtEpsilon);
        Assert.Equal(151d, east.Elevation.Meters.ToDouble(), RhinoMath.SqrtEpsilon);
    }
}
