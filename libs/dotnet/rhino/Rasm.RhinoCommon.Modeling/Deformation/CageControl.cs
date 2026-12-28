using System.ComponentModel.DataAnnotations;
using System.Runtime.InteropServices;
using System.Runtime.Intrinsics;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum CageAxis { R, S, T }

public sealed record CageLattice {
    public Transform ToParameters { get; }

    public ControlNet Net { get; }

    private Transform ToWorld { get; }

    private CageLattice(Transform toParameters, Transform toWorld, ControlNet net) => (ToParameters, ToWorld, Net) = (toParameters, toWorld, net);

    public Seq<Point3d> Corners => Grid(ToWorld, Net.Axes.Map(static axis => Seq(axis.Domain.Start, axis.Domain.End)).Strict());

    // --- [CREATION]

    [MethodShape]
    public static Fin<CageLattice> Validated(Transform toParameters, ControlNet net)
        => from axes in Volumetric(net.Axes)
           from weighted in Fault.Unless(net.Controls.ForAll(static control => control[3] is not 0d), RhinoReason.Invalid, nameof(ControlPoint.Weight))
           from toWorld in Reversed(toParameters)
           select new CageLattice(toParameters, toWorld, net);

    public static Fin<CageLattice> From(Box reference, ControlNet net) => Volumetric(net.Axes).Bind(axes => Validated(Placed(reference, axes), net));

    public static Fin<CageLattice> AtRest(Transform toParameters, params Seq<KnotVector> axes)
        => from volume in Volumetric(axes)
           from toWorld in Reversed(toParameters)
           from net in Netted(volume, Grid(toWorld, volume.Map(Resting).Strict()).Map(static point => Homogeneous(new ControlPoint(point))))
           select new CageLattice(toParameters, toWorld, net);

    public static Fin<CageLattice> Around(Box box, (int Degree, int Points) r, (int Degree, int Points) s, (int Degree, int Points) t)
        => Seq(r, s, t).Traverse(static axis => Uniform(axis)).As().Bind(axes => AtRest(Placed(box, axes), axes));

