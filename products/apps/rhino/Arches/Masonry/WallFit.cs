using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using SuperLinq;

namespace Arches.Masonry;

internal static class WallFit {
    private static readonly ICache<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>> s_fits =
        new ConcurrentLruBuilder<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>>()
            .WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static Fin<Either<Brep, Extrusion>> Material(RhinoObject found)
        => found.Geometry switch {
            Brep { IsSolid: true } wall when found is not ArchSolidObject && Arch.Definition.OwnerOf(found).IsNone => Left<Brep, Extrusion>(wall),
            Extrusion { IsSolid: true } wall => Right<Brep, Extrusion>(wall),
            _ => Fault.Of(RhinoReason.Unsupported, found.ObjectType),
        };

    public static Fin<Brep> Solid(Extrusion wall)
        => Conversions.Required(wall.ToBrep(splitKinkyFaces: true), subject: wall.ObjectType);

    public static IO<Brep> Solid(Either<Brep, Extrusion> wall)
        => wall.Match(Left: IO.pure, Right: static extrusion => Scopes.Acquired(IO.lift(() => Solid(extrusion))));

    private static Option<Tolerances> Units(RhinoObject found)
        => Optional(found.Document).Bind(doc => Tolerances.Validated(
            doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians).ToOption());

    private static Option<T> Read<T>(RhinoObject found, Func<Brep, Option<T>> read) where T : notnull
        => Material(found).ToOption().Bind(wall => wall.Match(
            Left: read,
            Right: extrusion => Solid(extrusion).ToOption().Bind(brep => {
                using (brep)
                    return read(brep);
            })));

    public static Option<double> Thickness(RhinoObject found, Rhino.Geometry.Plane face)
        => Units(found).Bind(tolerances => Read(found, wall => wall.GetBoundingBox(face) is { IsValid: true } box
            ? Crossing(wall, new Line(face.Origin, face.Normal), new Interval(box.Min.Z, box.Max.Z), tolerances).Map(static depth => depth.Length)
            : None));

    public static Option<ArchWall> Around(RhinoObject source, Arch arch)
        => Units(source).Bind(tolerances => s_fits.GetOrAdd(
            (source.RuntimeSerialNumber, arch with { Wall = None, OpeningSources = [] }, tolerances),
            key => Read(source, wall => Around(wall, key.Arch, key.Tolerances))).Map(fit => fit with { Source = source.Id }));

    internal static Option<ArchWall> Around(Brep wall, Arch arch, Tolerances tolerances) {
        Seq<Option<ArchWall>> bays = arch.Bays.ToOption().Map(arches => arches.Map(bay => Contacts(wall, bay, tolerances)
            .Bind(contacts => Measured(wall, bay, tolerances, contacts))).Strict()).IfNone([]);
        return bays.Choose(identity).Head.Map(first => bays is [_] ? first : first with { Bays = bays });
    }

    public static Fin<Seq<(int Bay, Interval Depth)>> Cutters(Brep solid, Arch arch, Tolerances tolerances)
        => arch.Bays.Bind(bays => bays.Map((bay, index) => Contacts(solid, bay, tolerances)
            .Traverse(contacts => Through(bay, contacts, tolerances)).As()
            .Map(depth => depth.Bind(identity).Map(span => (index, span))))
            .Traverse(identity).As().Map(static rows => rows.Choose(identity).Strict()));

    private readonly record struct Leaf(Line Axis, Interval Depth, Interval Clearance);
    private readonly record struct Contact(Point3d Anchor, Seq<Leaf> Material);
    private static Option<Seq<Contact>> Contacts(Brep wall, Arch bay, Tolerances tolerances) {
        Rhino.Geometry.Plane face = bay.Facing;
        double floor = -bay.Stilt / bay.Length;
        BoundingBox bound = wall.GetBoundingBox(face);
        Interval depth = face.ZAxis * bay.Inward > 0d ? new Interval(bound.Min.Z, bound.Max.Z) : new Interval(-bound.Max.Z, -bound.Min.Z);
        return bound.IsValid && bound.Min.Z <= tolerances.Absolute && bound.Max.Z >= -tolerances.Absolute
            && bound.Min.Y < (double.Abs(bay.Rise) + bay.Ring.Map(static ring => ring.Crown + ring.KeyProjection).IfNone(0d))
            && bound.Max.Y > floor * bay.Length
            ? Some(Samples(wall, bay, face, bound, floor, depth, tolerances))
            : None;
    }

