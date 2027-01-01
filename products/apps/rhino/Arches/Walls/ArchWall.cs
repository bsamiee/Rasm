using System.Numerics;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Units;
using Rhino.DocObjects;
using SuperLinq;

namespace Arches.Walls;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ArchWall(double Top, double Depth) {
    private readonly record struct Leaf(Line Axis, Interval Depth, Interval Clearance);
    private readonly record struct Contact(Point3d Anchor, Seq<Leaf> Material);

    private static readonly ICache<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>> s_fits =
        new ConcurrentLruBuilder<(uint Object, Arch Arch, Tolerances Tolerances), Option<ArchWall>>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    internal Seq<Placed<WallCourses>> Courses { get; init; }
    public Option<double> CrestElevation { get; init; }
    public Seq<(double Across, double CrestElevation, double Depth)> Stations { get; init; }
    public Seq<Option<ArchWall>> Bays { get; init; }

    // --- [LOAD]

    public Option<ArchWall> AtBay(int index) => index < 0 ? None : Bays.IsEmpty ? Some(this) : Bays.At(index).Flatten().Map(bay => bay with { Courses = Courses });

    public static Option<ArchWall> Along(Seq<ArchWall> walls)
        => walls.Head.Map(first => walls is [_] ? first : first with {
            Courses = walls.Bind(static wall => wall.Courses).Strict(),
            Bays = first.Bays.Map((_, index) => walls.Choose(wall => wall.AtBay(index)).Head).Strict(),
        });

    public WallLoad Load(Arch bay, Complex gravity) {
        double span = bay.Length;
        double vertical = span * Complex.Abs(gravity);
        double datum = bay.Facing.Origin.Z;
        double depth = bay.Ring.Map(static ring => ring.Depth).IfNone(Depth);
        return Stations.IsEmpty
            ? WallLoad.Uniform(CrestElevation.Map(Height).IfNone(() => (Top - bay.Springing) * -gravity.Imaginary / vertical), Depth / depth)
            : new WallLoad(Stations.Map(station => (station.Across / span, Height(station.CrestElevation), station.Depth / depth)).Strict());

        double Height(double elevation) => (elevation - datum) / vertical;
    }

    // --- [SOLIDS]

    public static Fin<GeometryBase> Material(RhinoObject found)
        => Fault.Unless(!found.IsDeleted && found is not ArchBrepObject && ArchObjects.Definition.OwnerOf(found).IsNone, RhinoReason.Unsupported, found.ObjectType)
            .Bind<GeometryBase>(_ => WallOpening.Cuts.Whole(found).IfNone(() => found.Geometry) switch {
                (Brep { IsSolid: true, IsValid: true } or Extrusion { IsSolid: true, IsValid: true }) and var wall => wall,
                var other => Fault.Of(RhinoReason.Unsupported, other.ObjectType),
            });

    public static Option<(ObjectRevision Revision, double Depth)> At(FaceHit hit)
        => from tolerances in hit.Plane.Filter(static face => double.Abs(face.ZAxis.Z) < Vector3d.CrossProduct(Vector3d.ZAxis, face.ZAxis).Length)
               .Bind(_ => Units(hit.Object))
           let face = hit.Frame
           let inset = fun((double toward) => double.CopySign(4d * tolerances.Absolute, toward))
           from depth in Read(hit.Object, wall => wall.Brep.GetBoundingBox(face) is { IsValid: true } box
               ? Crossing(wall, new Line(face.PointAt(inset(box.Center.X), inset(box.Center.Y)), face.Normal), new Interval(box.Min.Z, box.Max.Z), tolerances)
                   .Map(static span => span.Length)
               : None)
           select (ObjectRevision.Of(hit.Object), depth);

    public static Option<FaceHit> Facing(RhinoObject wall, Point3d near)
        => Units(wall).Bind(tolerances => Read(wall, solid => {
            Seq<(BrepFace Face, Rhino.Geometry.Plane Plane, double Distance)> faces = toSeq(solid.Brep.Faces).Choose(face =>
                face.TryGetPlane(out Rhino.Geometry.Plane plane, tolerances.Absolute) && plane.ZAxis.IsPerpendicularTo(Vector3d.ZAxis, tolerances.Angle)
                    ? Closest.Distance(face, near).ToOption().Map(distance => (face, plane, distance)) : None).Strict();
            double limit = faces.Map(static row => row.Distance).Min(double.PositiveInfinity) + tolerances.Absolute;
            return toSeq(faces.Filter(row => row.Distance <= limit).MaxByWithTies(static row => {
                Vector3d size = row.Face.GetBoundingBox(row.Plane).Diagonal;
                return size.X * size.Y;
            })).Head.Map(row => {
                Point3d at = row.Plane.ClosestPoint(near);
                Rhino.Geometry.Plane placed = row.Face.OrientationIsReversed ? new(at, row.Plane.YAxis, row.Plane.XAxis) : row.Plane with { Origin = at };
                return new FaceHit(wall, row.Face.ComponentIndex(), placed) { Plane = placed };
            });
        }));

    private static Option<Tolerances> Units(RhinoObject found)
        => Optional(found.Document).Bind(static doc => Tolerances.Validated(
            doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians).ToOption());

    private static Option<T> Read<T>(RhinoObject found, Func<Interior.Solid, Option<T>> read) where T : notnull => Material(found).ToOption().Bind(shape => Read(shape, read));

