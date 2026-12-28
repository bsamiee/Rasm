using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Units;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GeoreferenceTests {
    [Fact]
    public async Task AQuarterTurnCompassProjectsModelEastOntoLongitudeAndRefusesAHeightWithoutEnd() {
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

        Point3d endless = new(0d, 0d, double.PositiveInfinity);
        Assert.Equal(endless, Assert.IsType<Point3d>(Expect.FailedReason(projection.ToEarth(endless), RhinoReason.Invalid).Subject));
    }
}
