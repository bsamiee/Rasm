using System.ComponentModel.DataAnnotations;
using System.Runtime.Intrinsics;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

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

    public static unsafe IO<CageState> Read(GeometryBase cage)
        => Calls.OnGeometry([cage],
            (from guides in use(static () => new SimpleArrayGeometryPointer())
             from points in use(static () => new SimpleArrayDouble())
             from knots in use(static () => new SimpleArrayDouble())
             from opaque in use(static () => new SimpleArrayByte())
             from state in (
                 from read in Scopes.Captured(() => (
                     Answer: Native.Rows<rhino_control_state, rhino_localizer, Fin<CageLocalizer>>(cage.ObjectType, CageLocalizer.Raised, (state, localizers) =>
                         ModelingNative.rhino_morph_control_read((void*)Interop.NativeGeometryConstPointer(cage), state, (void*)guides.NonConstPointer(),
                             (void*)points.NonConstPointer(), (void*)knots.NonConstPointer(), localizers, (void*)opaque.NonConstPointer()), cage, guides, points, knots, opaque),
                     Guides: guides.ToNonConstArray()), static answer => answer.Guides)
                 from answer in IO.lift(read.Answer)
                 from held in Calls.Many(() => read.Guides, minimum: 0)
                 from localizers in IO.lift(answer.Rows.Traverse(identity).As())
                 from shape in IO.lift(() => Raised(answer.Value, held, points.ToArray(), knots.ToArray()))
                 select new CageState(new CageControl(shape) {
                     Localizers = localizers,
                     Within = Covered(answer.Value),
                     Tolerance = answer.Value.settings.tolerance,
                     QuickPreview = answer.Value.settings.quick_preview,
                     PreserveStructure = answer.Value.settings.preserve_structure,
                     Opaque = toSeq(opaque.ToArray()),
                 })).BracketFail()
             select state).Bracket());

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
                    return ModelingNative.rhino_morph_control_create(&input, (void**)control);
                }, Shape.Guides);
            }
        }
    }

    private static unsafe rhino_control_definition Paired(rhino_control_kind kind, Seq<nint> guides, nint domains, int count)
        => new() {
            kind = kind,
            shape = new() { pair = new() { origin = (void*)guides[0], target = (void*)guides[1], domains = (Interval*)domains, domain_count = (nuint)count } },
        };

    private static Fin<CageShape> Raised(rhino_control_state state, Seq<GeometryBase> guides, double[] points, double[] knots)
        => (state.kind, guides) switch {
            (rhino_control_kind.curves, [NurbsCurve origin, NurbsCurve target]) => new CageShape((origin, target)),
            (rhino_control_kind.surfaces, [NurbsSurface origin, NurbsSurface target]) => new CageShape((origin, target)),
            (rhino_control_kind.cage, []) => CageLattice.Raised(state.cage, points, knots).Map(static lattice => new CageShape(lattice)),
            _ => Fault.Of(RhinoReason.Mismatched, (state.kind, guides.Count)),
        };

    private static Seq<Interval> Covered(rhino_control_state state)
        => state.kind switch {
            rhino_control_kind.curves => [state.domains[0]],
            rhino_control_kind.surfaces => [state.domains[0], state.domains[1]],
            _ => [],
        };
}

public sealed record CageState(CageControl Control) : Shapes {
    public override Seq<GeometryBase> Geometry => Control.Shape.Guides;
}
