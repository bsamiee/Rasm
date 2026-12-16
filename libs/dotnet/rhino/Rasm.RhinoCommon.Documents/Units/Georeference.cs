using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using UnitsNet;

namespace Rasm.RhinoCommon.Documents.Units;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GeoCoordinate {
    private GeoCoordinate(Angle latitude, Angle longitude) => (Latitude, Longitude) = (latitude, longitude);

    public Angle Latitude { get; }

    public Angle Longitude { get; }

    [MethodShape]
    public static Fin<GeoCoordinate> Validated(Angle latitude, Angle longitude)
        => (Fault.Unless(Math.Abs(latitude.Degrees.ToDouble()) <= 90d, RhinoReason.OutOfRange, latitude),
         Fault.Unless(Math.Abs(longitude.Degrees.ToDouble()) <= 180d, RhinoReason.OutOfRange, longitude))
            .Apply((_, _) => new GeoCoordinate(latitude, longitude))
            .As();

    public static Fin<GeoCoordinate> From(double latitude, double longitude)
        => Validated(Angle.FromDegrees(Quantities.Exact(latitude)), Angle.FromDegrees(Quantities.Exact(longitude)));
}

public sealed record EarthLocation(GeoCoordinate Place, UnitsNet.Length Elevation);

public sealed record EarthAnchor(EarthLocation Location, EarthCoordinateSystem Datum, Plane Compass) {

    // --- [ANCHOR]

    public string Name { get; init; } = "";

    public string Description { get; init; } = "";

    public static Plane Toward(Angle north, Point3d modelPoint) {
        (double sin, double cos) = Math.SinCos(north.Radians.ToDouble());
        return new(modelPoint, new Vector3d(cos, sin, 0d), new Vector3d(-sin, cos, 0d));
    }

    // --- [DOCUMENT]

    public static IO<Option<EarthAnchor>> Read(RhinoDoc doc) => use(() => doc.EarthAnchorPoint).Bind(static anchor => IO.lift(anchor.Placed.Traverse(Of).As())).Bracket();

    public IO<Unit> Write(RhinoDoc doc)
        => from held in HostAnchor.Read(doc)
           from stated in Read(doc)
           let wanted = new HostAnchor(
               Location.Place.Latitude.Degrees.ToDouble(), Location.Place.Longitude.Degrees.ToDouble(), Location.Elevation.Meters.ToDouble(), Datum,
               Compass.Origin, Compass.XAxis, Compass.YAxis, Name, Description)
           from written in unless(stated == Some(this) || held == wanted,
               UndoRecords.Write(doc, nameof(RhinoDoc.EarthAnchorPoint), IO.pure(held), anchor => anchor.Write(doc), wanted)).As()
           select written;

    internal static Fin<EarthAnchor> Of(EarthAnchorPoint anchor)
        => GeoCoordinate.From(anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude).Map(place => new EarthAnchor(
            new EarthLocation(place, UnitsNet.Length.FromMeters(Quantities.Exact(anchor.EarthBasepointElevation))), anchor.EarthBasepointElevationCoordinateSystem, anchor.GetModelCompass()) {
            Name = anchor.Name, Description = anchor.Description,
        });
}

internal sealed record HostAnchor(
    double Latitude, double Longitude, double Elevation, EarthCoordinateSystem Datum, Point3d BasePoint, Vector3d East, Vector3d North, string Name, string Description) {
    public static IO<HostAnchor> Read(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint).Bind(static anchor => IO.lift(() => new HostAnchor(
            anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude, anchor.EarthBasepointElevation, anchor.EarthBasepointElevationCoordinateSystem,
            anchor.ModelBasePoint, anchor.ModelEast, anchor.ModelNorth, anchor.Name, anchor.Description))).Bracket();

    public IO<Unit> Write(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint).Bind(anchor => IO.lift(() => {
            (anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude) = (Latitude, Longitude);
            (anchor.EarthBasepointElevation, anchor.EarthBasepointElevationCoordinateSystem) = (Elevation, Datum);
            (anchor.ModelBasePoint, anchor.ModelEast, anchor.ModelNorth) = (BasePoint, East, North);
            (anchor.Name, anchor.Description) = (Name, Description);
            doc.EarthAnchorPoint = anchor;
        })).Bracket();
}

public sealed record Georeference {
    private Georeference(Transform modelToEarth, Transform earthToModel) => (ModelToEarth, EarthToModel) = (modelToEarth, earthToModel);

    public Transform ModelToEarth { get; }

    public Transform EarthToModel { get; }

    public static IO<Option<Georeference>> Read(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint).Bind(anchor => anchor.Placed.Traverse(placed => Of(placed, doc.ModelUnits)).As()).Bracket();

    private static IO<Georeference> Of(EarthAnchorPoint anchor, LengthUnit unit)
        => from elevation in IO.lift(() => anchor.EarthBasepointElevation)
           from projective in IO.lift(() => { anchor.EarthBasepointElevation = 0d; })
           from modelToEarth in IO.lift(() => Transform.Translation(0d, 0d, elevation) * anchor.GetModelToEarthTransform(unit))
           from earthToModel in Products.Accepted(() => (modelToEarth.TryGetInverse(out Transform inverse), inverse))
           select new Georeference(modelToEarth, earthToModel);

    public Fin<EarthLocation> ToEarth(Point3d point) {
        Point3d earth = ModelToEarth * point;
        return GeoCoordinate.From(earth.Y, earth.X).Map(place => new EarthLocation(place, UnitsNet.Length.FromMeters(Quantities.Exact(earth.Z))));
    }

    public Point3d ToModel(EarthLocation location)
        => EarthToModel * new Point3d(location.Place.Longitude.Degrees.ToDouble(), location.Place.Latitude.Degrees.ToDouble(), location.Elevation.Meters.ToDouble());
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EarthAnchors {
    extension(EarthAnchorPoint anchor) {
        public Option<EarthAnchorPoint> Placed => Conversions.Present(anchor.EarthLocationIsSet() && anchor.ModelLocationIsSet(), anchor);
    }
}