    private static Fin<KnotVector> Uniform((int Degree, int Points) axis)
        => from spans in Fault.Ensure(axis.Points - axis.Degree, static count => count > 0, RhinoReason.OutOfRange)
           from knots in KnotVector.Clamped(axis.Degree, toSeq(Enumerable.Range(0, spans + 1)).Map(index => index / (double)spans).Strict())
               .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, axis))
           select knots;

    private static Transform Placed(Box box, Seq<KnotVector> axes)
        => Transform.Translation(axes[0].Domain.Start, axes[1].Domain.Start, axes[2].Domain.Start)
            * Transform.Diagonal(axes[0].Domain.Length / box.X.Length, axes[1].Domain.Length / box.Y.Length, axes[2].Domain.Length / box.Z.Length)
            * Transform.Translation(-box.X.T0, -box.Y.T0, -box.Z.T0)
            * Transform.PlaneToPlane(box.Plane, Plane.WorldXY);

    private static Fin<Seq<KnotVector>> Volumetric(Seq<KnotVector> axes) => Fault.Unless(axes.Count is 3, RhinoReason.Mismatched, (nameof(CageAxis), axes.Count)).Map(_ => axes);

    private static Fin<Transform> Reversed(Transform toParameters)
        => toParameters is { IsValid: true, IsAffine: true } && toParameters.TryGetInverse(out Transform toWorld) && toWorld.IsValid
            ? toWorld
            : Fault.Of(RhinoReason.Invalid, toParameters);

    private static Seq<double> Resting(KnotVector axis)
        => toSeq(Enumerable.Range(0, axis.Count)).Map(index => axis.Knots.Skip(index + 1).Take(axis.Degree).Average(static knot => knot)).Strict();

    private static Seq<Point3d> Grid(Transform toWorld, Seq<Seq<double>> at)
        => toSeq(from t in at[2].AsEnumerable()
                 from s in at[1].AsEnumerable()
                 from r in at[0].AsEnumerable()
                 select toWorld * new Point3d(r, s, t)).Strict();

    private static Fin<ControlNet> Netted(Seq<KnotVector> axes, Seq<Vector256<double>> controls)
        => ControlNet.Validated(axes, controls.Strict()).MapFail(static error => Fault.Contextualize(error, RhinoReason.Invalid, nameof(Net)));

    // --- [EVALUATION]

    public Point3d At(Point3d point) => Net.At((ToParameters * point).ToVector3D()).ToPoint3d();

    public Fin<Seq<Point3d>> At(Seq<Point3d> points) {
        Vector3D<double>[] moved = new Vector3D<double>[points.Count];
        return Net.Sample(points.Map(point => (ToParameters * point).ToVector3D()).ToArray(), moved, Environment.ProcessorCount)
            .MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, points.Count))
            .Map(_ => toSeq(moved).Map(static point => point.ToPoint3d()).Strict());
    }

    // --- [CONTROLS]

    public Fin<int> Index(int r, int s, int t)
        => (Conversions.Within(r, Net.Axes[0].Count), Conversions.Within(s, Net.Axes[1].Count), Conversions.Within(t, Net.Axes[2].Count))
            .Apply((_, _, _) => r + Net.Axes[0].Count * (s + Net.Axes[1].Count * t)).As();

    public Fin<ControlPoint> Control(int r, int s, int t) => Index(r, s, t).Map(ControlAt);

    public Fin<CageLattice> Edited(params Seq<((int R, int S, int T) At, ControlChange Change)> changes)
        => from indexed in Calls.Each(changes, (row, index) => Index(row.At.R, row.At.S, row.At.T)
               .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, row.At, index)).Map(at => (At: at, row.Change)))
           from moved in ControlChange.Prepared(indexed, at => ControlAt(at))
           let updates = toHashMap(moved)
           from net in Netted(Net.Axes, Net.Controls.Map((held, at) => updates.Find(at).Map(Homogeneous).IfNone(held)))
           select new CageLattice(ToParameters, ToWorld, net);

    public Fin<CageLattice> Refined(params Seq<(CageAxis Axis, double Knot, int Times)> insertions)
        => insertions.FoldM(Net, static (net, row) => net.Refined((int)row.Axis, row.Knot, row.Times)).As()
            .MapFail(error => Fault.Contextualize(error, RhinoReason.OutOfRange, insertions))
            .Map(net => new CageLattice(ToParameters, ToWorld, net));

    public IO<NurbsSurface> Section(CageAxis axis, double at)
        => Scopes.Transfer(IO.lift(() =>
            from known in Conversions.Known(axis)
            let along = Net.Axes[(int)known]
            from inside in Conversions.Within(along.Domain.ToInterval(), at)
            from split in at > along.Domain.Start && at < along.Domain.End ? Refined((known, at, along.Degree - along.Multiplicity(at))) : this
            let cut = split.Net.Axes[(int)known]
            from layer in toSeq(Enumerable.Range(0, cut.Count)).Find(index => cut.Knots.Skip(index + 1).Take(cut.Degree).ForAll(knot => knot == at))
                .ToFin(Fault.Of(RhinoReason.Unsupported, (known, at)))
            select split.Sheet(known, layer)), static sheet => IO.lift(() => Calls.Validated<NurbsSurface>(sheet, nameof(Section))));

    private NurbsSurface Sheet(CageAxis axis, int layer) {
        (int across, int along) = axis switch { CageAxis.R => (1, 2), CageAxis.S => (0, 2), CageAxis.T => (0, 1) };
        (KnotVector u, KnotVector v) = (Net.Axes[across], Net.Axes[along]);
        int[] strides = [1, Net.Axes[0].Count, Net.Axes[0].Count * Net.Axes[1].Count];
        NurbsSurface sheet = NurbsSurface.Create(dimension: 3, Net.IsRational, u.Degree + 1, v.Degree + 1, u.Count, v.Count);
        toSeq(u.HostKnots.AsEnumerable().Index()).Iter(knot => sheet.KnotsU[knot.Index] = knot.Item);
        toSeq(v.HostKnots.AsEnumerable().Index()).Iter(knot => sheet.KnotsV[knot.Index] = knot.Item);
        toSeq(from row in Enumerable.Range(0, v.Count) from column in Enumerable.Range(0, u.Count) select (Column: column, Row: row)).Iter(cell =>
            sheet.Points.SetPoint(cell.Column, cell.Row, Net.Controls[layer * strides[(int)axis] + cell.Column * strides[across] + cell.Row * strides[along]].ToPoint4d()));
        return sheet;
    }

    private ControlPoint ControlAt(int index) => new(Net.Controls[index].ToPoint4d());

    private static Vector256<double> Homogeneous(ControlPoint point) => Vector256.Create(point.X, point.Y, point.Z, point.Weight);

    // --- [MARSHALING]

    internal unsafe rhino_cage Lowered {
        get {
            rhino_cage cage = new() { world_to_parameter = ToParameters };
            (cage.order[0], cage.order[1], cage.order[2]) = (Net.Axes[0].Degree + 1, Net.Axes[1].Degree + 1, Net.Axes[2].Degree + 1);
            (cage.cv_count[0], cage.cv_count[1], cage.cv_count[2]) = (Net.Axes[0].Count, Net.Axes[1].Count, Net.Axes[2].Count);
            return cage;
        }
    }

    internal static unsafe Fin<CageLattice> Raised(rhino_cage cage, double[] points, double[] knots) {
        int s = cage.order[0] + cage.cv_count[0] - 2;
        int t = s + cage.order[1] + cage.cv_count[1] - 2;
        Transform toParameters = cage.world_to_parameter;
        Seq<Vector256<double>> controls = toSeq(MemoryMarshal.Cast<double, Vector256<double>>(points).ToArray());
        return (Axis(cage.order[0], knots[..s]), Axis(cage.order[1], knots[s..t]), Axis(cage.order[2], knots[t..]))
            .Apply(static (first, second, third) => Seq(first, second, third)).As()
            .Bind(axes => Netted(axes, controls))
            .Bind(net => Validated(toParameters, net));

        static Fin<KnotVector> Axis(int order, double[] held)
            => KnotVector.Validated(order - 1, toSeq((double[])[held[0], .. held, held[^1]])).MapFail(error => Fault.Contextualize(error, RhinoReason.Invalid, order));
    }
}

