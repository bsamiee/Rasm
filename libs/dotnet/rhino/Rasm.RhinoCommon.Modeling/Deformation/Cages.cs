using System.ComponentModel.DataAnnotations;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CageAxis { R, S, T }

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class CageDirection {
    public int Order { get; }

    public int PointCount { get; }

    public Seq<double> Knots { get; }

    [MethodShape]
    public static Fin<CageDirection> Validated(int order, int pointCount, Seq<double> knots = default)
        => (Fault.Unless(order >= 2, RhinoReason.OutOfRange, (nameof(Order), order)),
            Fault.Unless(pointCount >= order, RhinoReason.OutOfRange, (nameof(PointCount), pointCount)),
            Fault.Unless(knots.IsEmpty || knots.Count == (long)order + pointCount - 2L, RhinoReason.Mismatched, (nameof(Knots), knots.Count)))
            .Apply((_, _, _) => new CageDirection(order, pointCount, knots)).As();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LocalizerShape {
    public sealed record Control : LocalizerShape;

    public sealed record Sphere(Point3d Center) : LocalizerShape;

    public sealed record Cylinder(Line Axis) : LocalizerShape;

    public sealed record Box(BoundingBox Bounds) : LocalizerShape;

    public sealed record HalfSpace(Point3d Origin, Vector3d Normal) : LocalizerShape;

    public sealed record Convex(Seq<Plane> Sides) : LocalizerShape;
}

public sealed record CageLocalizer(
    LocalizerShape Shape,
    [property: Range(0d, double.MaxValue)] double SupportDistance,
    [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double FalloffDistance) {
    internal unsafe rasm_rhino_localizer Lower(nint convex)
        => (Shape switch {
            LocalizerShape.Control => new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.control },
            LocalizerShape.Sphere { Center: var center } => new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.sphere, shape = new() { center = center } },
            LocalizerShape.Cylinder { Axis: var axis } => new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.cylinder, shape = new() { axis = axis } },
            LocalizerShape.Box { Bounds: var bounds } => new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.box, shape = new() { box = bounds } },
            LocalizerShape.HalfSpace { Origin: var origin, Normal: var normal } =>
                new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.plane, shape = new() { plane = new Plane(origin, normal) } },
            LocalizerShape.Convex { Sides: var sides } =>
                new rasm_rhino_localizer { kind = rasm_rhino_localizer_kind.convex, shape = new() { convex = new() { planes = (Plane*)convex, count = (nuint)sides.Count } } },
        }) with { support_distance = SupportDistance, falloff_distance = FalloffDistance };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record CageControl {
    public sealed record Volume(CageDefinition Definition) : CageControl;

    public sealed record Curves(NurbsCurve Origin, NurbsCurve Target) : CageControl;

    public sealed record Surfaces(Surface Origin, Surface Target) : CageControl;

    private (rasm_rhino_control_kind Kind, Seq<GeometryBase> Pair) Lowered
        => this switch {
            Volume => (rasm_rhino_control_kind.cage, []),
            Curves curves => (rasm_rhino_control_kind.curves, [curves.Origin, curves.Target]),
            Surfaces surfaces => (rasm_rhino_control_kind.surfaces, [surfaces.Origin, surfaces.Target]),
        };

    public IO<MorphControl> Create(Seq<CageLocalizer> localizers = default)
        => Products.Acquired(this switch {
            Curves curves when localizers.IsEmpty => Products.Of(() => new MorphControl(curves.Origin, curves.Target)),
            Volume or Curves or Surfaces => Products.OnGeometry(Lowered.Pair, IO.lift(() => Shaped(localizers))),
        });

    private unsafe Fin<MorphControl> Shaped(Seq<CageLocalizer> localizers) {
        Seq<Seq<Plane>> regions = localizers.Map(static localizer => localizer.Shape switch {
            LocalizerShape.Convex { Sides: var sides } => sides,
            LocalizerShape.Control or LocalizerShape.Sphere or LocalizerShape.Cylinder or LocalizerShape.Box or LocalizerShape.HalfSpace => [],
        }).Strict();
        Plane[] sides = [.. regions.Flatten()];
        (rasm_rhino_control_kind kind, Seq<GeometryBase> pair) = Lowered;
        fixed (Plane* planes = sides) {
            rasm_rhino_localizer[] rows = [.. localizers.Zip(regions.Scan((nint)planes, static (start, region) => start + region.Count * sizeof(Plane)))
                .Map(static row => row.First.Lower(row.Second))];
            fixed (rasm_rhino_localizer* first = rows) {
                nint held = (nint)first;
                return Native.Geometry<MorphControl>(this, control => this switch {
                    Volume { Definition: var definition } => definition.Lower(lowered => Created(
                        new() { kind = kind, geometry = new() { cage = *(rasm_rhino_cage_definition*)lowered } }, held, rows.Length, control)),
                    Curves or Surfaces => Created(new() {
                        kind = kind,
                        geometry = new() {
                            pair = new() { origin = (void*)Interop.NativeGeometryConstPointer(pair[0]), target = (void*)Interop.NativeGeometryConstPointer(pair[1]) },
                        },
                    }, held, rows.Length, control),
                }, pair);
            }
        }
    }

    private static unsafe rasm_rhino_status Created(rasm_rhino_control_definition definition, nint localizers, int count, nint* control)
        => ModelingNative.rasm_rhino_morph_control_create(&definition, (rasm_rhino_localizer*)localizers, (nuint)count, (void**)control);
}

