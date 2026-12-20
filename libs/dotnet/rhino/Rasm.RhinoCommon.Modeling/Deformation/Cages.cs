using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CageAxis { R, S, T }

// --- [MODELS] --------------------------------------------------------------------------

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class CageDirection {
    public int Order { get; }

    public int PointCount { get; }

    public Seq<double> Knots { get; }

    [MethodShape]
    public static Fin<CageDirection> Validated(int order, int pointCount, Seq<double> knots = default)
        => TryCreate(order, pointCount, knots, out CageDirection? direction, out Fault<RhinoReason>? fault) ? direction : fault.Inner.IfNone(fault);

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref int order, ref int pointCount, ref Seq<double> knots) {
        knots = knots.Strict();
        validationError = Fault.Rejection(
            (Fault.Unless(order >= 2, RhinoReason.OutOfRange, (nameof(Order), order)),
                Fault.Unless(pointCount >= order, RhinoReason.OutOfRange, (nameof(PointCount), pointCount)),
                Fault.Unless(knots.IsEmpty || knots.Count == (long)order + pointCount - 2L, RhinoReason.Mismatched, (nameof(Knots), knots.Count)))
                .Apply(static (_, _, _) => unit).As(),
            RhinoReason.Invalid) ?? (knots.IsEmpty || (knots[order - 2] < knots[pointCount - 1] && knots.ForAll(RhinoMath.IsValidDouble)
                && knots.Zip(knots.Tail, static (a, b) => a <= b).ForAll(identity)) ? null : Fault.Of(RhinoReason.Invalid, knots));
    }
}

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
    internal unsafe rhino_localizer Lower(nint convex)
        => (Shape switch {
            LocalizerShape.Control => new rhino_localizer { kind = rhino_localizer_kind.control },
            LocalizerShape.Sphere { Center: var center } => new rhino_localizer { kind = rhino_localizer_kind.sphere, shape = new() { center = center } },
            LocalizerShape.Cylinder { Axis: var axis } => new rhino_localizer { kind = rhino_localizer_kind.cylinder, shape = new() { axis = axis } },
            LocalizerShape.Box { Bounds: var bounds } => new rhino_localizer { kind = rhino_localizer_kind.box, shape = new() { box = bounds } },
            LocalizerShape.HalfSpace { Origin: var origin, Normal: var normal } =>
                new rhino_localizer { kind = rhino_localizer_kind.plane, shape = new() { plane = new Plane(origin, normal) } },
            LocalizerShape.Convex { Sides: var sides } =>
                new rhino_localizer { kind = rhino_localizer_kind.convex, shape = new() { convex = new() { planes = (Plane*)convex, count = (nuint)sides.Count } } },
        }) with { support_distance = SupportDistance, falloff_distance = FalloffDistance };
}

