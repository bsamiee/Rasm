using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ContactKind { Transverse = 0, Tangent = 1 }

public closed record SurfaceContact {
    public sealed record Crossing(ContactKind Kind, Option<Curve> Space, Option<Curve> OnFirst, Option<Curve> OnSecond) : SurfaceContact;
    public sealed record Overlap(Option<Curve> Space, Option<Curve> OnFirst, Option<Curve> OnSecond) : SurfaceContact;
    public sealed record Point(ContactKind Kind, Point3d At, Option<Point2d> OnFirst, Option<Point2d> OnSecond) : SurfaceContact;
    public sealed record Unknown : SurfaceContact;
}

public sealed record SurfaceContacts(Seq<SurfaceContact> Contacts) : Shapes {
    public override Seq<GeometryBase> Geometry
        => Contacts.Bind(static contact => contact switch {
            SurfaceContact.Crossing crossing => crossing.Space.ToSeq() + crossing.OnFirst.ToSeq() + crossing.OnSecond.ToSeq(),
            SurfaceContact.Overlap overlap => overlap.Space.ToSeq() + overlap.OnFirst.ToSeq() + overlap.OnSecond.ToSeq(),
            SurfaceContact.Point or SurfaceContact.Unknown => [],
        }).Map(static GeometryBase (curve) => curve).Strict();
}

public sealed record SurfaceRegion {
    public Option<Interval> U { get; init; }

    public Option<Interval> V { get; init; }

    internal rhino_surface_limits Lowered => new() { u = Conversions.Unset(U), v = Conversions.Unset(V) };
}

public sealed record SurfaceCrossing : IOperation<(Surface First, Surface Second), SurfaceContacts> {
    public (SurfaceRegion First, SurfaceRegion Second) Within { get; init; } = (new(), new());

    public Option<double> OverlapTolerance { get; init; }

    public Option<double> FittingTolerance { get; init; }

    public IO<SurfaceContacts> Run(Conditions conditions, (Surface First, Surface Second) subject)
        => Calls.OnGeometry([subject.First, subject.Second],
            IO.lift((
                Fault.Unless(OverlapTolerance.ForAll(value => double.IsFinite(value) && value >= conditions.Tolerances.Absolute), RhinoReason.OutOfRange, OverlapTolerance),
                Fault.Unless(FittingTolerance.ForAll(static value => value is > 0d and < double.PositiveInfinity), RhinoReason.OutOfRange, FittingTolerance),
                Calls.Each(Seq(Within.First.U, Within.First.V, Within.Second.U, Within.Second.V),
                    static (span, index) => Fault.Unless(span.ForAll(static range => range is { IsValid: true, IsIncreasing: true }), RhinoReason.Invalid, span, index)))
                .Apply(static (_, _, _) => unit).As())
                .Bind(_ => Native.Available ? Read(conditions.Tolerances, subject) : IO.fail<SurfaceContacts>(Fault.Of(RhinoReason.Unavailable, nameof(SurfaceCrossing)))));

    [SupportedOSPlatform("macos")]
    private IO<SurfaceContacts> Read(Tolerances tolerances, (Surface First, Surface Second) subject)
        => (from made in Scopes.Captured(IO.lift(() => Crossed(tolerances, subject)), static found => found.Curves.AsEnumerable())
            from contacts in IO.lift(Calls.Each(made.Rows, (row, index) => Contact(row, made.Curves, index)))
            let result = new SurfaceContacts(contacts)
            from linked in IO.lift(Fault.Unless(result.Geometry.Count == made.Curves.Count, RhinoReason.Mismatched, (made.Rows.Count, made.Curves.Count)))
            select result).BracketFail();

    [SupportedOSPlatform("macos")]
    private unsafe Fin<(Seq<rhino_surface_crossing> Rows, Seq<Curve> Curves)> Crossed(Tolerances tolerances, (Surface First, Surface Second) subject) {
        using RowReceiver<Seq<rhino_surface_crossing>> crossings = RowReceiver.Of<rhino_surface_crossing, rhino_surface_crossing>(subject, static row => row);
        using RowReceiver<Seq<Curve>> curves = RowReceiver.Geometry(subject, static made => Calls.Validated<Curve>(made.ValueUnsafe(), nameof(SurfaceCrossing)));
        Fin<byte> called = curves.Explained(Native.Value<byte>(subject, _ => {
            rhino_surface_intersection options = new() {
                tolerance = tolerances.Absolute, overlap_tolerance = OverlapTolerance.IfNone(0d), fitting_tolerance = FittingTolerance.IfNone(0d),
                a = Within.First.Lowered, b = Within.Second.Lowered,
            };
            return ModelingNative.rhino_surface_crossings_read(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(subject.First), (ON_Geometry*)Interop.NativeGeometryConstPointer(subject.Second), &options, crossings.Rows, curves.Rows);
        }, subject.First, subject.Second));
        return from rows in crossings.Take(called)
               from held in curves.Take(called)
               select (rows, held);
    }

    private static Fin<SurfaceContact> Contact(rhino_surface_crossing row, Seq<Curve> curves, int index) {
        static Option<Point2d> ParameterAt(Vector2d uv) => new Point2d(uv) is { IsValid: true } valid ? Some(valid) : None;
        Fin<Option<Curve>> CurveAt(int at) => at switch {
            -1 => Option<Curve>.None,
            >= 0 when at < curves.Count => Some(curves[at]),
            _ => Fault.Of(RhinoReason.OutOfRange, at, index),
        };

        ContactKind contact = row.kind is rhino_surface_crossing_kind.transverse or rhino_surface_crossing_kind.transverse_point ? ContactKind.Transverse : ContactKind.Tangent;
        return Conversions.Known(row.kind).Bind(Fin<SurfaceContact> (kind) => kind switch {
            rhino_surface_crossing_kind.transverse or rhino_surface_crossing_kind.tangent or rhino_surface_crossing_kind.overlap =>
                (CurveAt(row.curve_3d), CurveAt(row.curve_a), CurveAt(row.curve_b))
                    .Apply(SurfaceContact (space, first, second) => kind is rhino_surface_crossing_kind.overlap
                        ? new SurfaceContact.Overlap(space, first, second)
                        : new SurfaceContact.Crossing(contact, space, first, second)).As(),
            rhino_surface_crossing_kind.transverse_point or rhino_surface_crossing_kind.tangent_point =>
                new SurfaceContact.Point(contact, row.point, ParameterAt(row.uv_a), ParameterAt(row.uv_b)),
            rhino_surface_crossing_kind.unknown => new SurfaceContact.Unknown(),
        });
    }
}
