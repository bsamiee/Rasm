using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Geometry.Intersect;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ContactKind { Transverse = 0, Tangent = 1 }

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CrossingShapes(params Seq<Curve> Values) : Shapes<Curve>(Values) {
    public Seq<Point3d> Points { get; init; }
}

public sealed record ShapeCrossing(GeometryBase Other) : IOperation<GeometryBase, CrossingShapes> {
    public bool Join { get; init; } = true;

    public IO<CrossingShapes> Run(Conditions conditions, GeometryBase subject)
        => Calls.OnGeometry([subject, Other],
            (from first in Lowered(subject)
             from second in Lowered(Other)
             from crossed in (first, second) switch {
                 (Brep brep, Brep other) => Crossed(() => (Intersection.BrepBrep(brep, other, conditions.Tolerances.Absolute, Join, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep brep, Surface surface) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Brep brep) => Mixed(brep, surface, conditions.Tolerances.Absolute),
                 (Surface surface, Surface other) => Crossed(() => (
                     Intersection.SurfaceSurface(surface, other, conditions.Tolerances.Absolute, out Curve[] curves, out Point3d[] points), (curves, points))),
                 (Brep or Surface, var unmatched) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
                 (var unmatched, _) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, unmatched.ObjectType)),
             }
             select crossed).Bracket());

    private static IO<GeometryBase> Lowered(GeometryBase geometry)
        => geometry switch {
            BrepFace face => Scopes.Acquired(Calls.Of<GeometryBase>(() => face.DuplicateFace(duplicateMeshes: false))),
            Extrusion extrusion => Scopes.Acquired(Calls.Of<GeometryBase>(() => extrusion.ToBrep(splitKinkyFaces: false))),
            SubD subd => Scopes.Acquired(IO.lift(static () => SubDToBrepOptions.Default)).Bind(options => Scopes.Acquired(Calls.Of<GeometryBase>(() => subd.ToBrep(options)))),
            _ => IO.pure(geometry),
        };

    private IO<CrossingShapes> Mixed(Brep brep, Surface surface, double tolerance)
        => Crossed(() => (Intersection.BrepSurface(brep, surface, tolerance, Join, out Curve[] curves, out Point3d[] points), (curves, points)));

    private static IO<CrossingShapes> Crossed(Func<(bool Accepted, (Curve[]? Curves, Point3d[]? Points) Out)> host)
        => (from answer in IO.lift(host)
            from curves in Scopes.Acquired(Calls.Many(() => answer.Accepted ? answer.Out.Curves : answer.Out.Curves ?? [], minimum: 0))
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, nameof(ShapeCrossing)))
            select new CrossingShapes(curves) { Points = Conversions.Rows(answer.Out.Points) }).BracketFail();
}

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

    internal rhino_surface_limits Lowered => new() { u = Conversions.Unset(U), v = Conversions.Unset(V), restrict_u = U.IsSome, restrict_v = V.IsSome };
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
                >> IO.lift(() => Native.Available ? Read(conditions.Tolerances, subject) : Fault.Of(RhinoReason.Unavailable, nameof(SurfaceCrossing))));

    [SupportedOSPlatform("macos")]
    private unsafe Fin<SurfaceContacts> Read(Tolerances tolerances, (Surface First, Surface Second) subject) {
        using SimpleArrayCurvePointer curves = new();
        Fin<Seq<rhino_surface_crossing>> rows = Native.Rows<rhino_surface_crossing, rhino_surface_crossing>((subject.First.ObjectType, subject.Second.ObjectType), static row => row, crossings => {
            rhino_surface_intersection options = new() {
                tolerance = tolerances.Absolute, overlap = OverlapTolerance.IfNone(0d), fitting = FittingTolerance.IfNone(0d), a = Within.First.Lowered, b = Within.Second.Lowered,
            };
            return ModelingNative.rhino_surface_crossings_read(
                (void*)Interop.NativeGeometryConstPointer(subject.First), (void*)Interop.NativeGeometryConstPointer(subject.Second), &options, *crossings, (void*)curves.NonConstPointer());
        }, subject.First, subject.Second, curves);
        Curve[] made = curves.ToNonConstArray();
        return rows.Bind(found => Calls.Each(found, (row, index) => Contact(row, made, index)))
            .Map(static contacts => new SurfaceContacts(contacts))
            .MapFail(error => Conversions.Rows(made).Iter(static curve => curve.Dispose()).Return(error));
    }

    private static Fin<SurfaceContact> Contact(rhino_surface_crossing row, Curve[] curves, int index) {
        static Option<Point2d> ParameterAt(Vector2d uv) => new Point2d(uv) is { IsValid: true } valid ? Some(valid) : None;
        Fin<Option<Curve>> CurveAt(int at) => at switch {
            < 0 => Option<Curve>.None,
            _ when at < curves.Length => Optional(curves[at]),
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