public sealed record CageDefinition {
    private CageDefinition(Transform unitToWorld, CageDirection r, CageDirection s, CageDirection t, Seq<ControlPoint> points, bool rational)
        => (UnitToWorld, R, S, T, Points, Rational) = (unitToWorld, r, s, t, points, rational);

    // --- [STATE]

    public Transform UnitToWorld { get; }

    public Seq<Point3d> Corners => toSeq(new BoundingBox(Point3d.Origin, new Point3d(1d, 1d, 1d)).GetCorners()).Map(corner => UnitToWorld * corner).Strict();

    public CageDirection R { get; }

    public CageDirection S { get; }

    public CageDirection T { get; }

    public Seq<ControlPoint> Points { get; }

    public bool Rational { get; }

    private Seq<byte> Localizers { get; init; } = [];

    [MethodShape]
    public static Fin<CageDefinition> Validated(
        Transform unitToWorld, CageDirection r, CageDirection s, CageDirection t, Seq<ControlPoint> points = default, bool rational = false)
        => (Fault.Unless(unitToWorld is { IsValid: true, IsAffine: true }, RhinoReason.Invalid, unitToWorld),
            Fault.Unless(points.IsEmpty || points.Count == (long)r.PointCount * s.PointCount * t.PointCount, RhinoReason.Mismatched, (nameof(Points), points.Count)),
            Knotted(points, Seq(r, s, t)))
            .Apply((_, _, _) => new CageDefinition(unitToWorld, r, s, t, points, rational)).As();

    private static Fin<Unit> Knotted(Seq<ControlPoint> points, Seq<CageDirection> directions)
        => directions.ForAll(static direction => direction.Knots.IsEmpty)
            ? unit
            : Products.Each(directions, (direction, index) => Fault.Unless(!points.IsEmpty && !direction.Knots.IsEmpty, RhinoReason.Mismatched, ((CageAxis)index, nameof(CageDirection.Knots))))
                .Map(static _ => unit);

    public CageDefinition WithoutLocalizers() => this with { Localizers = [] };

    // --- [GEOMETRY]

    public static unsafe IO<CageDefinition> Read(GeometryBase cage)
        => Lattice(cage.ObjectType, (points, knots, localizers) => found =>
            ModelingNative.rasm_rhino_cage_read((void*)Interop.NativeGeometryConstPointer(cage), found, (void*)points, (void*)knots, (void*)localizers), [cage]);

