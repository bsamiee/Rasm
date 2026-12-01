using Rasm.Rhino.Document.Units;
using Rhino;
using Rhino.DocObjects;
using UnitsNet;

namespace Rasm.Rhino.Document;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record GeoCoordinate {
    private GeoCoordinate(Angle latitude, Angle longitude) => (Latitude, Longitude) = (latitude, longitude);

    public Angle Latitude { get; }

    public Angle Longitude { get; }

    public static Fin<GeoCoordinate> Validated(Angle latitude, Angle longitude) =>
        (Fault.Unless(Math.Abs(latitude.Degrees.ToDouble()) <= 90d, RhinoReason.Outside, latitude),
         Fault.Unless(Math.Abs(longitude.Degrees.ToDouble()) <= 180d, RhinoReason.Outside, longitude))
            .Apply((_, _) => new GeoCoordinate(latitude, longitude))
            .As();

    public static Fin<GeoCoordinate> From(double latitude, double longitude) => Validated(Angle.FromDegrees(Quantities.Exact(latitude)), Angle.FromDegrees(Quantities.Exact(longitude)));
}

public sealed record EarthLocation(GeoCoordinate Place, Length Elevation);

public sealed record EarthAnchor(EarthLocation Location, EarthCoordinateSystem Datum, Plane Compass) {

    // --- [ANCHOR]

    public string Name { get; init; } = "";

    public string Description { get; init; } = "";

    public static Plane Toward(Angle north, Point3d modelPoint) =>
        Math.SinCos(north.Radians.ToDouble()) switch {
            var (sin, cos) => new Plane(modelPoint, new Vector3d(cos, sin, 0d), new Vector3d(-sin, cos, 0d)),
        };

    // --- [DOCUMENT]

    public static IO<Option<EarthAnchor>> Read(RhinoDoc doc) =>
        use(() => doc.EarthAnchorPoint).Bind(static anchor => IO.lift(() => Conversions.Present(anchor.EarthLocationIsSet() && anchor.ModelLocationIsSet(), anchor).Traverse(Of).As())).Bracket();

    public IO<Unit> Write(RhinoDoc doc) =>
        from held in Read(doc)
        from written in unless(held == Some(this),
            from next in IO.lift(() => Assigned(doc.EarthAnchorPoint))
            from placed in Commits.Undoable(doc, nameof(RhinoDoc.EarthAnchorPoint), IO.lift(() => doc.EarthAnchorPoint), anchor => IO.lift(() => { doc.EarthAnchorPoint = anchor; }), next)
            select placed).As()
        select written;

    private static Fin<EarthAnchor> Of(EarthAnchorPoint anchor) =>
        GeoCoordinate.From(anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude).Map(place => new EarthAnchor(
            new EarthLocation(place, Length.FromMeters(Quantities.Exact(anchor.EarthBasepointElevation))), anchor.EarthBasepointElevationCoordinateSystem, anchor.GetModelCompass()) {
            Name = anchor.Name, Description = anchor.Description,
        });

    private EarthAnchorPoint Assigned(EarthAnchorPoint anchor) {
        (anchor.EarthBasepointLatitude, anchor.EarthBasepointLongitude) = (Location.Place.Latitude.Degrees.ToDouble(), Location.Place.Longitude.Degrees.ToDouble());
        (anchor.EarthBasepointElevation, anchor.EarthBasepointElevationCoordinateSystem) = (Location.Elevation.Meters.ToDouble(), Datum);
        (anchor.ModelBasePoint, anchor.ModelEast, anchor.ModelNorth) = (Compass.Origin, Compass.XAxis, Compass.YAxis);
        (anchor.Name, anchor.Description) = (Name, Description);
        return anchor;
    }
}

public sealed record Georeference {
    private Georeference(Transform modelToEarth, Transform earthToModel) => (ModelToEarth, EarthToModel) = (modelToEarth, earthToModel);

    public Transform ModelToEarth { get; }

    public Transform EarthToModel { get; }

    public static IO<Georeference> Read(RhinoDoc doc) =>
        (from scratch in use(() => doc.EarthAnchorPoint)
         from located in IO.lift(Fault.Unless(scratch.EarthLocationIsSet() && scratch.ModelLocationIsSet(), RhinoReason.Missing, scratch.Name))
         let elevation = scratch.EarthBasepointElevation
         from projective in IO.lift(() => { scratch.EarthBasepointElevation = 0d; })
         from modelToEarth in IO.lift(() => Transform.Translation(0d, 0d, elevation) * scratch.GetModelToEarthTransform(doc.ModelUnits))
         from earthToModel in Products.Accepted(() => (modelToEarth.TryGetInverse(out Transform inverse), inverse))
         select new Georeference(modelToEarth, earthToModel)).Bracket();

    public Fin<EarthLocation> ToEarth(Point3d point) =>
        (ModelToEarth * point) switch {
            var earth => GeoCoordinate.From(earth.Y, earth.X).Map(place => new EarthLocation(place, Length.FromMeters(Quantities.Exact(earth.Z)))),
        };

    public Point3d ToModel(EarthLocation location) =>
        EarthToModel * new Point3d(location.Place.Longitude.Degrees.ToDouble(), location.Place.Latitude.Degrees.ToDouble(), location.Elevation.Meters.ToDouble());
}