// --- [LOCALIZERS]

public readonly union LocalizerShape(LocalizerShape.Control, Point3d, Line, BoundingBox, Plane, Seq<Plane>) {
    public sealed record Control;

    internal Seq<Plane> Sides => this is Seq<Plane> sides ? sides : [];
}

public sealed record CageLocalizer(
    LocalizerShape Shape,
    [property: Range(0d, double.MaxValue)] double SupportDistance,
    [property: Range(0d, double.MaxValue, MinimumIsExclusive = true)] double FalloffDistance) {
    internal static Fin<Seq<CageLocalizer>> Validated(Seq<CageLocalizer> localizers)
        => Calls.Each(localizers, static (region, index) => Fault.Ensure(region, static held =>
            held.Shape is not null && held.SupportDistance >= 0d && held.FalloffDistance > 0d && RhinoMath.IsValidDouble(held.SupportDistance + held.FalloffDistance),
            RhinoReason.OutOfRange, index));

    internal static Fin<CageLocalizer> Raised(rhino_localizer row)
        => Conversions.Known(row.kind).Bind(Fin<CageLocalizer> (kind) => kind switch {
            rhino_localizer_kind.sphere => new CageLocalizer(row.shape.center, row.support_distance, row.falloff_distance),
            rhino_localizer_kind.cylinder => new CageLocalizer(row.shape.axis, row.support_distance, row.falloff_distance),
            rhino_localizer_kind.plane => new CageLocalizer(row.shape.plane, row.support_distance, row.falloff_distance),
            rhino_localizer_kind.control or rhino_localizer_kind.box or rhino_localizer_kind.convex => Fault.Of(RhinoReason.Unsupported, kind),
        });

    internal unsafe rhino_localizer Lowered(nint sides)
        => (Shape switch {
            LocalizerShape.Control => new rhino_localizer { kind = rhino_localizer_kind.control },
            Point3d center => new rhino_localizer { kind = rhino_localizer_kind.sphere, shape = new() { center = center } },
            Line axis => new rhino_localizer { kind = rhino_localizer_kind.cylinder, shape = new() { axis = axis } },
            BoundingBox bounds => new rhino_localizer { kind = rhino_localizer_kind.box, shape = new() { box = bounds } },
            Plane plane => new rhino_localizer { kind = rhino_localizer_kind.plane, shape = new() { plane = plane } },
            Seq<Plane> held => new rhino_localizer { kind = rhino_localizer_kind.convex, shape = new() { convex = new() { planes = (Plane*)sides, count = (nuint)held.Count } } },
        }) with { support_distance = SupportDistance, falloff_distance = FalloffDistance };
}

