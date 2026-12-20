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
        => (Quantities.TryExact(latitude).Map(Angle.FromDegrees), Quantities.TryExact(longitude).Map(Angle.FromDegrees))
            .Apply(Validated).As().Flatten();
}

public sealed record KmlOrientation(Angle Heading, Angle Tilt, Angle Roll);

public sealed record EarthAnchorPlane(Plane Frame, Vector3d AnchorNorth);

public sealed record EarthAnchorStatus(bool EarthLocationSet, bool ModelLocationSet) {
    public bool Placed => EarthLocationSet && ModelLocationSet;
}

public sealed record EarthLocation(GeoCoordinate Place, UnitsNet.Length Elevation) {
    public UnitsNet.Length Elevation {
        get;
        init => field = Finite(value);
    } = Finite(Elevation);

    internal Point3d Point => new(Place.Longitude.Degrees.ToDouble(), Place.Latitude.Degrees.ToDouble(), Elevation.Meters.ToDouble());

    public static Fin<EarthLocation> Validated(GeoCoordinate place, UnitsNet.Length elevation)
        => Fault.Unless(QuantityValue.IsFinite(elevation.Meters), RhinoReason.Invalid, elevation)
            .Map(_ => new EarthLocation(place, elevation));

    public static Fin<EarthLocation> From(double latitude, double longitude, double elevationMeters)
        => (GeoCoordinate.From(latitude, longitude),
            Quantities.TryExact(elevationMeters).Map(UnitsNet.Length.FromMeters))
            .Apply(static (place, elevation) => new EarthLocation(place, elevation)).As();

    private static UnitsNet.Length Finite(UnitsNet.Length elevation)
        => QuantityValue.IsFinite(elevation.Meters)
            ? elevation
            : throw new ArgumentOutOfRangeException(nameof(elevation), elevation, "Elevation must be finite.");
}

public sealed record EarthAnchor(EarthLocation Location, EarthCoordinateSystem Datum, Plane Compass) {

    // --- [ANCHOR]

    public string Name { get; init; } = "";

    public string Description { get; init; } = "";

    public static Plane CompassBearing(Angle clockwiseFromNorth, Point3d modelPoint) {
        (double sin, double cos) = Math.SinCos(clockwiseFromNorth.Radians.ToDouble());
        return new(modelPoint, new Vector3d(cos, -sin, 0d), new Vector3d(sin, cos, 0d));
    }

    public static Plane ModelEastAngle(Angle counterClockwiseFromX, Point3d modelPoint) {
        (double sin, double cos) = Math.SinCos(counterClockwiseFromX.Radians.ToDouble());
        return new(modelPoint, new Vector3d(cos, sin, 0d), new Vector3d(-sin, cos, 0d));
    }

    // --- [DOCUMENT]

    public static IO<EarthAnchorStatus> Status(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint)
            .Map(static anchor => new EarthAnchorStatus(anchor.EarthLocationIsSet(), anchor.ModelLocationIsSet()))
            .Bracket().OnMainThread;

    public static IO<Option<EarthAnchor>> Read(RhinoDoc doc) => use(() => doc.EarthAnchorPoint).Bind(static anchor => IO.lift(anchor.Placed.Traverse(Of).As())).Bracket().OnMainThread;

    public static IO<Option<EarthAnchorPlane>> ReadPlane(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint)
            .Bind(static anchor => IO.lift(anchor.Placed.Traverse(static placed => {
                Plane frame = placed.GetEarthAnchorPlane(out Vector3d north);
                return Fault.Unless(frame.IsValid && north.IsValid, RhinoReason.Invalid, (frame, north))
                    .Map(_ => new EarthAnchorPlane(frame, north));
            }).As()))
            .Bracket().OnMainThread;

    public static IO<Option<KmlOrientation>> ReadKmlOrientation(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint)
            .Bind(static anchor => IO.lift(anchor.Placed.Traverse(static placed => (
                Quantities.TryExact(placed.KMLOrientationHeadingAngleRadians).Map(Angle.FromRadians),
                Quantities.TryExact(placed.KMLOrientationTiltAngleRadians).Map(Angle.FromRadians),
                Quantities.TryExact(placed.KMLOrientationRollAngleRadians).Map(Angle.FromRadians))
                .Apply(static (heading, tilt, roll) => new KmlOrientation(heading, tilt, roll)).As()).As()))
            .Bracket().OnMainThread;

    public IO<Unit> Write(RhinoDoc doc)
        => (from anchor in use(() => doc.EarthAnchorPoint)
            from elevation in IO.lift(Fault.Unless(QuantityValue.IsFinite(Location.Elevation.Meters), RhinoReason.Invalid, Location.Elevation))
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
        => EarthLocation.From(anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude, anchor.EarthBasepointElevation)
            .Map(location => new EarthAnchor(location, anchor.EarthBasepointElevationCoordinateSystem, anchor.GetModelCompass()) {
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
    private Georeference(Transform modelToEarth, Transform earthToModel, EarthCoordinateSystem datum)
        => (ModelToEarth, EarthToModel, Datum) = (modelToEarth, earthToModel, datum);

    public Transform ModelToEarth { get; }

    public Transform EarthToModel { get; }

    public EarthCoordinateSystem Datum { get; }

    public static IO<Option<Georeference>> Read(RhinoDoc doc)
        => use(() => doc.EarthAnchorPoint).Bind(anchor => IO.lift(() => anchor.Placed.Traverse(placed => Of(placed, doc)).As())).Bracket().OnMainThread;

    private static Fin<Georeference> Of(EarthAnchorPoint placed, RhinoDoc doc) {
        Transform projection = placed.GetModelToEarthTransform(doc.ModelUnits) with { M30 = 0d, M31 = 0d, M32 = 0d, M33 = 1d };
        Vector3d east = projection * placed.GetModelCompass().XAxis;
        Point3d origin = new(placed.EarthBasepointLongitude, placed.EarthBasepointLatitude, placed.EarthBasepointElevation);
        Transform axes = double.Abs(east.X) >= double.Abs(east.Y)
            ? projection
            : Transform.ChangeBasis(Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis, Vector3d.YAxis, Vector3d.XAxis, Vector3d.ZAxis) * projection;
        Transform forward = Transform.Translation(origin - axes * placed.ModelBasePoint) * axes;
        return forward.IsValid && forward.TryGetInverse(out Transform inverse)
            ? new Georeference(forward, inverse, placed.EarthBasepointElevationCoordinateSystem)
            : Fault.Of(RhinoReason.Declined, origin);
    }

    public Fin<EarthLocation> ToEarth(Point3d point) {
        Point3d earth = ModelToEarth * point;
        return Fault.Unless(earth.IsValid, RhinoReason.Invalid, point)
            .Bind(_ => EarthLocation.From(earth.Y, earth.X, earth.Z)
                .MapFail(error => Fault.Of(RhinoReason.Invalid, point, inner: error)));
    }

    public Point3d ToModel(EarthLocation location) => EarthToModel * location.Point;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class EarthAnchors {
    extension(EarthAnchorPoint anchor) {
        public Option<EarthAnchorPoint> Placed => Conversions.Present(anchor.EarthLocationIsSet() && anchor.ModelLocationIsSet(), anchor);
    }
}
