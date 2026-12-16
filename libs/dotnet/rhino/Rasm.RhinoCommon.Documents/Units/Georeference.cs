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
        => (Fault.Unless(QuantityValue.Abs(latitude.Degrees) <= 90, RhinoReason.OutOfRange, latitude),
            Fault.Unless(QuantityValue.Abs(longitude.Degrees) <= 180, RhinoReason.OutOfRange, longitude))
            .Apply((_, _) => new GeoCoordinate(latitude, longitude))
            .As();

    public static Fin<GeoCoordinate> From(double latitude, double longitude)
        => Validated(Angle.FromDegrees(Quantities.Exact(latitude)), Angle.FromDegrees(Quantities.Exact(longitude)));
}

public sealed record EarthLocation(GeoCoordinate Place, UnitsNet.Length Elevation) {
    internal Point3d Point => new(Place.Longitude.Degrees.ToDouble(), Place.Latitude.Degrees.ToDouble(), Elevation.Meters.ToDouble());
}

public sealed record EarthAnchor(EarthLocation Location, EarthCoordinateSystem Datum, Plane Compass) {

    // --- [ANCHOR]

    public string Name { get; init; } = "";

    public string Description { get; init; } = "";

    public static Plane Toward(Angle north, Point3d modelPoint) {
        (double sin, double cos) = Math.SinCos(north.Radians.ToDouble());
        return new(modelPoint, new Vector3d(cos, sin, 0d), new Vector3d(-sin, cos, 0d));
    }

    // --- [DOCUMENT]

    public static IO<Option<EarthAnchor>> Read(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint).Bind(static anchor => IO.lift(anchor.Placed.Traverse(Of).As())).Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from anchor in use(() => doc.EarthAnchorPoint)
            let point = Location.Point
            from valid in IO.lift(Fault.Unless(Compass.IsValid && point.IsValid, RhinoReason.Invalid, this))
            from datum in IO.lift(Conversions.Known(Datum))
            let held = new HostAnchor(anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude, anchor.EarthBasepointElevation, anchor.EarthBasepointElevationCoordinateSystem,
                anchor.ModelBasePoint, anchor.ModelEast, anchor.ModelNorth, anchor.Name, anchor.Description)
            let wanted = new HostAnchor(point.Y, point.X, point.Z, datum, Compass.Origin, Compass.XAxis, Compass.YAxis, Name, Description)
            from written in unless(held == wanted || ((held with { East = Compass.XAxis, North = Compass.YAxis }) == wanted && anchor.GetModelCompass() == Compass),
                UndoRecords.Write(doc, nameof(RhinoDoc.EarthAnchorPoint), IO.pure(held), value => value.Write(doc), wanted)).As()
            select written).Bracket().OnMainThread;

    internal static Fin<EarthAnchor> Of(EarthAnchorPoint anchor)
        => GeoCoordinate.From(anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude).Map(place => new EarthAnchor(
            new EarthLocation(place, UnitsNet.Length.FromMeters(Quantities.Exact(anchor.EarthBasepointElevation))), anchor.EarthBasepointElevationCoordinateSystem, anchor.GetModelCompass()) {
            Name = anchor.Name, Description = anchor.Description,
        });
}

file sealed record HostAnchor(
    double Latitude, double Longitude, double Elevation, EarthCoordinateSystem Datum, Point3d BasePoint, Vector3d East, Vector3d North, string Name, string Description) {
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
        => use(() => doc.EarthAnchorPoint).Bind(anchor => IO.lift(() => anchor.Placed.Traverse(placed => Of(placed, doc)).As())).Bracket().OnMainThread;

    private static Fin<Georeference> Of(EarthAnchorPoint placed, RhinoDoc doc) {
        Transform projection = placed.GetModelToEarthTransform(doc.ModelUnits);
        Vector3d east = projection * placed.GetModelCompass().XAxis;
        Point3d origin = new(placed.EarthBasepointLongitude, placed.EarthBasepointLatitude, placed.EarthBasepointElevation);
        Transform axes = double.Abs(east.X) >= double.Abs(east.Y)
            ? projection
            : Transform.ChangeBasis(Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis, Vector3d.YAxis, Vector3d.XAxis, Vector3d.ZAxis) * projection;
        Transform forward = Transform.Translation(origin - axes * placed.ModelBasePoint) * axes;
        return forward.IsValid && forward.TryGetInverse(out Transform inverse)
            ? new Georeference(forward, inverse)
            : Fault.Of(RhinoReason.Declined, origin);
    }

    public Fin<EarthLocation> ToEarth(Point3d point) {
        Point3d earth = ModelToEarth * point;
        return Fault.Unless(earth.IsValid, RhinoReason.Invalid, point)
            .Bind(_ => GeoCoordinate.From(earth.Y, earth.X).Map(place => new EarthLocation(place, UnitsNet.Length.FromMeters(Quantities.Exact(earth.Z)))));
    }

    public Point3d ToModel(EarthLocation location) => EarthToModel * location.Point;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EarthAnchors {
    extension(EarthAnchorPoint anchor) {
        public Option<EarthAnchorPoint> Placed => Conversions.Present(anchor.EarthLocationIsSet() && anchor.ModelLocationIsSet(), anchor);
    }
}
