using System.ComponentModel.DataAnnotations;
using System.Runtime.Intrinsics;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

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
