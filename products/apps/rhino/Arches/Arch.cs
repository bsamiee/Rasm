using System.Numerics;
using System.Runtime.CompilerServices;
using System.Text.Json.Serialization;
using Arches.Arcades;
using Arches.Documents;
using Arches.Masonry;
using Arches.Placement;
using Arches.Profiles;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rhino;

namespace Arches;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Arch(ArchShape Shape, ArchSpan Span) {
    public double Stilt { get; init; }
    public Option<ArchRing> Ring { get; init; }
    public ArchRow Row { get; init; } = new();
    public Option<ArchWall> Wall { get; init; }
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public Seq<Guid> OpeningSources { get; init; }

    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingDefault)]
    public bool OutwardDepth { get; init; }

    // --- [PLACE]

    [JsonIgnore]
    public double Length => Span.Length;

    [JsonIgnore]
    public double Rise => Shape.Rise * Length;

    [JsonIgnore]
    public Vector3d Up => Span.Frame.YAxis * double.CopySign(1d, Shape.Rise);

    [JsonIgnore]
    public Vector3d Inward => OutwardDepth ? Span.Frame.ZAxis : -Span.Frame.ZAxis;

    [JsonIgnore]
    public Plane Facing => new(Span.Frame.Origin + Up * Stilt, Span.Frame.XAxis, Up);

    private static readonly ICache<(ArchShape Shape, ArchRing Ring, double Span), RingSection> s_sections =
        new ConcurrentLruBuilder<(ArchShape Shape, ArchRing Ring, double Span), RingSection>().WithCapacity(64).WithAtomicGetOrAdd().Build();

    [JsonIgnore]
    public Option<RingSection> Section => Ring.Map(SectionOf);

    internal Seq<Complex> OpeningRoof => Section.Map(static section => section.Roof).IfNone(() => Shape.Profile.Line.Sampled());

    private RingSection SectionOf(ArchRing ring)
        => s_sections.GetOrAdd((Shape, ring.Facing(), Length), static key => {
            double scale = 1d / key.Span;
            return new RingSection(key.Shape, key.Ring.Scaled(scale, scale, scale));
        });

    [JsonIgnore]
    public Point3d Top => Facing.PointAt(0d, Shape.Profile.Rise * Length);

    [JsonIgnore]
    public Option<double> Above => Wall.Map(wall => (wall.Top - Stilt) / Length);

    [JsonIgnore]
    public bool Plumb => Up.IsParallelTo(Vector3d.ZAxis) is not 0;

    private static readonly ConditionalWeakTable<Arch, Lazy<Fin<Seq<Arch>>>> s_stood = [];

    internal Fin<Seq<Arch>> Bays
        => Row is { Bays: 1, Rail.IsNone: true } ? Seq(this)
            : s_stood.GetValue(this, static arch => new(() => arch.Row.Spans(arch).Map(spans => spans.Map((span, index) =>
                arch with { Span = span, Row = new(), Wall = arch.Wall.Bind(wall => wall.AtBay(index)) }).Strict()))).Value;

    internal Seq<Arch> Stood => Bays.IfFail(Seq(this));

    private static readonly ConditionalWeakTable<Arch, Lazy<Seq<Point3d>>> s_contours = [];

    private static readonly ICache<(ArchShape Shape, Option<RingSection> Section, double Floor), Seq<Complex>> s_envelopes =
        new ConcurrentLruBuilder<(ArchShape, Option<RingSection>, double), Seq<Complex>>().WithCapacity(128).WithAtomicGetOrAdd().Build();

    [JsonIgnore]
    public Seq<Point3d> Contour
        => s_contours.GetValue(this, static arch => new(() => arch.At(s_envelopes.GetOrAdd((arch.Shape, arch.Section, -arch.Stilt / arch.Length),
            static key => key.Section.Map(section => section.Outline(key.Floor)).IfNone(() => {
                Seq<Complex> line = key.Shape.Profile.Line.Sampled();
                Complex floor = new(0d, key.Floor);
                return key.Floor < 0d ? (Strokes.Foot + floor).Cons(line).Add(floor - Strokes.Foot) : line;
            }))))).Value;

    public Point3d At(Complex at) => Facing.PointAt(at.Real * Length, at.Imaginary * Length);

    public Seq<Point3d> At(Seq<Complex> points) {
        (Plane frame, double length) = (Facing, Length);
        return points.Map(point => frame.PointAt(point.Real * length, point.Imaginary * length)).Strict();
    }

    public double Widened(double depth) => 1d + Ring.Map(ring => ring.Splay(depth)).IfNone(0d) / Length;

    public Transform Deep(double depth, bool belowSpringing = false) {
        double widening = Widened(depth);
        Vector3d shift = Inward * depth + Span.Frame.XAxis * Ring.Map(ring => ring.Skew(depth)).IfNone(0d);
        return Transform.Translation(shift) * Transform.Scale(Facing, widening, belowSpringing ? 1d : widening, 1d);
    }

    public Func<Point3d, Point3d> AtDepth(double depth) {
        Plane frame = Facing;
        (Transform crown, Transform jamb) = (Deep(depth), Deep(depth, belowSpringing: true));
        return point => ((point - frame.Origin) * frame.YAxis < 0d ? jamb : crown) * point;
    }

    [JsonIgnore]
    public double Pier => Row.Pier.IfNone(() => 2d * Ring.Map(static ring => ring.Foot).IfNone(0d));

    [JsonIgnore]
    public int RowCapacity => int.Max(1, ArchRing.MaximumStones * ArchRing.MaximumStones /
        int.Max(int.Max(1, Shape.Profile.Arcs.Count), Ring.Map(ring => int.Clamp(ring.Count, 1, ArchRing.MaximumStones)
            + (Stilt > 0d ? 2 * ArchRing.MaximumStones : 0)).IfNone(1)));

    // --- [ACCEPTANCE]

    public Fin<Arch> Accepted(double tolerance = RhinoMath.ZeroTolerance)
        => from span in Fault.Unless(Length > tolerance && double.IsFinite(Rise), ArchReason.SpanClosed, Length)
           from springing in Fault.Unless(Stilt is >= 0d and < double.PositiveInfinity, ArchReason.SpringingSunk, Stilt)
           from wall in Fault.Unless(Wall.ForAll(static held => double.IsFinite(held.Top) && held.Depth is > 0d and < double.PositiveInfinity
               && held.CrestElevation.ForAll(double.IsFinite)),
               ArchReason.Degenerate, Wall)
           from pier in Fault.Unless(Pier is >= 0d and < double.PositiveInfinity, ArchReason.Degenerate, Pier)
           from ring in Ring.Traverse(held => Accepted(held, tolerance)).As()
           let accepted = Ring == ring ? this : this with { Ring = ring }
           from bays in accepted.Bays
           select accepted;

    private Fin<ArchRing> Accepted(ArchRing ring, double tolerance) {
        double thickest = Shape.Profile.Thickest * Length;
        return from width in Fault.Unless(ring.Crown > tolerance && ring.Crown <= thickest && ring.Foot <= thickest && double.IsFinite(ring.Foot),
                   ArchReason.HollowPassed, (ring.Crown, ring.Foot))
               from taper in Fault.Unless(ring.Taper >= 0.25, ArchReason.FootBreaks, ring.Foot)
               from camber in Fault.Unless(Shape.Type.Focus.IsNone || ring.Crown > double.Abs(Rise), ArchReason.CamberExposed, ring.Crown)
               from depth in Fault.Unless(ring.Depth > tolerance && double.IsFinite(ring.Depth), ArchReason.DepthClosed, ring.Depth)
               from jambs in Fault.Unless(1d + ring.Splay(ring.Depth) / Length is > 0d and < double.PositiveInfinity && double.IsFinite(ring.Skew(ring.Depth)),
                   ArchReason.JambsCross, ring.Depth)
               from count in Fault.Unless(ring.Count >= (ring.Keystone ? 3 : 1) && ring.Count <= ArchRing.MaximumStones,
                   ring.Keystone ? ArchReason.KeystoneAlone : ArchReason.StonesThin, ring.Count)
               from key in Fault.Unless(ring.KeyProjection is >= 0d and < double.PositiveInfinity && (!ring.Keystone || ring.KeyWidth is >= 0.5 and <= 2d),
                   ArchReason.KeystoneWide, (ring.KeyWidth, ring.KeyProjection))
               from slope in Fault.Unless(Shape.Type.Focus.IsNone || ring.Slope is > 0d and < double.Pi / 2d, ArchReason.AbutmentFlat, ring.Slope)
               from gap in Fault.Unless(ring.Joint is >= 0d and < double.PositiveInfinity, ArchReason.JointsWide, ring.Joint)
               from pier in Fault.Unless(Row.Bays is 1 || Pier >= 2d * ring.Foot, ArchReason.RingsOverlap, Pier)
               let section = SectionOf(ring)
               from beds in Fault.Unless(section.Stones.ForAll(stone => stone.To > stone.From), ArchReason.JointsWide, ring.Joint)
               select section.Ring.Projection == ring.Projection ? ring : ring with { Projection = section.Ring.Projection };
    }

    // --- [CHANGES]

    public Fin<Arch> Deepened(double depth)
        => Fault.Unless(double.IsFinite(depth) && double.Abs(depth) > RhinoMath.ZeroTolerance, ArchReason.DepthClosed, depth)
           .Bind(_ => (this with {
               OutwardDepth = OutwardDepth != (depth < 0d),
               Ring = Ring.Map(ring => ring with { Depth = double.Abs(depth) }),
           }).Accepted());

    public Fin<Arch> Rowed(ArchRow row) {
        Arch next = this with { Row = row };
        return Fault.Unless(row.Bays > 0, ArchReason.NoArch, row.Bays)
            .Bind(_ => Fault.Unless(row.Bays <= next.RowCapacity, ArchReason.TooManyBays, row.Bays)).Bind(valid => row.Rail.Match<Fin<Arch>>(
            Some: rail => from bays in rail.Bays(next.Pier, row.Bays)
                          from placed in Span.Along(bays[0])
                          select next with { Span = placed, Wall = placed.Frame.Equals(Span.Frame) ? Wall : None },
            None: () => next)).Bind(static held => held.Accepted());
    }

    public Fin<Arch> Moved(Transform motion) => motion.IsIdentity ? this :
        from frame in FrameChange.Of(Span.Frame, motion).MapFail(inner => Fault.Of(
            inner.FoldM(static leaf => Seq(leaf is Fault<RhinoReason> fault && fault.Reason == RhinoReason.Unsupported)).As().Exists(static unsupported => unsupported)
                ? ArchReason.ShapeChanged : ArchReason.Degenerate, motion, inner: inner))
        let scale = frame.Scale
        let through = double.Abs(scale.Z)
        from arcade in Fault.Unless(Row.Rail.IsNone || Row.Bays is 1 || (SameScale(scale.X, scale.Y) && SameScale(scale.X, through)),
            ArchReason.ShapeChanged, motion)
        from shape in Stretched(scale.Y / scale.X)
        from span in ArchSpan.Validated(motion * Span.Start, motion * Span.End, frame.Frame.ZAxis)
        from rail in Row.Rail.Traverse(held => held.Moved(motion)).As()
        from accepted in (this with {
            Span = span,
            Shape = shape,
            Stilt = Stilt * scale.Y,
            Ring = Ring.Map(ring => ring.Scaled(scale.X, scale.Y, through) with {
                LeftJamb = double.Atan2(double.Tan(ring.LeftJamb) * scale.X, through),
                RightJamb = double.Atan2(double.Tan(ring.RightJamb) * scale.X, through),
            }),
            Row = Row with { Pier = Row.Pier.Map(pier => pier * scale.X), Rail = rail },
            OutwardDepth = OutwardDepth != (scale.Z < 0d),
            Wall = None,
        }).Accepted()
        select accepted;

    private Fin<ArchShape> Stretched(double ratio) {
        ArchType type = Shape.Type;
        bool level = type == ArchType.Flat || (type == ArchType.CamberedJack && Shape.Rise is 0d);
        return SameScale(ratio, 1d) || (Ring.IsNone && level) ? Shape
            : Ring.IsNone && (type == ArchType.Elliptical || type == ArchType.Parabolic || type == ArchType.Semicircular)
                ? Conic(type == ArchType.Semicircular ? ArchType.Elliptical : type, Shape.Rise * ratio)
                : Fault.Of(ArchReason.ShapeChanged, ratio);
    }

    private Fin<ArchShape> Conic(ArchType type, double rise)
        => Fault.Unless(double.IsFinite(rise), ArchReason.ShapeChanged, rise)
            .Map(_ => new ArchShape(type, Shape.Crown, Shape.Lobes, rise))
            .Bind(stretched => Fault.Unless(SameScale(double.Abs(rise), stretched.Profile.Rise), ArchReason.ShapeChanged, rise).Map(_ => stretched));

    private static bool SameScale(double first, double second)
        => double.Abs(first - second) <= RhinoMath.ZeroTolerance * double.Max(first, second);

    // --- [DOCUMENTS]

    public static CustomObjectDefinition<Arch> Definition { get; } = new(
        DictionaryCodec.Json<Arch>(nameof(Arch), version: 2),
        static (conditions, arch) => IO.lift(() => arch.Accepted(conditions.Tolerances.Absolute)).Bind(accepted => ArchGeometry.Run(conditions, accepted)),
        static (arch, motion) => arch.Moved(motion)) {
        Shell = static geometry => geometry switch {
            Curve curve => new ArchCurveObject(curve),
            Brep brep => new ArchSolidObject(brep),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.ObjectType),
        },
        Accept = Some<Func<Conditions, Arch, Fin<Arch>>>(static (conditions, arch) => arch.Accepted(conditions.Tolerances.Absolute)),
        Parts = Some<Func<Conditions, Arch, IO<Seq<GeometryBase>>>>(static (conditions, arch) => arch.Ring.IsSome
            ? ArchGeometry.Run(conditions, arch).Map(static solid => Seq(solid))
            : ArchGeometry.Soffits(conditions, arch).Map(static row => row.Values.Map(static GeometryBase (curve) => curve).Strict())),
        Description = ("arch", "arches"),
    };
}