    private static Option<T> Read<T>(GeometryBase wall, Func<Interior.Solid, Option<T>> read) where T : notnull {
        using Brep? made = (wall as Extrusion)?.ToBrep(splitKinkyFaces: true);
        return Optional(made ?? wall as Brep).Bind(static solid => Interior.Solid.Validated(solid).ToOption()).Bind(read);
    }

    // --- [MEASURING]

    public static Option<ArchWall> Around(RhinoObject source, Arch arch)
        => Units(source).Bind(tolerances => s_fits.GetOrAdd(
            (source.RuntimeSerialNumber, arch with { Wall = None, Walls = [] }, tolerances),
            key => Read(source, wall => Around(wall, key.Arch, key.Tolerances))))
            .Map(wall => wall with { Courses = source.Placements<WallCourses>().IfFail([]) });

    internal static Option<ArchWall> Around(GeometryBase wall, Arch arch, Tolerances tolerances) => Read(wall, solid => Around(solid, arch, tolerances));

    public static Fin<Seq<(int Bay, Interval Depth)>> Cutters(Interior.Solid wall, Arch arch, Tolerances tolerances)
        => from bays in arch.Bays
           from depths in bays.Map((bay, index) =>
               from contacts in Contacts(wall, bay, tolerances)
               from depth in Through(bay, contacts.Bind(static row => row.Material).Strict(), tolerances)
               select depth.Map(span => (index, span))).Traverse(identity).As()
           select depths.Choose(identity).Strict();

    private static Option<ArchWall> Around(Interior.Solid wall, Arch arch, Tolerances tolerances) {
        Seq<Option<ArchWall>> bays = arch.Stood.Map(bay => Contacts(wall, bay, tolerances).ToOption()
            .Bind(contacts => Measured(wall, bay, tolerances, contacts))).Strict();
        return bays.Choose(identity).Head.Map(first => bays is [_] ? first : first with { Bays = bays });
    }

    private static Fin<Seq<Contact>> Contacts(Interior.Solid wall, Arch bay, Tolerances tolerances) {
        Rhino.Geometry.Plane face = bay.Facing;
        BoundingBox bound = wall.Brep.GetBoundingBox(face);
        Interval depth = face.ZAxis * bay.Inward > 0d ? new Interval(bound.Min.Z, bound.Max.Z) : new Interval(-bound.Max.Z, -bound.Min.Z);
        return from frame in Fault.Unless(face.IsValid && bay.Length is > 0d and < double.PositiveInfinity && double.IsFinite(bay.Floor), RhinoReason.Invalid, bay.Span)
               from laid in bay.Ring.Traverse(_ => bay.Stonework).As()
               from contacts in bound.IsValid && bound.Min.Z <= tolerances.Absolute && bound.Max.Z >= -tolerances.Absolute && bound.Max.Y > -bay.Springing
                   ? Samples(wall, bay, bound, depth, tolerances) : Seq<Contact>()
               select contacts;
    }

    private static Fin<Seq<Contact>> Samples(Interior.Solid wall, Arch bay, BoundingBox bound, Interval depths, Tolerances tolerances) {
        Rhino.Geometry.Plane frame = bay.Facing;
        Func<Point3d, Point3d> through = bay.AtDepth(1d);
        Seq<Complex> roof = bay.OpeningOutline;
        double inset = tolerances.Absolute / bay.Length;
        double low = double.Max(bay.Floor, bound.Min.Y / bay.Length);
        double lead = 2d * tolerances.Absolute;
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
                .Traverse(along => Leaves(double.Clamp(along, left + inset, right - inset))
                    .Map(leaves => new Contact(frame.PointAt(along * bay.Length, 0d), leaves))).As()
            : Seq<Contact>();

        Fin<Seq<Leaf>> Leaves(double across) {
            double crest = edges.Choose(edge => (across - edge.Start.Real) / (edge.End.Real - edge.Start.Real) is >= 0d and <= 1d and var share
                ? Some(double.Lerp(edge.Start.Imaginary, edge.End.Imaginary, share)) : None).DefaultIfEmpty(bay.Floor).Max();
            double high = double.Min(crest, bound.Max.Y / bay.Length);
            return high > low ? Seq(0.125d, 0.5d, 0.875d).Traverse(share => {
                Point3d point = frame.PointAt(across * bay.Length, double.Lerp(low, high, share) * bay.Length);
                Line axis = new(point, through(point));
                return Crossings(wall, axis, depths, tolerances).Map(spans => spans.Map(static (span, index) => (Span: span, Index: index))
                    .Find(row => Touches(row.Span, tolerances.Absolute / axis.Length)).Map(row => new Leaf(axis, row.Span, new Interval(
                        row.Index > 0 ? spans[row.Index - 1].T1 + lead : depths.T0 - lead,
                        row.Index + 1 < spans.Count ? spans[row.Index + 1].T0 - lead : depths.T1 + lead))));
            }).As().Map(static rows => rows.Somes().Strict()) : Seq<Leaf>();
        }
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
        Seq<(double Across, double CrestElevation, double Depth)> stations = toSeq(measurements.AsEnumerable().DistinctBy(static station => station.Across)
            .OrderBy(static station => station.Across)).Strict();
        return toSeq(stations.Where(static station => station.Depth > 0d).MinByWithTies(static station => double.Abs(station.Across))).Head.Map(middle => {
            double top = bay.Springing + (middle.CrestElevation - frame.Origin.Z) * frame.YAxis.Z;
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