// --- [CONTROLS]

public readonly union CageShape(CageLattice, (Curve Origin, Curve Target), (Surface Origin, Surface Target)) {
    internal Seq<GeometryBase> Guides => this switch {
        ValueTuple<Curve, Curve>(var origin, var target) => [origin, target],
        ValueTuple<Surface, Surface>(var origin, var target) => [origin, target],
        CageLattice or null => [],
    };
}

public sealed record CageControl(CageShape Shape) {
    public Seq<CageLocalizer> Localizers { get; init; }

    public Seq<Interval> Within { get; init; }

    public double Tolerance { get; init; }

    public bool QuickPreview { get; init; }

    public bool PreserveStructure { get; init; }

    public bool HasOpaqueLocalizers => !Opaque.IsEmpty;

    internal Option<CageLattice> Everywhere => Shape is CageLattice lattice && Localizers.IsEmpty && Opaque.IsEmpty ? Some(lattice) : None;

    private Seq<byte> Opaque { get; init; }

    public CageControl WithoutLocalizers() => this with { Localizers = [], Opaque = [] };

    // --- [HOST]

    public IO<MorphControl> Create()
        => Calls.OnGeometry(Shape.Guides, Shape switch {
            ValueTuple<Curve, Curve>(var origin, var target) when Localizers.IsEmpty && Within.IsEmpty && Opaque.IsEmpty => Scopes.Acquired(
                (from source in origin.Nurbs
                 from destination in target.Nurbs
                 from control in Calls.Of(() => new MorphControl(source, destination) {
                     SpaceMorphTolerance = Tolerance, QuickPreview = QuickPreview, PreserveStructure = PreserveStructure,
                 })
                 select control).Bracket()),
            CageLattice or ValueTuple<Curve, Curve> or ValueTuple<Surface, Surface> => Scopes.Acquired(IO.lift(() => CageLocalizer.Validated(Localizers).Bind(rows => Built(rows)))),
            null => IO.fail<MorphControl>(Fault.Of(RhinoReason.Missing, nameof(Shape))),
        });

    public static IO<CageState> Read(GeometryBase cage)
        => Calls.OnGeometry([cage],
            (from read in Scopes.Captured(IO.lift(() => Defined(cage)), static made => made.Guides.AsEnumerable())
             from shape in IO.lift(Guided(read.Kind, read.Control.Shape, read.Guides))
             select new CageState(read.Control with { Shape = shape })).BracketFail());

    // --- [MARSHALING]

    private unsafe Fin<MorphControl> Built(Seq<CageLocalizer> localizers) {
        (Seq<Vector256<double>> controls, Seq<KnotVector> axes) = Shape is CageLattice held ? (held.Net.Controls, held.Net.Axes) : ([], []);
        double[] knots = [.. axes.Bind(static axis => axis.HostKnots)];
        Plane[] sides = [.. localizers.Bind(static region => region.Shape.Sides)];
        fixed (Plane* planes = sides) {
            Seq<nint> offsets = localizers.Scan((nint)planes, static (start, region) => start + (nint)region.Shape.Sides.Count * sizeof(Plane));
            rhino_localizer[] regions = [.. localizers.Zip(offsets, static (region, start) => region.Lowered(start))];
            fixed (rhino_localizer* rows = regions)
            fixed (Vector256<double>* points = controls.AsSpan())
            fixed (double* parameters = knots)
            fixed (Interval* domains = Within.AsSpan())
            fixed (byte* opaque = Opaque.AsSpan()) {
                Seq<nint> guides = Shape.Guides.Map(static guide => Interop.NativeGeometryConstPointer(guide)).Strict();
                rhino_control_definition definition = Shape switch {
                    CageLattice lattice => new() {
                        kind = rhino_control_kind.cage,
                        shape = new() {
                            cage = new() {
                                cage = lattice.Lowered,
                                homogeneous_points = (double*)points,
                                coordinate_count = (nuint)(controls.Count * Vector256<double>.Count),
                                knots = parameters,
                                knot_count = (nuint)knots.Length,
                            },
                        },
                    },
                    ValueTuple<Curve, Curve> => Paired(rhino_control_kind.curves, guides, (nint)domains, Within.Count),
                    ValueTuple<Surface, Surface> => Paired(rhino_control_kind.surfaces, guides, (nint)domains, Within.Count),
                };
                definition.settings = new() { tolerance = Tolerance, quick_preview = QuickPreview, preserve_structure = PreserveStructure };
                (definition.localizers, definition.localizer_count) = (rows, (nuint)regions.Length);
                (definition.opaque, definition.opaque_size) = (opaque, (nuint)Opaque.Count);
                return Native.Geometry<MorphControl>(this, control => {
                    rhino_control_definition input = definition;
                    return ModelingNative.rhino_morph_control_create(&input, (ON_Geometry**)control);
                }, Shape.Guides);
            }
        }
    }

