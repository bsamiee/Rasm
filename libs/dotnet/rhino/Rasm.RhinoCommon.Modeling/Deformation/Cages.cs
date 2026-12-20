using System.ComponentModel.DataAnnotations;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.DocObjects;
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

    public Interval Domain => Knots.IsEmpty ? new Interval(0d, 1d) : new Interval(Knots[Order - 2], Knots[PointCount - 1]);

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

public readonly union LocalizerShape(LocalizerShape.Control, Point3d, Line, BoundingBox, Plane, Seq<Plane>) {
    public sealed record Control;

    internal Seq<Plane> Sides => this is Seq<Plane> sides ? sides : [];
}

public sealed record CageLocalizer(
    LocalizerShape Shape,
    [property: Range(0d, double.MaxValue)] double SupportDistance,
    [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double FalloffDistance) {
    internal static unsafe Fin<Seq<CageLocalizer>> Read(MorphControl control)
        => Native.Rows<rhino_localizer, Fin<CageLocalizer>>(control.ObjectType,
            static row => Conversions.Known(row.kind).Bind(Fin<CageLocalizer> (kind) => kind switch {
                rhino_localizer_kind.sphere => new CageLocalizer(row.shape.center, row.support_distance, row.falloff_distance),
                rhino_localizer_kind.cylinder => new CageLocalizer(row.shape.axis, row.support_distance, row.falloff_distance),
                rhino_localizer_kind.plane => new CageLocalizer(row.shape.plane, row.support_distance, row.falloff_distance),
                rhino_localizer_kind.control or rhino_localizer_kind.box or rhino_localizer_kind.convex => Fault.Of(RhinoReason.Unsupported, kind),
            }),
            rows => ModelingNative.rhino_cage_localizers_read((void*)Interop.NativeGeometryConstPointer(control), *rows, retained: null), control)
            .Bind(static rows => rows.Traverse(identity).As());

    internal unsafe rhino_localizer Lower(nint convex)
        => (Shape switch {
            LocalizerShape.Control => new rhino_localizer { kind = rhino_localizer_kind.control },
            Point3d center => new rhino_localizer { kind = rhino_localizer_kind.sphere, shape = new() { center = center } },
            Line axis => new rhino_localizer { kind = rhino_localizer_kind.cylinder, shape = new() { axis = axis } },
            BoundingBox bounds => new rhino_localizer { kind = rhino_localizer_kind.box, shape = new() { box = bounds } },
            Plane plane => new rhino_localizer { kind = rhino_localizer_kind.plane, shape = new() { plane = plane } },
            Seq<Plane> sides => new rhino_localizer { kind = rhino_localizer_kind.convex, shape = new() { convex = new() { planes = (Plane*)convex, count = (nuint)sides.Count } } },
        }) with { support_distance = SupportDistance, falloff_distance = FalloffDistance };
}

public readonly union CageReference(Interval, (Interval U, Interval V), Transform);

public sealed record CageSettings(CageReference Reference, double Tolerance) {
    public bool QuickPreview { get; init; }
    public bool PreserveStructure { get; init; }
    public Seq<CageLocalizer> Localizers { get; internal init; }
    internal (int Version, uint OpenNurbs, Seq<byte> Data) Archive { get; init; }

    public bool HasRetainedLocalizers => !Archive.Data.IsEmpty;

    public CageSettings WithoutLocalizers() => this with { Archive = default, Localizers = [] };

    internal static Fin<CageSettings> Raised(rhino_control_state state, Seq<byte> archive, Seq<CageLocalizer> localizers)
        => Conversions.Known(state.kind).Bind(Fin<CageReference> (kind) => kind switch {
            rhino_control_kind.unset => Fault.Of(RhinoReason.Invalid, kind),
            rhino_control_kind.curves => new CageReference(state.reference.curve_domain),
            rhino_control_kind.surfaces => new CageReference((state.reference.surface_domains[0], state.reference.surface_domains[1])),
            rhino_control_kind.cage => new CageReference(state.reference.world_to_parameter),
        }).Map(reference => new CageSettings(reference, state.settings.tolerance) {
            QuickPreview = state.settings.quick_preview, PreserveStructure = state.settings.preserve_structure,
            Localizers = localizers, Archive = (state.archive_version, state.archive_opennurbs, archive),
        });

    internal unsafe rhino_status Create(rhino_control_definition definition, nint localizers, int count, nint* control) {
        rhino_control_state state = Reference switch {
            Interval domain => new() { kind = rhino_control_kind.curves, reference = new() { curve_domain = domain } },
            ValueTuple<Interval, Interval>(var u, var v) => SurfaceDomains(u, v),
            Transform map => new() { kind = rhino_control_kind.cage, reference = new() { world_to_parameter = map } },
            null => default,
        };
        state.settings = new() { tolerance = Tolerance, quick_preview = QuickPreview, preserve_structure = PreserveStructure };
        fixed (byte* bytes = Archive.Data.AsSpan()) {
            rhino_archive archive = new() { data = bytes, count = (nuint)Archive.Data.Count, version = Archive.Version, opennurbs = Archive.OpenNurbs };
            return state.kind == definition.kind ? ModelingNative.rhino_morph_control_create_with_state(&definition, &state, HasRetainedLocalizers ? &archive : null,
                (rhino_localizer*)localizers, (nuint)count, (void**)control) : rhino_status.mismatched;
        }

        static rhino_control_state SurfaceDomains(Interval u, Interval v) {
            rhino_control_state surface = new() { kind = rhino_control_kind.surfaces };
            (surface.reference.surface_domains[0], surface.reference.surface_domains[1]) = (u, v);
            return surface;
        }
    }
}

public sealed record CageState : Shapes {
    internal CageState(CageControl control, CageSettings settings) => (Control, Settings) = (control, settings);

    public CageControl Control { get; }
    public CageSettings Settings { get; init; }

    public override Seq<GeometryBase> Geometry => Control.Guides;

    public IO<MorphControl> Create(params Seq<CageLocalizer> additions) => Control.Create(additions, Settings);
}

public readonly union CageControl(CageDefinition, (Curve Origin, Curve Target), (Surface Origin, Surface Target)) {
    internal Seq<GeometryBase> Guides => this switch {
        ValueTuple<Curve, Curve>(var origin, var target) => [origin, target],
        ValueTuple<Surface, Surface>(var origin, var target) => [origin, target],
        CageDefinition or null => [],
    };

    public IO<MorphControl> Create(Seq<CageLocalizer> localizers = default, Option<CageSettings> settings = default)
        => this switch {
            CageDefinition volume => Shaped(this, volume.Additions + localizers, settings | volume.Settings),
            ValueTuple<Curve, Curve>(var origin, var target) when localizers.IsEmpty && settings.IsNone => Calls.OnGeometry([origin, target],
                Scopes.Acquired((from source in origin.Nurbs
                                 from destination in target.Nurbs
                                 from control in Calls.Of(() => new MorphControl(source, destination))
                                 select control).Bracket())),
            ValueTuple<Curve, Curve> or ValueTuple<Surface, Surface> => Shaped(this, localizers, settings),
            null => IO.fail<MorphControl>(Fault.Of(RhinoReason.Missing, nameof(CageControl))),
        };

    public static unsafe IO<CageState> Read(MorphControl control)
        => Calls.OnGeometry([control],
            (from guides in use(static () => new SimpleArrayGeometryPointer())
             from archive in use(static () => new SimpleArrayByte())
             from result in (
                 from read in Scopes.Captured(() => (
                     State: Native.Value<rhino_control_state>(control.ObjectType, state => ModelingNative.rhino_morph_control_read(
                         (void*)Interop.NativeGeometryConstPointer(control), state, (void*)guides.NonConstPointer(), (void*)archive.NonConstPointer()), control, guides, archive),
                     Guides: guides.ToNonConstArray()), static answer => answer.Guides)
                 from state in IO.lift(read.State)
                 from held in Calls.Many(() => read.Guides, minimum: 0)
                 from localizers in IO.lift(() => CageLocalizer.Read(control))
                 from settings in IO.lift(CageSettings.Raised(state, toSeq(archive.ToArray()), localizers))
                 from source in (state.kind, held) switch {
                     (rhino_control_kind.curves, [NurbsCurve origin, NurbsCurve target]) => IO.pure(new CageControl((origin, target))),
                     (rhino_control_kind.surfaces, [NurbsSurface origin, NurbsSurface target]) => IO.pure(new CageControl((origin, target))),
                     (rhino_control_kind.cage, []) => CageDefinition.Lattice(control, settings).Map(static volume => new CageControl(volume)),
                     _ => IO.fail<CageControl>(Fault.Of(RhinoReason.Mismatched, (state.kind, held.Count))),
                 }
                 select new CageState(source, settings)).BracketFail()
             select result).Bracket());

    private static IO<MorphControl> Shaped(CageControl source, Seq<CageLocalizer> localizers, Option<CageSettings> settings) {
        Seq<GeometryBase> guides = source.Guides;
        return Calls.OnGeometry(guides, Scopes.Acquired(IO.lift(() => CageDefinition.ValidatedLocalizers(localizers).Bind(rows => Built(source, guides, rows, settings)))));
    }

    private static unsafe Fin<MorphControl> Built(CageControl source, Seq<GeometryBase> guides, Seq<CageLocalizer> localizers, Option<CageSettings> settings) {
        Plane[] sides = [.. localizers.Bind(static region => region.Shape.Sides)];
        fixed (Plane* planes = sides) {
            Seq<nint> offsets = localizers.Scan((nint)planes, static (start, region) => start + (nint)region.Shape.Sides.Count * sizeof(Plane));
            return Native.Pinned<rhino_localizer, Fin<MorphControl>>(
                localizers.Zip(offsets, static (region, start) => region.Lower(start)).ToArray(),
                rows => Native.Geometry<MorphControl>(source, control => source switch {
                    CageDefinition volume => volume.Lower(lowered => Created(
                        new() { kind = rhino_control_kind.cage, geometry = new() { cage = *(rhino_cage_definition*)lowered } }, (nint)rows, localizers.Count, control, settings)),
                    ValueTuple<Curve, Curve> or ValueTuple<Surface, Surface> => Created(new() {
                        kind = source is ValueTuple<Curve, Curve> ? rhino_control_kind.curves : rhino_control_kind.surfaces,
                        geometry = new() {
                            pair = new() { origin = (void*)Interop.NativeGeometryConstPointer(guides[0]), target = (void*)Interop.NativeGeometryConstPointer(guides[1]) },
                        },
                    }, (nint)rows, localizers.Count, control, settings),
                }, guides));
        }
    }

    private static unsafe rhino_status Created(rhino_control_definition definition, nint localizers, int count, nint* control, Option<CageSettings> settings)
        => settings.ValueUnsafe() is { } state ? state.Create(definition, localizers, count, control)
            : ModelingNative.rhino_morph_control_create(&definition, (rhino_localizer*)localizers, (nuint)count, (void**)control);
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

    public Option<CageSettings> Settings { get; private init; }

    public Seq<CageLocalizer> Localizers => Settings.ToSeq().Bind(static state => state.Localizers) + Additions;

    public bool HasRetainedLocalizers => Settings.Exists(static state => state.HasRetainedLocalizers);

    internal Seq<CageLocalizer> Additions { get; private init; }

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
                Fault.Unless(count <= int.MaxValue / Vector256<double>.Count, RhinoReason.OutOfRange, (r.PointCount, s.PointCount, t.PointCount)),
                Fault.Unless(points.IsEmpty || points.Count == count, RhinoReason.Mismatched, (nameof(Points), points.Count)),
                Fault.Unless(points.ForAll(ControlChange.Valid), RhinoReason.Invalid, nameof(Points)),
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
        => Calls.Each(localizers, static (region, index) => Fault.Ensure(region, static held =>
            held.Shape is not null && held.SupportDistance >= 0d && held.FalloffDistance > 0d && RhinoMath.IsValidDouble(held.SupportDistance + held.FalloffDistance),
            RhinoReason.OutOfRange, index));

    public Fin<CageDefinition> WithLocalizers(Seq<CageLocalizer> localizers)
        => WithoutLocalizers().WithAddedLocalizers(localizers);

    public Fin<CageDefinition> WithAddedLocalizers(Seq<CageLocalizer> localizers)
        => ValidatedLocalizers(localizers).Map(validated => this with { Additions = Additions + validated });

    public CageDefinition WithoutLocalizers() => this with { Additions = [], Settings = Settings.Map(static state => state.WithoutLocalizers()) };

    // --- [GEOMETRY]

    public unsafe IO<T> WithLattice<T>(Func<nint, Fin<T>> use)
        => Scopes.Acquired(IO.lift(() => Native.Value<nint>(this, cage => Lower(definition =>
                ModelingNative.rhino_cage_create((rhino_cage_definition*)definition, (void**)cage)))
            .Bind(address => Fault.Ensure(address, static pointer => pointer != 0, RhinoReason.Missing))),
            static address => IO.lift(() => ModelingNative.rhino_cage_destroy((void*)address)))
            .Bind(address => IO.lift(() => use(address))).Bracket();

    public IO<Guid> Set(RhinoDoc doc, Option<Guid> replace = default, Option<ObjectAttributes> attributes = default)
        => Cages.SetLattice(doc, WithLattice<Guid>, replace, attributes);

    public Fin<int> Index(int r, int s, int t)
        => (Conversions.Within(r, R.PointCount), Conversions.Within(s, S.PointCount), Conversions.Within(t, T.PointCount))
            .Apply((_, _, _) => (r * S.PointCount + s) * T.PointCount + t).As();

    public IO<CageDefinition> Materialized => !Points.IsEmpty
        ? IO.pure(this)
        : WithLattice(address => ReadLattice(this, address, []).Map(grid =>
            new CageDefinition(UnitToWorld, grid.R, grid.S, grid.T, grid.Points, Rational) { Settings = Settings, Additions = Additions }));

    public IO<CageDefinition> Edited(params Seq<((int R, int S, int T) At, ControlChange Change)> changes)
        => changes.IsEmpty ? IO.pure(this) :
            from indexed in IO.lift(() => Calls.Each(changes, (row, index) => Index(row.At.R, row.At.S, row.At.T)
                .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, row.At, index)).Map(at => (At: at, row.Change))))
            from grid in Materialized
            from prepared in IO.lift(ControlChange.Prepared(indexed, index => grid.Points[index]))
            let updates = toHashMap(prepared)
            let points = grid.Points.Map((point, index) => updates.Find(index).IfNone(point)).Strict()
            select new CageDefinition(UnitToWorld, grid.R, grid.S, grid.T, points, Rational || prepared.Exists(static row => row.Point.Weight is not 1d)) {
                Settings = Settings, Additions = Additions,
            };

    public static IO<CageDefinition> Read(GeometryBase cage)
        => cage is MorphControl control
            ? Scopes.Acquired(CageControl.Read(control)).Bind(static state => state.Control is CageDefinition volume
                ? IO.pure(volume)
                : IO.fail<CageDefinition>(Fault.Of(RhinoReason.Mismatched, state.Settings.Reference))).Bracket()
            : Calls.OnGeometry([cage], Lattice(cage));

    internal static IO<CageDefinition> Lattice(GeometryBase cage, Option<CageSettings> settings = default)
        => IO.lift(() => ReadLattice(cage, Interop.NativeGeometryConstPointer(cage), [cage]))
            .Map(definition => definition with { Settings = settings });

    public unsafe IO<CageDefinition> Refine(CageAxis axis, double knot, int multiplicity = 1)
        => IO.lift(() => Lattice(this, (points, knots) => found => Lower(definition =>
                ModelingNative.rhino_cage_refine((rhino_cage_definition*)definition, (int)axis, knot, multiplicity, found, (void*)points, (void*)knots)), []))
            .Map(refined => refined with { Settings = Settings, Additions = Additions });

    public unsafe IO<NurbsSurface> Section(CageAxis axis, double parameter)
        => IO.lift(() => Native.Geometry<NurbsSurface>(this, surface => Lower(definition =>
            ModelingNative.rhino_cage_section_create((rhino_cage_definition*)definition, (int)axis, parameter, (void**)surface))));

    // --- [MARSHALING]

    private static unsafe Fin<CageDefinition> ReadLattice(object subject, nint address, Seq<GeometryBase> held)
        => Lattice(subject, (points, knots) => found => ModelingNative.rhino_cage_read((void*)address, found, (void*)points, (void*)knots, localizers: null), held);

    private static Fin<CageDefinition> Lattice(object subject, Func<nint, nint, NativeEntry<rhino_cage>> read, Seq<GeometryBase> held) {
        using SimpleArrayDouble points = new();
        using SimpleArrayDouble knots = new();
        return Native.Value(subject, read(points.NonConstPointer(), knots.NonConstPointer()), held, points, knots)
            .Bind(dimensions => Raised(dimensions, points.ToArray(), knots.ToArray()));
    }

    private static Fin<CageDefinition> Raised(rhino_cage dimensions, double[] points, double[] knots) {
        int s = dimensions.order[0] + dimensions.cv_count[0] - 2;
        int t = s + dimensions.order[1] + dimensions.cv_count[1] - 2;
        Transform unitToWorld = dimensions.unit_to_world;
        bool rational = dimensions.rational;
        return (CageDirection.Validated(dimensions.order[0], dimensions.cv_count[0], toSeq(knots[..s])),
                CageDirection.Validated(dimensions.order[1], dimensions.cv_count[1], toSeq(knots[s..t])),
                CageDirection.Validated(dimensions.order[2], dimensions.cv_count[2], toSeq(knots[t..])))
            .Apply(static (first, second, third) => (R: first, S: second, T: third)).As()
            .Bind(axes => Validated(unitToWorld, axes.R, axes.S, axes.T, toSeq(Enumerable.Range(0, points.Length / Vector256<double>.Count)
                .Select(index => {
                    int start = index * Vector256<double>.Count;
                    return new ControlPoint(points[start], points[start + 1], points[start + 2], points[start + 3]);
                })), rational));
    }

    internal unsafe rhino_status Lower(Func<nint, rhino_status> entry) {
        rhino_cage dimensions = new() { unit_to_world = UnitToWorld, rational = Rational };
        (dimensions.order[0], dimensions.order[1], dimensions.order[2]) = (R.Order, S.Order, T.Order);
        (dimensions.cv_count[0], dimensions.cv_count[1], dimensions.cv_count[2]) = (R.PointCount, S.PointCount, T.PointCount);
        Vector256<double>[] rows = [.. Points.AsEnumerable().Select(static point => Vector256.Create(point.X, point.Y, point.Z, point.Weight))];
        ReadOnlySpan<double> coordinates = MemoryMarshal.Cast<Vector256<double>, double>(rows);
        ReadOnlySpan<double> knots = [.. R.Knots, .. S.Knots, .. T.Knots];
        fixed (double* first = coordinates)
        fixed (double* parameters = knots) {
            rhino_cage_definition definition = new() {
                dimensions = dimensions,
                homogeneous_points = first,
                coordinate_count = (nuint)coordinates.Length,
                knots = parameters,
                knot_count = (nuint)knots.Length,
            };
            return entry((nint)(&definition));
        }
    }
}
