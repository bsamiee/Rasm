using System.Numerics;
using System.Runtime.CompilerServices;
using Arches.Modeling.Masonry;
using Arches.Modeling.Placement;
using Arches.Modeling.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using MathNet.Numerics;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;

namespace Arches.Viewport.Controls;

// --- [PROJECTIONS] ---------------------------------------------------------------------

internal static class ArchGuides {
    // --- [RAILS]

    public static (Ray3d Ray, double Factor) CrownRay(Arch arch)
        => (new Ray3d(arch.Facing.Origin, arch.Span.Frame.YAxis), arch.Shape.Profile.Foiled ? arch.Shape.Profile.Rise / double.Abs(arch.Shape.Rise) : 1d);

    public static (Property<ArchState, double> Span, Property<ArchState, double> Heading, Rhino.Geometry.Plane Plan, Ray3d WallRay, double Share) FootPlace(
        ArchState state, double still, double side) {
        (Property<ArchState, double> span, Property<ArchState, double> heading) = ArchParameters.Feet[(int)(2d * (state.Turned ? 1d - still : still))];
        ArchSpan springings = state.Draft.Map(static draft => draft.Span).IfNone(state.Arch.Span);
        Rhino.Geometry.Plane plan = springings.Plan(still);
        return (span, heading, new Rhino.Geometry.Plane(plan.Origin, side * plan.XAxis, side * plan.YAxis), new Ray3d(plan.Origin, side * springings.Frame.XAxis), side > 0d ? 1d - still : still);
    }

    public static (Ray3d Ray, Line Bar) StiltGuide(Arch arch) => (new Ray3d(arch.Span.Frame.Origin, arch.Up),
        new Line(arch.At(new Complex(-0.44d, 0d)), arch.At(new Complex(0.44d, 0d))));

    public static Option<(Rhino.Geometry.Plane Turning, double Radius)> TurnGuide(Arch arch)
        => arch.Span.Turning.Map(turning => (turning, double.Max(arch.Stilt + arch.Shape.Profile.Rise * arch.Length, arch.Length / 4d)));

    public static (Rail Bedding, Seq<Point3d> Silhouette, Rhino.Geometry.Plane Outward) RingGuide(Arch arch) {
        Rhino.Geometry.Plane outward = new(arch.Facing.Origin, -arch.Facing.ZAxis);
        Option<RingSection> section = arch.Section;
        Option<Arc> radial = section.Bind(static held => held.Aim).Map(focus => {
            Point3d center = arch.At(focus);
            Vector3d radius = arch.At(Strokes.Foot) - center;
            Rhino.Geometry.Plane swing = new(center, radius, Vector3d.CrossProduct(outward.ZAxis, radius));
            return new Arc(swing, radius.Length, 2d * double.Atan2(-Strokes.Foot.Real, -focus.Imaginary));
        });
        Rail bedding = radial.Filter(static arc => arc.IsValid).Match(Rail.Along, () =>
            new Rail(new Primitive.Path(arch.Shape.Profile.Bedding.Sampled().Map(at => (ScalarPoint)arch.At(at)).Strict()), 0d, 1d));
        Seq<Point3d> silhouette = section.Map(static held => held.Extrados(0d, 2d)).IfNone(() => arch.Shape.Profile.Line.Sampled()).Map(arch.At).Strict();
        return (bedding, silhouette, outward);
    }

    public static Ray3d FootRay(Arch arch, RingSection section, double station) {
        Point3d foot = arch.At(section.Bed(station).At);
        return new Ray3d(foot, arch.At(section.Outer(station)) - foot);
    }

    public static (Rhino.Geometry.Plane Plane, Point3d End) SlopeGuide(Arch arch, RingSection section) => (new Rhino.Geometry.Plane(arch.At(-Strokes.Foot), arch.Span.Frame.XAxis, arch.Up), arch.At(section.Outer(2d)));