    internal static Seq<Complex> Roof(Arch bay)
        => bay.Section.Map(section => section.Middle.Filter(stone => section.Raised(stone) > 0d)
            .Map(stone => {
                (double from, double to) = section.Stones[stone];
                return (section.Extrados(0d, from) + section.Extrados(from, to, section.Raised(stone)) + section.Extrados(to, 2d)).Strict();
            }).IfNone(() => section.Extrados(0d, 2d))).IfNone(() => bay.Shape.Profile.Line.Sampled());

    private static Seq<Contact> Samples(Brep wall, Arch bay, Rhino.Geometry.Plane frame, BoundingBox bound, double floor, Interval depths, Tolerances tolerances) {
        Seq<Complex> roof = Roof(bay);
        double first = roof.Min(static point => point.Real);
        double last = roof.Max(static point => point.Real);
        double inset = tolerances.Absolute / bay.Length;
        double left = double.Max(first, bound.Min.X / bay.Length);
        double right = double.Min(last, bound.Max.X / bay.Length);
        Seq<(Complex First, Complex Second)> edges = roof.Zip(roof.Tail).Strict();
        Seq<double> spans = toSeq(wall.Vertices
            .Select(vertex => ((vertex.Location - frame.Origin) * frame.XAxis) / bay.Length)
            .Where(along => along > left + inset && along < right - inset).Distinct()).Strict();
        int samples = int.Max(3, (int)double.Sqrt(roof.Count));
        return right - left > 2d * inset
            ? toSeq(Generate.LinearSpaced(samples, left, right)
                .Concat(spans.Bind(along => Seq(along - inset, along + inset))).Distinct().Order())
                .Map(along => Section(wall, bay, frame, edges, double.Clamp(along, left + inset, right - inset), floor, bound, depths, tolerances)
                    with { Anchor = frame.PointAt(along * bay.Length, 0d) }).Strict()
            : [];
    }

    private static Contact Section(Brep wall, Arch bay, Rhino.Geometry.Plane frame, Seq<(Complex First, Complex Second)> edges,
        double across, double floor, BoundingBox bound, Interval depths, Tolerances tolerances) {
        double roof = edges.Choose(edge => across >= double.Min(edge.First.Real, edge.Second.Real)
                && across <= double.Max(edge.First.Real, edge.Second.Real)
                && edge.First.Real != edge.Second.Real
                ? Some(double.Lerp(edge.First.Imaginary, edge.Second.Imaginary, (across - edge.First.Real) / (edge.Second.Real - edge.First.Real)))
                : None).DefaultIfEmpty(floor).Max();
        double low = double.Max(floor, bound.Min.Y / bay.Length);
        double high = double.Min(roof, bound.Max.Y / bay.Length);
        Seq<Leaf> hits = high > low
            ? Seq(0.125d, 0.5d, 0.875d).Choose(share => {
                Point3d point = frame.PointAt(across * bay.Length, double.Lerp(low, high, share) * bay.Length);
                Line axis = new(point, bay.AtDepth(1d)(point));
                Seq<Interval> spans = Crossings(wall, axis, depths, tolerances);
                double lead = 2d * tolerances.Absolute;
                return spans.Map(static (span, index) => (span, index))
                    .Find(row => Touches(row.span, tolerances)).Map(row => new Leaf(axis, row.span, new Interval(
                        spans.At(row.index - 1).Map(prior => prior.T1 + lead).IfNone(depths.T0 - lead),
                        spans.At(row.index + 1).Map(after => after.T0 - lead).IfNone(depths.T1 + lead))));
            }).Strict()
            : [];
        return new Contact(frame.PointAt(across * bay.Length, 0d), hits);
    }