    private static unsafe rhino_control_definition Paired(rhino_control_kind kind, Seq<nint> guides, nint domains, int count)
        => new() {
            kind = kind,
            shape = new() { pair = new() { origin = (ON_Geometry*)guides[0], target = (ON_Geometry*)guides[1], domains = (Interval*)domains, domain_count = (nuint)count } },
        };

    private static unsafe Fin<(rhino_control_kind Kind, CageControl Control, Seq<GeometryBase> Guides)> Defined(GeometryBase cage) {
        using RowReceiver<Fin<(rhino_control_kind Kind, CageControl Control)>> definition = RowReceiver.Spanned<rhino_control_definition, Fin<(rhino_control_kind, CageControl)>>(
            cage.ObjectType, static rows => Raised(rows[0]));
        using RowReceiver<Seq<GeometryBase>> guides = RowReceiver.Geometry(cage.ObjectType, static made => Calls.Validated<GeometryBase>(made.ValueUnsafe(), nameof(CageShape)));
        Fin<byte> called = guides.Explained(Native.Value<byte>(cage.ObjectType,
            _ => ModelingNative.rhino_morph_control_read((ON_Geometry*)Interop.NativeGeometryConstPointer(cage), definition.Rows, guides.Rows), cage));
        return from stated in definition.Take(called)
               from read in stated
               from held in guides.Take(called)
               select (read.Kind, read.Control, held);
    }

    private static unsafe Fin<(rhino_control_kind Kind, CageControl Control)> Raised(rhino_control_definition definition)
        => from kind in Conversions.Known(definition.kind)
           from localizers in Calls.Each(
               LanguageExt.Seq.createRange(new ReadOnlySpan<rhino_localizer>(definition.localizers, checked((int)definition.localizer_count))), static (row, _) => CageLocalizer.Raised(row))
           from shape in kind is rhino_control_kind.cage ? Lattice(definition.shape.cage) : Fin.Succ(default(CageShape))
           select (kind, new CageControl(shape) {
               Localizers = localizers,
               Within = kind is rhino_control_kind.cage
                   ? []
                   : LanguageExt.Seq.createRange(new ReadOnlySpan<Interval>(definition.shape.pair.domains, checked((int)definition.shape.pair.domain_count))),
               Tolerance = definition.settings.tolerance,
               QuickPreview = definition.settings.quick_preview,
               PreserveStructure = definition.settings.preserve_structure,
               Opaque = LanguageExt.Seq.createRange(new ReadOnlySpan<byte>(definition.opaque, checked((int)definition.opaque_size))),
           });

    private static unsafe Fin<CageShape> Lattice(rhino_cage_definition definition)
        => CageLattice.Raised(
            definition.cage,
            new ReadOnlySpan<double>(definition.homogeneous_points, checked((int)definition.coordinate_count)).ToArray(),
            new ReadOnlySpan<double>(definition.knots, checked((int)definition.knot_count)).ToArray()).Map(static lattice => new CageShape(lattice));

    private static Fin<CageShape> Guided(rhino_control_kind kind, CageShape stated, Seq<GeometryBase> guides)
        => (kind, guides) switch {
            (rhino_control_kind.curves, [NurbsCurve origin, NurbsCurve target]) => new CageShape((origin, target)),
            (rhino_control_kind.surfaces, [NurbsSurface origin, NurbsSurface target]) => new CageShape((origin, target)),
            (rhino_control_kind.cage, []) => stated,
            _ => Fault.Of(RhinoReason.Mismatched, (kind, guides.Count)),
        };
}

public sealed record CageState(CageControl Control) : Shapes {
    public override Seq<GeometryBase> Geometry => Control.Shape.Guides;
}