    public static Seq<(Point3d Corner, Ray3d Ray, double Scale)> DepthGuides(Arch arch, RingSection section) {
        Func<Point3d, Point3d> back = arch.AtDepth(1d);
        return Seq(
            arch.At(new Complex(section.Outer(0d).Real, -arch.Stilt / arch.Length)),
            arch.At(new Complex(section.Outer(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(section.Outer(1d)),
            arch.At(new Complex(section.Inner(2d).Real, -arch.Stilt / arch.Length)),
            arch.At(new Complex(section.Inner(0d).Real, -arch.Stilt / arch.Length)))
            .Map(corner => {
                Vector3d through = back(corner) - corner;
                return (corner, new Ray3d(corner, through / through.Length), through.Length);
            }).Strict();
    }

    private static readonly ICache<(Arch Arch, RingSection Section, double From, double To), Seq<(int Index, Rail Rail, Line Bed)>> s_jointRails =
        new ConcurrentLruBuilder<(Arch, RingSection, double, double), Seq<(int, Rail, Line)>>().WithCapacity(32).WithAtomicGetOrAdd().Build();

    public static Seq<(int Index, Rail Rail, Line Bed)> JointGuides(Arch arch, RingSection section, Scale scale)
        => s_jointRails.GetOrAdd((arch, section, scale.High.At, scale.Low.At), static key => JointGuides(key.Arch, key.Section, key.From, key.To));

    private static Seq<(int Index, Rail Rail, Line Bed)> JointGuides(Arch arch, RingSection section, double from, double least) {
        double adjustment = section.Ring.BeddingAdjustment;
        return section.Beds.Map(static (along, joint) => (Along: along, Joint: joint))
            .Filter(row => row.Joint > 0 && row.Joint < section.Ring.Count
                && !(section.Ring.Keystone && section.Middle.Exists(stone => row.Joint == stone || row.Joint == stone + 1)))
            .Choose(row => {
                int stones = int.Min(row.Joint, section.Ring.Count - row.Joint);
                double to = double.Max(least, stones - adjustment);
                return BedRail(arch, section, section.Bedding(row.Joint), from, to)
                    .Map(rail => (row.Joint, rail, BedLine(arch, section, row.Along)));
            }).Strict();
    }

    private static Option<Rail> BedRail(Arch arch, RingSection section, (Func<double, double> At, Func<double, double> Value) bedding,
        double from, double to) {
        (double start, double end) = (bedding.At(from), bedding.At(to));
        double low = double.Min(start, end);
        double high = double.Max(start, end);
        Seq<(double Value, Point3d At)> interior = section.Stations.Zip(section.Sections)
            .Filter(row => row.First > low + ArchProfile.Tolerance && row.First < high - ArchProfile.Tolerance)
            .Map(row => (bedding.Value(row.First), arch.At(row.Second.Middle))).Strict();
        return Rail.Through([(At: from, Point: arch.At(section.Across(start).Middle)),
            .. start < end ? interior : interior.Rev(), (At: to, Point: arch.At(section.Across(end).Middle))]);
    }

    private static Line BedLine(Arch arch, RingSection section, double station)
        => new(arch.At(section.Inner(station)), arch.At(section.Outer(station)));

    public static (Rhino.Geometry.Plane Plane, double Scale) StoneGuide(Arch arch, RingSection section, int stone) {
        (double from, double to) = section.Stones[stone];
        double station = (from + to) / 2d;
        (Complex at, Complex outward) = section.Bed(station);
        Point3d inside = arch.At(at);
        Point3d outside = arch.At(section.Outer(station, section.Raised(stone)));
        Vector3d radial = arch.At(at + outward) - inside;
        Vector3d along = Vector3d.CrossProduct(radial, arch.Facing.ZAxis);
        return (new Rhino.Geometry.Plane((inside + outside) / 2d, radial, along), inside.DistanceTo(outside) / (section.Ring.Crown * arch.Length));
    }

    public static Seq<(int Index, Rail Rail, Line Bed)> KeySideGuides(Arch arch, RingSection section, int middle, Scale width) {
        (double low, double high) = (width.Low.At, width.High.At);
        double neighbours = 2d * middle - section.Ring.BeddingAdjustment;
        return Seq(middle, middle + 1).Choose(index => {
            (Func<double, double> station, Func<double, double> count) = section.Bedding(index);
            return BedRail(arch, section, (value => station(value + neighbours), along => count(along) - neighbours), low, high)
                .Map(rail => (index, rail, BedLine(arch, section, section.Beds[index])));
        }).Strict();
    }

    public static (Ray3d Ray, double Pitch) RowGuide(Arch arch) {
        Vector3d along = arch.Span.Frame.XAxis;
        double pitch = arch.Length + arch.Pier;
        double foot = arch.Ring.Map(static ring => ring.Foot).IfNone(0d);
        return (new Ray3d(arch.Span.End + along * (foot - pitch), along), pitch);
    }

    public static Ray3d PierRay(Arch arch) => new(arch.Span.End, arch.Span.Frame.XAxis);

    private static readonly ConditionalWeakTable<Arch, Lazy<(Option<Rail> Bays, Option<Rail> Pier)>> s_rowTracks = [];

    public static (Option<Rail> Bays, Option<Rail> Pier) RowTracks(Arch arch)
        => s_rowTracks.GetValue(arch, static held => new(() => held.Row.Rail
            .Bind(rail => rail.Read(curve => CurvedTracks(held, curve)).ToOption()).IfNone(default((Option<Rail>, Option<Rail>))))).Value;

    private static Fin<(Option<Rail> Bays, Option<Rail> Pier)> CurvedTracks(Arch arch, Curve curve) {
        double length = curve.GetLength();
        int count = arch.Row.Bays;
        double Foot(Point3d point) => curve.ClosestPoint(point, out double parameter)
            ? parameter <= curve.Domain.T0 ? 0d : curve.GetLength(new Interval(curve.Domain.T0, parameter)) : 0d;
        double first = Foot(arch.Span.End);
        double second = arch.Stood.At(1).Map(bay => Foot(bay.Span.Start)).IfNone(first);
        double gap = count > 1 ? double.Max(second - first, 0d) : arch.Pier;
        double minimum = arch.Ring.Map(static ring => 2d * ring.Foot).IfNone(0d);
        double maxPier = count > 1 ? (length - count * Rhino.RhinoMath.ZeroTolerance) / (count - 1d) : 0d;
        int maxBays = gap > 0d ? int.Min(arch.RowCapacity, int.CreateSaturating(1d + length / gap)) : arch.RowCapacity;
        int divisions = int.Log2(arch.RowCapacity) + 2;
        Option<Rail> Track(double low, double current, double high, Func<double, double> station, Func<double, double> value, Func<double, double> location)
            => high > low && current >= low && current <= high
                ? Rail.Through(toSeq(Generate.LinearSpacedMap(divisions + 1, station(low), station(high), value)
                .Append(low).Append(current).Append(high).Where(at => at >= low && at <= high).Distinct().Order().Select(at => {
                    double along = double.Clamp(location(at), 0d, length);
                    return (At: at, Point: along <= 0d ? curve.PointAtStart : along >= length ? curve.PointAtEnd : curve.PointAtLength(along));
                }).DistinctBy(static point => point.Point)).Strict()) : None;

        static double Inverse(double value) => 1d / value;
        return (Track(1d, count, int.Max(count, maxBays), Inverse, Inverse, at => first + (length + gap) * (1d / at - 1d / count)),
            count > 1 ? Track(minimum, arch.Pier, maxPier, identity, identity, at => second + (at - arch.Pier) / count) : None);
    }
}