    private static Fin<Option<Interval>> Through(Arch bay, Seq<Contact> contacts, Tolerances tolerances)
        => contacts.Bind(static row => row.Material).Strict() switch {
            { IsEmpty: true } => Option<Interval>.None,
            var leaves => Through(bay, leaves, tolerances).Map(Some),
        };

    private static Fin<Interval> Through(Arch bay, Seq<Leaf> leaves, Tolerances tolerances) {
        double lead = 2d * tolerances.Absolute;
        Interval material = new(leaves.Min(static leaf => leaf.Depth.T0) - lead, leaves.Max(static leaf => leaf.Depth.T1) + lead);
        Interval clearance = new(leaves.Max(static leaf => leaf.Clearance.T0), leaves.Min(static leaf => leaf.Clearance.T1));
        return Fault.Unless(clearance.T0 <= material.T0 && clearance.T1 >= material.T1, ArchReason.WallLeavesOverlap, bay.Span)
            .Map(_ => bay.Widened(clearance.T0) > 0d && bay.Widened(clearance.T1) > 0d ? clearance : material);
    }

    private static Option<ArchWall> Measured(Brep wall, Arch bay, Tolerances tolerances, Seq<Contact> contacts) {
        BoundingBox world = wall.GetBoundingBox(accurate: false);
        Rhino.Geometry.Plane frame = bay.Facing;
        Vector3d across = frame.XAxis * frame.YAxis.Z - frame.YAxis * frame.XAxis.Z;
        Vector3d level = across.IsTiny() ? frame.XAxis : across / across.Length;
        Seq<ArchWallStation> measurements = contacts.Map(contact => {
            double distance = (contact.Anchor - frame.Origin) * level;
            Seq<ArchWallStation> readings = contact.Material.Choose(hit => {
                Point3d at = hit.Axis.PointAt(hit.Depth.Mid);
                return Crossing(wall, new Line(at, Vector3d.ZAxis), new Interval(world.Min.Z - at.Z, world.Max.Z - at.Z), tolerances)
                    .Map(height => new ArchWallStation(distance, at.Z + height.T1, hit.Depth.Length));
            }).Strict();
            return readings.Last.IfNone(() => new ArchWallStation(distance, contact.Anchor.Z, 0d));
        });
        Seq<ArchWallStation> stations = toSeq(measurements.AsIterable().DistinctBy(static station => station.Across)
            .OrderBy(static station => station.Across)).Strict();
        Seq<ArchWallStation> loaded = stations.Filter(static station => station.Depth > 0d).Strict();
        return loaded.Head.Map(_ => {
            ArchWallStation middle = loaded.MinBy(static station => double.Abs(station.Across))!;
            double top = bay.Stilt + (middle.CrestElevation - frame.Origin.Z) * frame.YAxis.Z;
            return new ArchWall(top, middle.Depth) { CrestElevation = Some(middle.CrestElevation), Stations = stations };
        });
    }

    private static Option<Interval> Crossing(Brep wall, Line axis, Interval limits, Tolerances tolerances)
        => Crossings(wall, axis, limits, tolerances).Find(span => Touches(span, tolerances));

    private static bool Touches(Interval span, Tolerances tolerances)
        => span.T0 <= tolerances.Absolute && span.T1 >= -tolerances.Absolute;

    private static Seq<Interval> Crossings(Brep wall, Line axis, Interval limits, Tolerances tolerances) {
        double distance = tolerances.Absolute;
        using LineCurve ray = new(axis.PointAt(limits.T0 - 2d * distance), axis.PointAt(limits.T1 + 2d * distance));
        return Intersection.CurveBrep(ray, wall, distance, tolerances.Angle, out double[] parameters)
            ? toSeq(parameters.Select(parameter => axis.ClosestParameter(ray.PointAt(parameter))).Distinct().Order()
                .Window(2, static pair => new Interval(pair[0], pair[1])))
                .Filter(span => span.Length > distance && wall.IsPointInside(axis.PointAt(span.Mid), distance, strictlyIn: true)).Strict()
            : [];
    }
}