    public unsafe IO<CageDefinition> Refine(CageAxis axis, double knot, int multiplicity = 1)
        => Lattice(this, (points, knots, _) => found => Lower(definition =>
                ModelingNative.rasm_rhino_cage_refine((rasm_rhino_cage_definition*)definition, (int)axis, knot, multiplicity, found, (void*)points, (void*)knots)), [])
            .Map(refined => refined with { Localizers = Localizers });

    public unsafe IO<NurbsSurface> Section(CageAxis axis, double parameter)
        => IO.lift(() => Native.Geometry<NurbsSurface>(this, surface => Lower(definition =>
            ModelingNative.rasm_rhino_cage_section_create((rasm_rhino_cage_definition*)definition, (int)axis, parameter, (void**)surface))));

    // --- [MARSHALING]

    private static IO<CageDefinition> Lattice(object subject, Func<nint, nint, nint, NativeEntry<rasm_rhino_cage>> read, Seq<GeometryBase> held)
        => Products.OnGeometry(held,
            (from points in use(static () => new SimpleArrayDouble())
             from knots in use(static () => new SimpleArrayDouble())
             from localizers in use(static () => new SimpleArrayByte())
             from dimensions in IO.lift(() => Native.Value(subject, read(points.NonConstPointer(), knots.NonConstPointer(), localizers.NonConstPointer()), held, points, knots, localizers))
             from raised in IO.lift(() => Raised(dimensions, points.ToArray(), knots.ToArray()))
             select raised with { Localizers = toSeq(localizers.ToArray()) }).Bracket());

    private static Fin<CageDefinition> Raised(rasm_rhino_cage dimensions, double[] points, double[] knots) {
        int s = dimensions.order[0] + dimensions.cv_count[0] - 2;
        int t = s + dimensions.order[1] + dimensions.cv_count[1] - 2;
        Transform unitToWorld = dimensions.unit_to_world;
        bool rational = dimensions.rational;
        return (CageDirection.Validated(dimensions.order[0], dimensions.cv_count[0], toSeq(knots[..s])),
                CageDirection.Validated(dimensions.order[1], dimensions.cv_count[1], toSeq(knots[s..t])),
                CageDirection.Validated(dimensions.order[2], dimensions.cv_count[2], toSeq(knots[t..])))
            .Apply(static (first, second, third) => (R: first, S: second, T: third)).As()
            .Bind(axes => Validated(unitToWorld, axes.R, axes.S, axes.T, toSeq(MemoryMarshal.Cast<double, ControlPoint>(points).ToArray()), rational));
    }

    internal unsafe rasm_rhino_status Lower(Func<nint, rasm_rhino_status> entry) {
        rasm_rhino_cage dimensions = new() { unit_to_world = UnitToWorld, rational = Rational };
        (dimensions.order[0], dimensions.order[1], dimensions.order[2]) = (R.Order, S.Order, T.Order);
        (dimensions.cv_count[0], dimensions.cv_count[1], dimensions.cv_count[2]) = (R.PointCount, S.PointCount, T.PointCount);
        ReadOnlySpan<double> coordinates = MemoryMarshal.Cast<ControlPoint, double>(Points.AsSpan());
        ReadOnlySpan<double> knots = [.. R.Knots, .. S.Knots, .. T.Knots];
        fixed (double* first = coordinates)
        fixed (double* parameters = knots)
        fixed (byte* archive = Localizers.AsSpan()) {
            rasm_rhino_cage_definition definition = new() {
                dimensions = dimensions,
                homogeneous_points = first,
                coordinate_count = (nuint)coordinates.Length,
                knots = parameters,
                knot_count = (nuint)knots.Length,
                localizers = archive,
                localizer_size = (nuint)Localizers.Count,
            };
            return entry((nint)(&definition));
        }
    }
}