public closed record CageControl {
    public sealed record Volume(CageDefinition Definition) : CageControl;

    public sealed record Curves(Curve Origin, Curve Target) : CageControl;

    public sealed record Surfaces(Surface Origin, Surface Target) : CageControl;

    public IO<MorphControl> Create(Seq<CageLocalizer> localizers = default) {
        Seq<GeometryBase> guides = this switch {
            Volume => [],
            Curves curves => [curves.Origin, curves.Target],
            Surfaces surfaces => [surfaces.Origin, surfaces.Target],
        };
        Seq<CageLocalizer> effective = this is Volume volume ? volume.Definition.Localizers + localizers : localizers;
        return Calls.OnGeometry(guides, Scopes.Acquired(this is Curves { Origin: var origin, Target: var target } && effective.IsEmpty
            ? (from nurbsOrigin in origin.Nurbs
               from nurbsTarget in target.Nurbs
               from control in Calls.Of(() => new MorphControl(nurbsOrigin, nurbsTarget))
               select control).Bracket()
            : IO.lift(() => CageDefinition.ValidatedLocalizers(effective).Bind(validated => Shaped(validated, guides)))));
    }

    private unsafe Fin<MorphControl> Shaped(Seq<CageLocalizer> localizers, Seq<GeometryBase> guides) {
        Plane[] sides = [.. localizers.Bind(static region => region.Shape is LocalizerShape.Convex convex ? convex.Sides : Seq<Plane>())];
        fixed (Plane* planes = sides) {
            Seq<nint> offsets = localizers.Scan((nint)planes, static (start, region) =>
                region.Shape is LocalizerShape.Convex convex ? start + (nint)convex.Sides.Count * sizeof(Plane) : start);
            return Native.Pinned<rhino_localizer, Fin<MorphControl>>(
                localizers.Zip(offsets, static (region, start) => region.Lower(start)).ToArray(),
                rows => Native.Geometry<MorphControl>(this, control => this switch {
                    Volume volume => volume.Definition.Lower(lowered => Created(
                        new() { kind = rhino_control_kind.cage, geometry = new() { cage = *(rhino_cage_definition*)lowered } }, (nint)rows, localizers.Count, control)),
                    Curves or Surfaces => Created(new() {
                        kind = this is Curves ? rhino_control_kind.curves : rhino_control_kind.surfaces,
                        geometry = new() {
                            pair = new() { origin = (void*)Interop.NativeGeometryConstPointer(guides[0]), target = (void*)Interop.NativeGeometryConstPointer(guides[1]) },
                        },
                    }, (nint)rows, localizers.Count, control),
                }, guides));
        }
    }

    private static unsafe rhino_status Created(rhino_control_definition definition, nint localizers, int count, nint* control)
        => ModelingNative.rhino_morph_control_create(&definition, (rhino_localizer*)localizers, (nuint)count, (void**)control);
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

    public Seq<CageLocalizer> Localizers { get; private init; }

    public bool HasRetainedLocalizers => !RetainedLocalizers.IsEmpty;

    private Seq<byte> RetainedLocalizers { get; init; }

    public static Fin<CageDefinition> From(Box reference, BezierVolume volume) {
        static Fin<CageDirection> Bezier(int degree) => CageDirection.Validated(degree + 1, degree + 1);

        return from box in Fault.Unless(reference.IsValid, RhinoReason.Invalid, reference)
               from r in Bezier(volume.UDegree)
               from s in Bezier(volume.VDegree)
               from t in Bezier(volume.WDegree)
               let frame = Transform.PlaneToPlane(Plane.WorldXY, reference.Plane)
                   * Transform.Translation(reference.X.T0, reference.Y.T0, reference.Z.T0)
                   * Transform.Scale(Plane.WorldXY, reference.X.Length, reference.Y.Length, reference.Z.Length)
               let points = from u in Enumerable.Range(0, r.PointCount)
                            from v in Enumerable.Range(0, s.PointCount)
                            from w in Enumerable.Range(0, t.PointCount)
                            select new ControlPoint(volume[u, v, w].ToPoint3d())
               from cage in Validated(frame, r, s, t, toSeq(points))
               select cage;
    }

    [MethodShape]
    public static Fin<CageDefinition> Validated(
        Transform unitToWorld, CageDirection r, CageDirection s, CageDirection t, Seq<ControlPoint> points = default, bool rational = false) {
        Int128 count = (Int128)r.PointCount * s.PointCount * t.PointCount;
        return (Fault.Unless(unitToWorld is { IsValid: true, IsAffine: true }, RhinoReason.Invalid, unitToWorld),
                Fault.Unless(count <= int.MaxValue / (Unsafe.SizeOf<ControlPoint>() / sizeof(double)), RhinoReason.OutOfRange, (r.PointCount, s.PointCount, t.PointCount)),
                Fault.Unless(points.IsEmpty || points.Count == count, RhinoReason.Mismatched, (nameof(Points), points.Count)),
                Fault.Unless(points.ForAll(static point
                    => point.Location.IsValid && point.Weight is not 0d && RhinoMath.IsValidDouble(point.Weight)), RhinoReason.Invalid, nameof(Points)),
                Knotted(points, Seq(r, s, t)))
            .Apply((_, _, _, _, _) => new CageDefinition(unitToWorld, r, s, t, points.Strict(), rational || points.Exists(static point => point.Weight is not 1d))).As();
    }

    private static Fin<Unit> Knotted(Seq<ControlPoint> points, Seq<CageDirection> directions)
        => directions.ForAll(static direction => direction.Knots.IsEmpty)
            ? unit
            : Calls.Each(directions, (direction, index)
                => Fault.Unless(!points.IsEmpty && !direction.Knots.IsEmpty, RhinoReason.Mismatched, ((CageAxis)index, nameof(CageDirection.Knots))))
                .Map(static _ => unit);

    internal static Fin<Seq<CageLocalizer>> ValidatedLocalizers(Seq<CageLocalizer> localizers)
        => Calls.Each(localizers, static (region, index) => Fault.Unless(
                region.SupportDistance >= 0d && region.FalloffDistance > 0d && RhinoMath.IsValidDouble(region.SupportDistance + region.FalloffDistance),
                RhinoReason.OutOfRange, region, index).Map(_ => region));

    public Fin<CageDefinition> WithLocalizers(Seq<CageLocalizer> localizers)
        => ValidatedLocalizers(localizers).Map(validated => this with { Localizers = validated, RetainedLocalizers = [] });

    public Fin<CageDefinition> WithAddedLocalizers(Seq<CageLocalizer> localizers)
        => ValidatedLocalizers(localizers).Map(validated => this with { Localizers = Localizers + validated });

    public CageDefinition WithoutLocalizers() => this with { Localizers = [], RetainedLocalizers = [] };

    // --- [GEOMETRY]

    public static unsafe IO<CageDefinition> Read(GeometryBase cage)
        => Calls.OnGeometry([cage],
            (from definition in Lattice(cage.ObjectType, (points, knots) => found =>
                 ModelingNative.rhino_cage_read((void*)Interop.NativeGeometryConstPointer(cage), found, (void*)points, (void*)knots, localizers: null), [cage])
             from retained in use(static () => new SimpleArrayByte())
             from decoded in IO.lift(() => Native.Rows<rhino_localizer, Fin<CageLocalizer>>(cage.ObjectType,
                 static lowered => Conversions.Known(lowered.kind).Bind(Fin<CageLocalizer> (kind) => kind switch {
                     rhino_localizer_kind.sphere => new CageLocalizer(new LocalizerShape.Sphere(lowered.shape.center), lowered.support_distance, lowered.falloff_distance),
                     rhino_localizer_kind.cylinder => new CageLocalizer(new LocalizerShape.Cylinder(lowered.shape.axis), lowered.support_distance, lowered.falloff_distance),
                     rhino_localizer_kind.plane => new CageLocalizer(
                         new LocalizerShape.HalfSpace(lowered.shape.plane.Origin, lowered.shape.plane.ZAxis), lowered.support_distance, lowered.falloff_distance),
                     rhino_localizer_kind.control or rhino_localizer_kind.box or rhino_localizer_kind.convex => Fault.Of(RhinoReason.Unsupported, kind),
                 }),
                 rows => ModelingNative.rhino_cage_localizers_read((void*)Interop.NativeGeometryConstPointer(cage), *rows, (void*)retained.NonConstPointer()), cage, retained)
                 .Bind(static rows => rows.Traverse(identity).As()))
             select definition with { Localizers = decoded, RetainedLocalizers = toSeq(retained.ToArray()) }).Bracket());

    public unsafe IO<CageDefinition> Refine(CageAxis axis, double knot, int multiplicity = 1)
        => Lattice(this, (points, knots) => found => Lower(definition =>
                ModelingNative.rhino_cage_refine((rhino_cage_definition*)definition, (int)axis, knot, multiplicity, found, (void*)points, (void*)knots)), [])
            .Map(refined => refined with { Localizers = Localizers, RetainedLocalizers = RetainedLocalizers });

    public unsafe IO<NurbsSurface> Section(CageAxis axis, double parameter)
        => IO.lift(() => Native.Geometry<NurbsSurface>(this, surface => Lower(definition =>
            ModelingNative.rhino_cage_section_create((rhino_cage_definition*)definition, (int)axis, parameter, (void**)surface))));

    // --- [MARSHALING]

    private static IO<CageDefinition> Lattice(object subject, Func<nint, nint, NativeEntry<rhino_cage>> read, Seq<GeometryBase> held)
        => Calls.OnGeometry(held,
            (from points in use(static () => new SimpleArrayDouble())
             from knots in use(static () => new SimpleArrayDouble())
             from dimensions in IO.lift(()
                 => Native.Value(subject, read(points.NonConstPointer(), knots.NonConstPointer()), held, points, knots))
             from raised in IO.lift(() => Raised(dimensions, points.ToArray(), knots.ToArray()))
             select raised).Bracket());

    private static Fin<CageDefinition> Raised(rhino_cage dimensions, double[] points, double[] knots) {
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

    internal unsafe rhino_status Lower(Func<nint, rhino_status> entry) {
        rhino_cage dimensions = new() { unit_to_world = UnitToWorld, rational = Rational };
        (dimensions.order[0], dimensions.order[1], dimensions.order[2]) = (R.Order, S.Order, T.Order);
        (dimensions.cv_count[0], dimensions.cv_count[1], dimensions.cv_count[2]) = (R.PointCount, S.PointCount, T.PointCount);
        ReadOnlySpan<double> coordinates = MemoryMarshal.Cast<ControlPoint, double>(Points.AsSpan());
        ReadOnlySpan<double> knots = [.. R.Knots, .. S.Knots, .. T.Knots];
        fixed (double* first = coordinates)
        fixed (double* parameters = knots)
        fixed (byte* archive = RetainedLocalizers.AsSpan()) {
            rhino_cage_definition definition = new() {
                dimensions = dimensions,
                homogeneous_points = first,
                coordinate_count = (nuint)coordinates.Length,
                knots = parameters,
                knot_count = (nuint)knots.Length,
                localizers = archive,
                localizer_size = (nuint)RetainedLocalizers.Count,
            };
            return entry((nint)(&definition));
        }
    }
}
