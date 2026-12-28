using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rhino.DocObjects;

namespace Arches.Walls;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchWall(double Top, double Depth) {
    public Option<double> CrestElevation { get; init; }
    public Seq<(double Across, double CrestElevation, double Depth)> Stations { get; init; }
    public Seq<Option<ArchWall>> Bays { get; init; }

    public Option<ArchWall> AtBay(int index) => index < 0 ? None : Bays.IsEmpty ? Some(this) : Bays.At(index).Flatten();

    public static Option<ArchWall> Along(Seq<ArchWall> walls)
        => walls.Head.Map(first => walls is [_] || first.Bays.IsEmpty ? first : first with {
            Bays = first.Bays.Map((_, index) => walls.Choose(wall => wall.AtBay(index)).Head).Strict(),
        });

    public WallLoad Load(Arch bay, Complex gravity) {
        double span = bay.Length;
        double vertical = span * Complex.Abs(gravity);
        double datum = bay.Facing.Origin.Z;
        double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(Depth);
        return Stations.IsEmpty
            ? WallLoad.Uniform(CrestElevation.Map(Height).IfNone(() => (Top - bay.Stilt) * -gravity.Imaginary / vertical), Depth / depth)
            : new WallLoad(Stations.Map(station => (station.Across / span, Height(station.CrestElevation), station.Depth / depth)).Strict());

        double Height(double elevation) => (elevation - datum) / vertical;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallFit {
    private readonly record struct Leaf(Line Axis, Interval Depth, Interval Clearance);
    private readonly record struct Contact(Point3d Anchor, Seq<Leaf> Material);

    private static readonly ICache<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>> s_fits =
        new ConcurrentLruBuilder<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    public static Fin<GeometryBase> Material(RhinoObject found)
        => Fault.Unless(!found.IsDeleted && found is not ArchBrepObject && ArchObjects.Definition.OwnerOf(found).IsNone, RhinoReason.Unsupported, found.ObjectType)
            .Bind(_ => Closed(CutWall.Of(found).Map(static cut => cut.Whole).IfNone(() => found.Geometry)));

    private static Fin<GeometryBase> Closed(GeometryBase wall)
        => Fault.Unless(wall is Brep { IsSolid: true, IsValid: true } or Extrusion { IsSolid: true, IsValid: true }, RhinoReason.Unsupported, wall.ObjectType).Map(_ => wall);

    public static IO<Interior.Solid> Solid(GeometryBase wall)
        => IO.lift(() => Closed(wall)).Bind(static shape => shape switch {
            Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true))),
            _ => IO.lift(() => Conversions.Cast<Brep>(shape, shape.ObjectType)),
        }).Bind(static brep => IO.lift(() => Interior.Solid.Validated(brep)));

    private static Option<Tolerances> Units(RhinoObject found)
        => Optional(found.Document).Bind(static doc => Tolerances.Validated(
            doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians).ToOption());

    private static Option<T> Read<T>(RhinoObject found, Func<Interior.Solid, Option<T>> read) where T : notnull
        => Material(found).ToOption().Bind(shape => {
            using Brep? made = (shape as Extrusion)?.ToBrep(splitKinkyFaces: true);
            return Optional(made ?? shape as Brep).Bind(static solid => Interior.Solid.Validated(solid).ToOption()).Bind(read);
        });

    public static Option<(RhinoObject Object, double Depth)> At(FaceHit hit)
        => from tolerances in hit.Plane.Filter(static face => double.Abs(face.ZAxis.Z) < Vector3d.CrossProduct(Vector3d.ZAxis, face.ZAxis).Length)
               .Bind(_ => Units(hit.Object))
           let face = hit.Frame
           let inset = fun((double toward) => double.CopySign(4d * tolerances.Absolute, toward))
           from depth in Read(hit.Object, wall => wall.Brep.GetBoundingBox(face) is { IsValid: true } box
               ? Crossing(wall, new Line(face.PointAt(inset(box.Center.X), inset(box.Center.Y)), face.Normal), new Interval(box.Min.Z, box.Max.Z), tolerances)
                   .Map(static span => span.Length)
               : None)
           select (hit.Object, depth);

    public static Option<FaceHit> Facing(RhinoObject wall, Point3d near)
        => Read(wall, solid => toSeq(solid.Brep.Faces).Choose(static face => face.TryGetPlane(out Rhino.Geometry.Plane plane) && double.Abs(plane.ZAxis.Z) <= Rhino.RhinoMath.SqrtEpsilon
                    ? Some((Index: face.ComponentIndex(), Plane: face.OrientationIsReversed ? new Rhino.Geometry.Plane(plane.Origin, plane.YAxis, plane.XAxis) : plane, Size: face.GetBoundingBox(plane).Diagonal))
                    : None)
                .OrderBy(row => double.Round(double.Abs(row.Plane.DistanceTo(near)), 6)).ThenByDescending(static row => row.Size.X * row.Size.Y).AsIterable().Head)
            .Map(row => {
                Rhino.Geometry.Plane placed = row.Plane with { Origin = row.Plane.ClosestPoint(near) };
                return new FaceHit(wall, row.Index, placed) { Plane = placed };
            });

    public static Option<ArchWall> Around(RhinoObject source, Arch arch)
        => Units(source).Bind(tolerances => s_fits.GetOrAdd(
            (source.RuntimeSerialNumber, arch with { Wall = None, Walls = [] }, tolerances),
            key => Read(source, wall => Around(wall, key.Arch, key.Tolerances))));

    internal static Option<ArchWall> Around(Brep wall, Arch arch, Tolerances tolerances)
        => Interior.Solid.Validated(wall).ToOption().Bind(solid => Around(solid, arch, tolerances));

    private static Option<ArchWall> Around(Interior.Solid wall, Arch arch, Tolerances tolerances) {
        Seq<Option<ArchWall>> bays = arch.Bays.ToOption()
            .Map(arches => arches.Map(bay => Contacts(wall, bay, tolerances).ToOption()
                .Bind(contacts => Measured(wall, bay, tolerances, contacts))).Strict()).IfNone([]);
        return bays.Choose(identity).Head.Map(first => bays is [_] ? first : first with { Bays = bays });
    }

    public static Fin<Seq<(int Bay, Interval Depth)>> Cutters(Interior.Solid wall, Arch arch, Tolerances tolerances)
        => from bays in arch.Bays
           from depths in bays.Map((bay, index) =>
               from contacts in Contacts(wall, bay, tolerances)
               from depth in Through(bay, contacts.Bind(static row => row.Material).Strict(), tolerances)
               select depth.Map(span => (index, span))).Traverse(identity).As()
           select depths.Choose(identity).Strict();

    private static Fin<Seq<Contact>> Contacts(Interior.Solid wall, Arch bay, Tolerances tolerances) {
        Rhino.Geometry.Plane face = bay.Facing;
        BoundingBox bound = wall.Brep.GetBoundingBox(face);
        Interval depth = face.ZAxis * bay.Inward > 0d ? new Interval(bound.Min.Z, bound.Max.Z) : new Interval(-bound.Max.Z, -bound.Min.Z);
        return from frame in Fault.Unless(face.IsValid && bay.Length is > 0d and < double.PositiveInfinity && double.IsFinite(bay.Floor), RhinoReason.Invalid, bay.Span)
               from laid in bay.Ring.Traverse(_ => bay.Stonework).As()
               from contacts in bound.IsValid && bound.Min.Z <= tolerances.Absolute && bound.Max.Z >= -tolerances.Absolute && bound.Max.Y > -bay.Stilt
                   ? Samples(wall, bay, bound, depth, tolerances) : Seq<Contact>()
               select contacts;
    }

    private static Fin<Seq<Contact>> Samples(Interior.Solid wall, Arch bay, BoundingBox bound, Interval depths, Tolerances tolerances) {
        Rhino.Geometry.Plane frame = bay.Facing;
        Seq<Complex> roof = bay.OpeningRoof;
        double inset = tolerances.Absolute / bay.Length;
        double left = double.Max(roof.Map(static point => point.Real).Min(double.PositiveInfinity), bound.Min.X / bay.Length);
        double right = double.Min(roof.Map(static point => point.Real).Max(double.NegativeInfinity), bound.Max.X / bay.Length);
        Seq<(Complex Start, Complex End)> edges = roof.Zip(roof.Tail, static (start, end) => (Start: start, End: end)).Strict();
        Seq<double> spans = toSeq(wall.Brep.Vertices
            .Select(vertex => (vertex.Location - frame.Origin) * frame.XAxis / bay.Length)
            .Where(along => along > left + inset && along < right - inset).Distinct()).Strict();
        int samples = int.Max(3, (int)double.Sqrt(roof.Count));
        return right - left > 2d * inset && roof.Exists(point => point.Imaginary * bay.Length > bound.Min.Y)
            ? toSeq(Generate.LinearSpaced(samples, left, right)
                .Concat(spans.Bind(along => Seq(along - inset, along + inset))).Distinct().Order())
                .Traverse(along => Leaves(wall, bay, edges, double.Clamp(along, left + inset, right - inset), bound, depths, tolerances)
                    .Map(leaves => new Contact(frame.PointAt(along * bay.Length, 0d), leaves))).As()
            : Seq<Contact>();
    }

    private static Fin<Seq<Leaf>> Leaves(Interior.Solid wall, Arch bay, Seq<(Complex Start, Complex End)> edges,
        double across, BoundingBox bound, Interval depths, Tolerances tolerances) {
        double roof = edges.Choose(edge => (across - edge.Start.Real) / (edge.End.Real - edge.Start.Real) is >= 0d and <= 1d and var share
            ? Some(double.Lerp(edge.Start.Imaginary, edge.End.Imaginary, share)) : None).DefaultIfEmpty(bay.Floor).Max();
        double low = double.Max(bay.Floor, bound.Min.Y / bay.Length);
        double high = double.Min(roof, bound.Max.Y / bay.Length);
        return high > low
            ? Seq(0.125d, 0.5d, 0.875d).Traverse(share => {
                Point3d point = bay.Facing.PointAt(across * bay.Length, double.Lerp(low, high, share) * bay.Length);
                Line axis = new(point, bay.AtDepth(1d)(point));
                double lead = 2d * tolerances.Absolute;
                return Crossings(wall, axis, depths, tolerances).Map(spans => {
                    Seq<Option<Interval>> neighbors = spans.Map(static span => Some(span));
                    return spans.Zip(Option<Interval>.None.Cons(neighbors).Zip(neighbors.Skip(1).Add(None)))
                        .Find(row => Touches(row.First, tolerances.Absolute / axis.Length)).Map(row => new Leaf(axis, row.First, new Interval(
                            row.Second.First.Map(prior => prior.T1 + lead).IfNone(depths.T0 - lead),
                            row.Second.Second.Map(after => after.T0 - lead).IfNone(depths.T1 + lead))));
                });
            }).As().Map(static rows => rows.Somes().Strict())
            : Seq<Leaf>();
    }

    private static Fin<Option<Interval>> Through(Arch bay, Seq<Leaf> leaves, Tolerances tolerances) {
        return leaves.IsEmpty ? Option<Interval>.None : Span();

        Fin<Option<Interval>> Span() {
            double lead = 2d * tolerances.Absolute;
            Interval material = new(leaves.Min(static leaf => leaf.Depth.T0) - lead, leaves.Max(static leaf => leaf.Depth.T1) + lead);
            Interval clearance = new(leaves.Max(static leaf => leaf.Clearance.T0), leaves.Min(static leaf => leaf.Clearance.T1));
            return from separate in Fault.Unless(clearance.T0 <= material.T0 && clearance.T1 >= material.T1, ArchReason.WallLeavesOverlap, bay.Span)
                   from open in Fault.Unless(WidthAt(material.T0) && WidthAt(material.T1), ArchReason.JambsCross, material)
                   select Some(WidthAt(clearance.T0) && WidthAt(clearance.T1) ? clearance : material);
        }

        bool WidthAt(double depth) => bay.Widened(depth) is > 0d and < double.PositiveInfinity
            && bay.Ring.ForAll(ring => double.IsFinite(ring.Skew(depth)));
    }

    private static Option<ArchWall> Measured(Interior.Solid wall, Arch bay, Tolerances tolerances, Seq<Contact> contacts) {
        BoundingBox world = wall.Brep.GetBoundingBox(accurate: false);
        Rhino.Geometry.Plane frame = bay.Facing;
        Vector3d across = frame.XAxis * frame.YAxis.Z - frame.YAxis * frame.XAxis.Z;
        Vector3d level = across.IsTiny() ? frame.XAxis : across / across.Length;
        Seq<(double Across, double CrestElevation, double Depth)> measurements = contacts.Map(contact => {
            double distance = (contact.Anchor - frame.Origin) * level;
            return contact.Material.Rev().Choose(hit => {
                Point3d at = hit.Axis.PointAt(hit.Depth.Mid);
                return Crossing(wall, new Line(at, Vector3d.ZAxis), new Interval(world.Min.Z - at.Z, world.Max.Z - at.Z), tolerances)
                    .Map(height => (Across: distance, CrestElevation: at.Z + height.T1, Depth: hit.Depth.Length));
            }).Head.IfNone(() => (Across: distance, CrestElevation: contact.Anchor.Z, Depth: 0d));
        });
        Seq<(double Across, double CrestElevation, double Depth)> stations = toSeq(measurements.AsIterable().DistinctBy(static station => station.Across)
            .OrderBy(static station => station.Across)).Strict();
        return toSeq(stations.Where(static station => station.Depth > 0d).OrderBy(static station => double.Abs(station.Across))).Head.Map(middle => {
            double top = bay.Stilt + (middle.CrestElevation - frame.Origin.Z) * frame.YAxis.Z;
            return new ArchWall(top, middle.Depth) { CrestElevation = Some(middle.CrestElevation), Stations = stations };
        });
    }

    private static Option<Interval> Crossing(Interior.Solid wall, Line axis, Interval limits, Tolerances tolerances)
        => Crossings(wall, axis, limits, tolerances).ToOption().Bind(spans => spans.Find(span => Touches(span, tolerances.Absolute / axis.Length)));

    private static bool Touches(Interval span, double tolerance) => span.T0 <= tolerance && span.T1 >= -tolerance;

    private static Fin<Seq<Interval>> Crossings(Interior.Solid wall, Line axis, Interval limits, Tolerances tolerances) {
        double margin = 2d * tolerances.Absolute / axis.Length;
        return wall.Intervals(tolerances, axis, new Interval(limits.T0 - margin, limits.T1 + margin))
            .Map(spans => spans.Map(span => Interval.FromIntersection(span, limits)).Strict());
    }
}
