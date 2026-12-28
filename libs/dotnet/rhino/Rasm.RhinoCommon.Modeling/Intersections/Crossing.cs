using System.Collections.Generic;
using System.ComponentModel;
using System.Runtime.Versioning;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.Traversals;
using Rhino.FileIO;
using Rhino.Geometry.Intersect;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Intersections;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Anything with a place in the model. A line and a plane have no ends, so a piece of one is a LineCurve or a PlaneSurface")]
public readonly union Operand(GeometryBase, Seq<GeometryBase>, Plane, Line, Circle, Arc, Sphere, Cylinder, Box, BoundingBox) {
    public static implicit operator Operand(Seq<Curve> curves) => curves.Map(static GeometryBase (curve) => curve).Strict();

    public static implicit operator Operand(Seq<Brep> breps) => breps.Map(static GeometryBase (brep) => brep).Strict();

    public static implicit operator Operand(Seq<Mesh> meshes) => meshes.Map(static GeometryBase (mesh) => mesh).Strict();

    internal Seq<GeometryBase> Geometry
        => Value switch {
            GeometryBase one => [one],
            Seq<GeometryBase> several => several,
            _ => [],
        };

    internal Seq<object> Items(Seq<GeometryBase> held) => Value is GeometryBase or Seq<GeometryBase> ? held.Map(static object (shape) => shape).Strict() : Optional(Value).ToSeq();
}

public enum ContactKind { Transverse, Tangent, Overlap }

[Description("Place of a contact on one side: an interval of a curve's parameters, intervals of a surface, a curve in the parameters of a surface, or a face of a mesh")]
public readonly union ContactPlace(Interval, (Interval U, Interval V), Curve, int);

[Description("One place two shapes share. The kind is missing where Rhino does not say whether they cross or touch")]
public sealed record Contact(Option<ContactKind> Kind, Point3d Start, Point3d End) {
    internal Contact(Option<ContactKind> kind, Point3d at) : this(kind, at, at) { }

    internal Contact(Option<ContactKind> kind, Curve along) : this(kind, along.PointAtStart, along.PointAtEnd) => Curve = along;

    [Description("Position of the shape among the subjects")]
    public int Subject { get; init; }

    [Description("Position of the shape it meets, among the others or among the subjects where there are no others")]
    public int Other { get; init; }

    [Description("What they share, where it is more than a point. Two planes share a line without ends, of which this is a unit. Two equal planes have no such curve")]
    public Option<Curve> Curve { get; init; }

    public Option<ContactPlace> OnSubject { get; init; }

    public Option<ContactPlace> OnOther { get; init; }

    [Description("Part of the subject's parameters the contact covers, where the subject is a curve")]
    public Option<Interval> Span => OnSubject.Bind(static place => place is Interval span ? Some(span) : None);

    internal Contact Swapped() => this with { Subject = Other, Other = Subject, OnSubject = OnOther, OnOther = OnSubject };
}

public sealed record CrossingShapes : Shapes<Curve> {
    public Seq<Contact> Contacts { get; }

    public Seq<Mesh> OverlapMeshes { get; init; }

    public Seq<Point3d> Points => Contacts.Filter(static contact => contact.Curve.IsNone && contact.Kind != ContactKind.Overlap).Map(static contact => contact.Start).Strict();

    public override Seq<GeometryBase> Geometry => [.. Values, .. OverlapMeshes];

    protected override IEnumerable<IDisposable> Owned => [
        .. Geometry,
        .. Contacts.Bind(static contact => contact.OnSubject.ToSeq() + contact.OnOther.ToSeq()).Choose(static place => place is Curve drawn ? Some(drawn) : None),
    ];

    internal CrossingShapes(Seq<Contact> contacts) : base(contacts.Choose(static contact => contact.Curve).Strict()) {
        Contacts = contacts.Strict();
        Sources = contacts.Filter(static contact => contact.Curve.IsSome).Map(static contact => Seq(contact.Subject)).Strict();
    }

    internal static CrossingShapes Joined(Seq<((int First, int Second) Pair, CrossingShapes Made)> rows, Seq<(Seq<int> At, Error Error)> refused = default)
        => new(rows.Bind(static row => row.Made.Contacts.Map(contact => contact with { Subject = row.Pair.First, Other = row.Pair.Second })).Strict()) {
            OverlapMeshes = rows.Bind(static row => row.Made.OverlapMeshes).Strict(),
            Findings = rows.Bind(static row => row.Made.Findings).Strict(),
            Refused = refused + rows.Bind(static row => row.Made.Refused.Map(refusal => (At: row.Pair.First.Cons(refusal.At).Strict(), refusal.Error))).Strict(),
        };

    internal CrossingShapes Swapped()
        => new(Contacts.Map(static contact => contact.Swapped()).Strict()) { OverlapMeshes = OverlapMeshes, Findings = Findings, Refused = Refused };

    [Description("Place they share nearest to a point, with the parameter there on the curve they share, or on the subject where that is a curve they meet at a point")]
    public Fin<(Contact Contact, Option<double> Parameter, Point3d Point)> Nearest(Point3d to)
        => from valid in Fault.Unless(to.IsValid, RhinoReason.Invalid, to)
           let places = Contacts.Choose(contact => contact.Curve.Match(
               Some: along => Conversions.Present(along.ClosestPoint(to, out double at), (Contact: contact, Parameter: Some(at), Point: along.PointAt(at))),
               None: () => Some((Contact: contact, Parameter: contact.Span.Map(static span => span.T0), Point: contact.Start))))
           from nearest in toSeq(places.OrderBy(place => place.Point.DistanceToSquared(to))).Head.ToFin(Fault.Of(RhinoReason.Missing, to))
           select nearest;
}

[Description("""
    Where shapes of any kind meet. Every subject is held to every other shape. Without others the subjects meet each other, and a curve or a mesh alone meets itself.
    A mesh meets a surface or a solid by the mesh of that one, within the tolerance
    """)]
public sealed record Crossing(Option<Operand> Other = default) : IOperation<Operand, CrossingShapes> {
    public Crossing(Operand other) : this(Some(other)) { }

    [Description("Part of each subject that counts, an interval of a curve or a region of a surface")]
    public (Option<Interval> U, Option<Interval> V) Within { get; init; }

    public (Option<Interval> U, Option<Interval> V) WithinOther { get; init; }

    [Description("Joins the curves two solids share where they continue each other")]
    public bool Join { get; init; } = true;

    [Description("Counts faces of two meshes that lie on each other as well as those that cross")]
    public bool Overlaps { get; init; }

    public bool OverlapMesh { get; init; }

    [Description("Distance within which a curve or a surface counts as lying on the other")]
    public Option<double> OverlapTolerance { get; init; }

    public Option<double> FittingTolerance { get; init; }

    public IO<CrossingShapes> Run(Conditions conditions, Operand subject) => Attempt(conditions, subject).Bind(static found => found.Whole);

    public IO<CrossingShapes> Attempt(Conditions conditions, Operand subject)
        => Detached(subject, (subjects, others) => (
            from valid in IO.lift(Calls.Each(subjects + others.IfNone([]), static (item, index) => Fault.Unless(IsValid(item), RhinoReason.Invalid, item, index)))
            from tolerant in IO.lift(Fault.Unless(Seq(OverlapTolerance, FittingTolerance).Somes().ForAll(static value => value is > 0d and < double.PositiveInfinity),
                RhinoReason.OutOfRange, (OverlapTolerance, FittingTolerance)))
            from pairs in Paired(conditions.Tolerances.Absolute, subjects, others)
            let single = conditions with { Progress = pairs.Count is 1 ? conditions.Progress : None }
            from met in pairs.Map(static (pair, index) => (Source: index, Item: pair)).Apart(conditions, pair => Scopes.Acquired(Met(
                single, subjects[pair.First], others.Map(set => set[pair.Second]) || Conversions.Present(subjects.Count > 1, subjects[pair.Second]))))
            select CrossingShapes.Joined(
                met.Made.Map(row => (pairs[row.Source], row.Made)).Strict(),
                met.Refused.Map(row => (Seq(pairs[row.At[0]].First), row.Error)).Strict())).BracketFail());

    private IO<T> Detached<T>(Operand subject, Func<Seq<object>, Option<Seq<object>>, IO<T>> work) {
        Seq<GeometryBase> first = subject.Geometry;
        return Operations.Detached(first + Other.Map(static other => other.Geometry).IfNone([]), held =>
            work(subject.Items(held.Take(first.Count).Strict()), Other.Map(other => other.Items(held.Skip(first.Count).Strict()))).Bracket());
    }

    private static IO<Seq<(int First, int Second)>> Paired(double tolerance, Seq<object> subjects, Option<Seq<object>> others) {
        Seq<object> against = others.IfNone(subjects);
        return (subjects.Count, against.Count) switch {
            (1, 1) => IO.pure(Seq((First: 0, Second: 0))),
            _ when (subjects + against).ForAll(static item => item is GeometryBase) => Search.Overlaps(Boxes(subjects), tolerance, others.Map(Boxes)),
            _ => IO.pure(toSeq(
                from first in Enumerable.Range(0, subjects.Count)
                from second in Enumerable.Range(0, against.Count)
                where others.IsSome || first < second
                select (First: first, Second: second)).Strict()),
        };

        static Seq<BoundingBox> Boxes(Seq<object> shapes) => shapes.Choose(static shape => shape is GeometryBase held ? Some(held.GetBoundingBox(accurate: false)) : None).Strict();
    }

    private static bool IsValid(object item)
        => item switch {
            Plane plane => plane.IsValid,
            Line line => line.IsValid,
            Circle circle => circle.IsValid,
            Arc arc => arc.IsValid,
            Sphere sphere => sphere.IsValid,
            Cylinder cylinder => cylinder.IsValid,
            Box box => box.IsValid,
            BoundingBox bounds => bounds.IsValid,
            _ => true,
        };

    // --- [PAIRS]

    private IO<CrossingShapes> Met(Conditions conditions, object subject, Option<object> other)
        => (from first in Part(subject, Within)
            from second in other.Traverse(held => Part(held, WithinOther)).As()
            from met in second.Match(Some: held => Pair(conditions, first, held), None: () => first switch {
                Curve curve => Events(curve, () => (Intersection.CurveSelf(curve, conditions.Tolerances.Absolute), null, null), Across),
                Mesh mesh => Meshes(conditions, mesh, None),
                _ => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, Kind(first))),
            })
            select met).Bracket();

    private static IO<object> Part(object item, (Option<Interval> U, Option<Interval> V) within)
        => (item, within) switch {
            (_, ( { IsNone: true }, { IsNone: true })) => IO.pure(item),
            (Curve curve, (var span, { IsNone: true })) => IO.lift(() => curve.Subdomain(span)).Bind(held => Scopes.Acquired(Calls.Of(() => curve.Trim(held)))).Map(static object (piece) => piece),
            (Surface surface and not BrepFace, var (u, v)) =>
                Scopes.Acquired(Calls.Of(() => surface.Trim(u.IfNone(surface.Domain(0)), v.IfNone(surface.Domain(1))))).Map(static object (piece) => piece),
            _ => IO.fail<object>(Fault.Of(RhinoReason.Unsupported, (Kind(item), within))),
        };

    private IO<CrossingShapes> Pair(Conditions conditions, object first, object second)
        => (Direct(conditions, first, second) || Direct(conditions, second, first).Map(static met => met.Map(static found => found.Swapped())))
            .IfNone(() => (Lowered(conditions, first, second), Lowered(conditions, second, first)) switch {
                ( { IsNone: true }, { IsNone: true }) => IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Mismatched, (Kind(first), Kind(second)))),
                var (nearer, farther) =>
                    from one in nearer.IfNone(IO.pure(first))
                    from two in farther.IfNone(IO.pure(second))
                    from met in Pair(conditions, one, two)
                    select met,
            });

    private static Option<IO<object>> Lowered(Conditions conditions, object item, object against) {
        return (item, against) switch {
            (Circle circle, _) => Held(Calls.Of<GeometryBase>(() => new ArcCurve(circle))),
            (Arc arc, _) => Held(Calls.Of<GeometryBase>(() => new ArcCurve(arc))),
            (Sphere sphere, _) => Held(Calls.Of<GeometryBase>(sphere.ToBrep)),
            (Cylinder { IsFinite: true } cylinder, _) => Held(Calls.Of<GeometryBase>(() => cylinder.ToBrep(capBottom: false, capTop: false))),
            (Box box, _) => Held(Calls.Of<GeometryBase>(box.ToBrep)),
            (BoundingBox box, _) => Held(Calls.Of<GeometryBase>(box.ToBrep)),
            (Line line, GeometryBase shape) => Held(Calls.Of<GeometryBase>(() => Through(line, shape.GetBoundingBox(accurate: false)))),
            (GeometryBase shape and (Extrusion or SubD or BrepFace), _) => Some(BrepConversion.Scoped(shape).Map(static object (brep) => brep)),
            (GeometryBase shape and (Brep or Surface), Mesh) => Some(Meshed(conditions, shape).Map(static object (mesh) => mesh)),
            _ => None,
        };

        static Option<IO<object>> Held(IO<GeometryBase> made) => Some(Scopes.Acquired(made).Map(static object (shape) => shape));
    }

    private static LineCurve Through(Line line, BoundingBox box) {
        Line reach = line;
        _ = reach.ExtendThroughBox(box, line.Length);
        return new LineCurve(reach, line.ClosestParameter(reach.From), line.ClosestParameter(reach.To));
    }

    internal static IO<Mesh> Meshed(Conditions conditions, GeometryBase shape)
        => shape is Mesh mesh
            ? IO.pure(mesh)
            : use(() => new MeshingParameters { Tolerance = conditions.Tolerances.Absolute, SimplePlanes = true }).Bind(fine =>
                Scopes.Acquired(new Tessellation.Meshed { Meshing = Conversions.Present(conditions.Fidelity == Fidelity.Final, fine), Join = true }.Single(conditions, shape)));

    private static object Kind(object item) => item is GeometryBase shape ? shape.ObjectType : item.GetType();

    // --- [ROWS]

    private Option<IO<CrossingShapes>> Direct(Conditions conditions, object first, object second) {
        double tolerance = conditions.Tolerances.Absolute;
        double overlap = OverlapTolerance.IfNone(tolerance);
        return (first, second) switch {
            (Line line, Line other) => Exact(() => Intersection.LineLine(line, other, out double a, out double b, tolerance, finiteSegments: false)
                ? [new Contact(ContactKind.Transverse, line.PointAt(a)) { OnSubject = At(a), OnOther = At(b) }] : []),
            (Line line, Plane plane) => Exact(() => Intersection.LinePlane(line, plane, out double t) ? [On(line, ContactKind.Transverse, line.PointAt(t))]
                : double.Abs(plane.DistanceTo(line.From)) <= tolerance ? [new Contact(ContactKind.Overlap, new LineCurve(line))] : []),
            (Line line, Cylinder { IsFinite: false } cylinder) => Exact(() => Intersection.LineCylinder(line, cylinder, out Point3d near, out Point3d far) switch {
                LineCylinderIntersection.None => [],
                LineCylinderIntersection.Single => [On(line, ContactKind.Tangent, near)],
                LineCylinderIntersection.Multiple => [On(line, ContactKind.Transverse, near), On(line, ContactKind.Transverse, far)],
                LineCylinderIntersection.Overlap => [new Contact(ContactKind.Overlap, new LineCurve(line))],
            }),
            (Plane plane, Plane other) => Exact(() => Intersection.PlanePlane(plane, other, out Line line) ? [new Contact(ContactKind.Transverse, new LineCurve(line))]
                : double.Abs(plane.DistanceTo(other.Origin)) <= tolerance ? [new Contact(ContactKind.Overlap, other.Origin)] : []),
            (Curve curve, Curve other) => Some(Events(curve, () => (Intersection.CurveCurveValidate(curve, other, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), Across)),
            (Curve curve, Line line) => Some(Events(curve, () => (Intersection.CurveLine(curve, line, tolerance, overlap), null, null), Across)),
            (Curve curve, Plane plane) => Some(Events(curve, () => (Intersection.CurvePlane(curve, plane, tolerance), null, null), static _ => None)),
            (Curve curve, BrepFace face) => Some(Solid(curve, () => (Intersection.CurveBrepFace(curve, face, tolerance, out Curve[] shared, out Point3d[] points), shared, points, null))),
            (Curve curve, Surface surface and not Extrusion) =>
                Some(Events(curve, () => (Intersection.CurveSurfaceValidate(curve, surface, tolerance, overlap, out int[] invalid, out TextLog log), invalid, log), OnSurface)),
            (Curve curve, Brep brep) => Some(Solid(curve, () => (Intersection.CurveBrep(curve, brep, tolerance, out Curve[] shared, out Point3d[] points, out double[] at), shared, points, at))),
            (Curve curve, Mesh mesh) => Some(Pierced(conditions.Tolerances, curve, mesh)),
            (GeometryBase shape and not BrepFace, Plane plane) => Some(Drawn(() => (Intersection.GeometryPlane(shape, plane, tolerance, Join, doc: null, out Curve[] curves, out Point3d[] points), curves, points))),
            (Brep brep, Brep other) => Some(Drawn(() => (Intersection.BrepBrep(brep, other, tolerance, Join, out Curve[] curves, out Point3d[] points), curves, points))),
            (Brep brep, Surface surface and not (BrepFace or Extrusion)) =>
                Some(Drawn(() => (Intersection.BrepSurface(brep, surface, tolerance, Join, out Curve[] curves, out Point3d[] points), curves, points))),
            (Surface surface and not (BrepFace or Extrusion), Surface other and not (BrepFace or Extrusion)) => Some(Native.Available ? Read(conditions.Tolerances, surface, other)
                : OverlapTolerance.IsSome || FittingTolerance.IsSome ? IO.fail<CrossingShapes>(Fault.Of(RhinoReason.Unavailable, (OverlapTolerance, FittingTolerance)))
                : Drawn(() => (Intersection.SurfaceSurface(surface, other, tolerance, out Curve[] curves, out Point3d[] points), curves, points))),
            (Mesh mesh, Mesh other) => Some(Meshes(conditions, mesh, Some(other))),
            _ => None,
        };

        static Option<IO<CrossingShapes>> Exact(Func<Seq<Contact>> contacts) => Some(IO.lift(() => new CrossingShapes(contacts())));

        static Contact On(Line line, ContactKind kind, Point3d point) => new(kind, point) { OnSubject = At(line.ClosestParameter(point)) };
    }

    private static Option<ContactPlace> At(double t) => Some<ContactPlace>(new Interval(t, t));

    // --- [CURVES]

    private static IO<CrossingShapes> Events(Curve curve, Func<(CurveIntersections? Found, int[]? Invalid, TextLog? Log)> host, Func<IntersectionEvent, Option<ContactPlace>> place)
        => IO.lift(() => {
            (CurveIntersections? found, int[]? invalid, TextLog? log) = host();
            using CurveIntersections? events = found;
            using TextLog? report = log;
            FrozenSet<int> refused = Conversions.Rows(invalid).ToFrozenSet();
            Seq<(IntersectionEvent Met, int Index)> rows = Conversions.Rows(events).Map(static (row, index) => (Met: row, Index: index)).Strict();
            return new CrossingShapes(rows.Filter(row => !refused.Contains(row.Index)).Map(static row => row.Met).Map(met => met.IsOverlap
                ? new Contact(ContactKind.Overlap, met.PointA, met.PointA2) { Curve = Optional(curve.Trim(met.OverlapA)), OnSubject = Some<ContactPlace>(met.OverlapA), OnOther = place(met) }
                : new Contact(None, met.PointA) { OnSubject = At(met.ParameterA), OnOther = place(met) }).Strict()) {
                Refused = rows.Filter(row => refused.Contains(row.Index))
                    .Map<(Seq<int> At, Error Error)>(static row => (Seq(row.Index), Fault.Of(RhinoReason.Invalid, row.Met.PointA))).Strict(),
                Findings = Conversions.Present(report?.ToString()).Map(static Finding (text) => new Finding.Log(text)).ToSeq(),
            };
        });

    private static Option<ContactPlace> Across(IntersectionEvent found) => found.IsOverlap ? Some<ContactPlace>(found.OverlapB) : At(found.ParameterB);

    private static Option<ContactPlace> OnSurface(IntersectionEvent found) {
        found.SurfaceOverlapParameter(out Interval across, out Interval up);
        found.SurfacePointParameter(out double u, out double v);
        return Some<ContactPlace>(found.IsOverlap ? (across, up) : (new Interval(u, u), new Interval(v, v)));
    }

    private static IO<CrossingShapes> Solid(Curve curve, Func<(bool Accepted, Curve[]? Shared, Point3d[]? Points, double[]? Parameters)> host)
        => (from answer in Scopes.Captured(host, static result => result.Shared ?? [])
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, curve.ObjectType))
            let points = Conversions.Rows(answer.Points)
            from paired in IO.lift(Fault.Unless(answer.Parameters is null || points.Count == answer.Parameters.Length, RhinoReason.Mismatched, (points.Count, answer.Parameters?.Length)))
            from touches in IO.lift(() => Calls.Each(points, (point, index) => (answer.Parameters is { } known ? known[index] : Parameter(curve, point))
                .Map(t => new Contact(None, point) { OnSubject = At(t) })))
            from shared in IO.lift(() => Calls.Each(Conversions.Rows(answer.Shared), (piece, _) => (Parameter(curve, piece.PointAtStart), Parameter(curve, piece.PointAtEnd))
                .Apply((start, end) => new Contact(ContactKind.Overlap, piece) { OnSubject = Some<ContactPlace>(new Interval(start, end)) }).As()))
            select new CrossingShapes(touches + shared)).BracketFail();

    private static IO<CrossingShapes> Pierced(Tolerances tolerances, Curve curve, Mesh mesh)
        => (from polyline in curve is PolylineCurve supplied
                ? IO.pure(supplied)
                : Scopes.Acquired(Calls.Of(() => curve.TryGetPolyline(out Polyline line) ? new PolylineCurve(line) : curve.ToPolyline(tolerances.Absolute, tolerances.Angle, 0d, 0d)))
            from crossed in IO.lift(() => (Points: Conversions.Rows(Intersection.MeshPolylineSorted(mesh, polyline, out int[] faces)), Faces: Conversions.Rows(faces)))
            from paired in IO.lift(Fault.Unless(crossed.Points.Count == crossed.Faces.Count, RhinoReason.Mismatched, (crossed.Points.Count, crossed.Faces.Count)))
            from touches in IO.lift(() => Calls.Each(crossed.Points, (point, index) => Parameter(curve, point).Map(t => new Contact(None, curve.PointAt(t)) {
                OnSubject = At(t), OnOther = Some<ContactPlace>(crossed.Faces[index]),
            })))
            select new CrossingShapes(touches)).Bracket();

    private static Fin<double> Parameter(Curve curve, Point3d point) => curve.ClosestPoint(point, out double t) ? t : Fault.Of(RhinoReason.Declined, point);

    // --- [SURFACES]

    private static IO<CrossingShapes> Drawn(Func<(bool Accepted, Curve[]? Curves, Point3d[]? Points)> host)
        => (from answer in Scopes.Captured(host, static result => result.Curves ?? [])
            from accepted in IO.lift(Fault.Unless(answer.Accepted, RhinoReason.Declined, nameof(Crossing)))
            from curves in Calls.Many(() => answer.Curves ?? [], minimum: 0)
            select new CrossingShapes(curves.Map(static curve => new Contact(None, curve)) + Conversions.Rows(answer.Points).Map(static point => new Contact(None, point)))).BracketFail();

    [SupportedOSPlatform("macos")]
    private IO<CrossingShapes> Read(Tolerances tolerances, Surface first, Surface second)
        => (from made in Scopes.Captured(IO.lift(() => Crossed(tolerances, first, second)), static found => found.Curves.AsEnumerable())
            let rows = made.Rows.Map(static (row, index) => (Row: row, Index: index)).Strict()
            from contacts in IO.lift(() => Calls.Each(rows.Filter(static row => row.Row.kind is not rhino_surface_crossing_kind.unknown), (row, _) => Read(row.Row, made.Curves, first, row.Index)))
            select new CrossingShapes(contacts) {
                Refused = rows.Filter(static row => row.Row.kind is rhino_surface_crossing_kind.unknown)
                    .Map<(Seq<int> At, Error Error)>(static row => (Seq(row.Index), Fault.Of(RhinoReason.Unsupported, row.Row.kind))).Strict(),
            }).BracketFail();

    [SupportedOSPlatform("macos")]
    private unsafe Fin<(Seq<rhino_surface_crossing> Rows, Seq<Curve> Curves)> Crossed(Tolerances tolerances, Surface first, Surface second) {
        using RowReceiver<Seq<rhino_surface_crossing>> crossings = RowReceiver.Of<rhino_surface_crossing, rhino_surface_crossing>(this, static row => row);
        using RowReceiver<Seq<Curve>> curves = RowReceiver.Geometry(this, static made => Calls.Validated<Curve>(made.ValueUnsafe(), nameof(Crossing)));
        Fin<byte> called = curves.Explained(Native.Value<byte>(this, _ => {
            rhino_surface_limits everywhere = new() { u = Interval.Unset, v = Interval.Unset };
            rhino_surface_intersection options = new() {
                tolerance = tolerances.Absolute, overlap_tolerance = OverlapTolerance.IfNone(0d), fitting_tolerance = FittingTolerance.IfNone(0d), a = everywhere, b = everywhere,
            };
            return ModelingNative.rhino_surface_crossings_read(
                (ON_Geometry*)Interop.NativeGeometryConstPointer(first), (ON_Geometry*)Interop.NativeGeometryConstPointer(second), &options, crossings.Rows, curves.Rows);
        }, first, second));
        return from rows in crossings.Take(called)
               from held in curves.Take(called)
               select (rows, held);
    }

    private static Fin<Contact> Read(rhino_surface_crossing row, Seq<Curve> curves, Surface surface, int index) {
        return Conversions.Known(row.kind).Bind(Fin<Contact> (kind) => kind switch {
            rhino_surface_crossing_kind.transverse => Along(ContactKind.Transverse),
            rhino_surface_crossing_kind.tangent => Along(ContactKind.Tangent),
            rhino_surface_crossing_kind.overlap => Along(ContactKind.Overlap),
            rhino_surface_crossing_kind.transverse_point => Touching(ContactKind.Transverse),
            rhino_surface_crossing_kind.tangent_point => Touching(ContactKind.Tangent),
            rhino_surface_crossing_kind.unknown => Fault.Of(RhinoReason.Unsupported, kind, index),
        });

        Fin<Contact> Along(ContactKind kind)
            => (Held(row.curve_3d), Held(row.curve_a), Held(row.curve_b)).Apply((space, first, second) =>
                (space.Map(along => new Contact(kind, along)) || first.Map(along => new Contact(kind, On(along.PointAtStart), On(along.PointAtEnd))))
                    .IfNone(() => new Contact(kind, row.point)) with { OnSubject = first.Map<ContactPlace>(static along => along), OnOther = second.Map<ContactPlace>(static along => along) }).As();

        Fin<Contact> Touching(ContactKind kind) => new Contact(kind, row.point) { OnSubject = Place(row.uv_a), OnOther = Place(row.uv_b) };

        Point3d On(Point3d at) => surface.PointAt(at.X, at.Y);

        static Option<ContactPlace> Place(Vector2d uv) => new Point2d(uv) is { IsValid: true } at ? Some<ContactPlace>((new Interval(at.X, at.X), new Interval(at.Y, at.Y))) : None;

        Fin<Option<Curve>> Held(int at) => at switch {
            -1 => Option<Curve>.None,
            >= 0 when at < curves.Count => Some(curves[at]),
            _ => Fault.Of(RhinoReason.OutOfRange, at, index),
        };
    }

    // --- [MESHES]

    private IO<CrossingShapes> Meshes(Conditions conditions, Mesh first, Option<Mesh> second)
        => (from log in use(static () => new TextLog())
            from token in cancelToken
            from met in IO.lift(Fin<CrossingShapes> () => {
                double tolerance = conditions.Tolerances.MeshIntersection;
                IProgress<double>? progress = conditions.Progress.ValueUnsafe();
                Polyline[] crossed;
                Polyline[] shared;
                Mesh merged;
                bool accepted = second.ToSeq() is [var against]
                    ? Intersection.MeshMeshTwoSets([first], [against], tolerance, out crossed, Overlaps, out shared, OverlapMesh, out merged, log, token, progress)
                    : first.GetSelfIntersections(tolerance, out crossed, Overlaps, out shared, OverlapMesh, out merged, log, token, progress);
                Option<string> message = Conversions.Present(log.ToString());
                CrossingShapes made = new(Traced(ContactKind.Transverse, crossed) + Traced(ContactKind.Overlap, shared)) {
                    OverlapMeshes = Optional(merged).ToSeq(),
                    Findings = message.Map(static Finding (text) => new Finding.Log(text)).ToSeq(),
                };
                return accepted && !token.IsCancellationRequested ? made : Calls.Disposed(Seq<IDisposable>(made)).Return(token.IsCancellationRequested
                    ? Errors.Cancelled
                    : Fault.Of(RhinoReason.Declined, nameof(Crossing), inner: message.Map(static text => Error.New(text))));
            })
            select met).Bracket();

    private static Seq<Contact> Traced(ContactKind kind, Polyline[]? lines) => Conversions.Rows(lines).Map(line => new Contact(kind, new PolylineCurve(line))).Strict();

    [Description("Which of them meet or come within the clearance, with one contact for each two and no curves. A shape that is no mesh is held to its mesh")]
    public IO<Seq<Contact>> Pairs(Conditions conditions, Operand subject, double clearance = 0d, Option<int> most = default)
        => IO.lift(Fault.Unless(clearance is >= 0d and < double.PositiveInfinity && most.ForAll(static count => count > 0), RhinoReason.OutOfRange, (clearance, most)))
            .Bind(_ => clearance > 0d ? Near(conditions, subject, clearance, most) : Predicate(conditions, subject, (first, second, log, token) => (
                Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, !Overlaps, out IntersectingMeshPair[] pairs, log, token),
                Conversions.Rows(pairs).Take(most.IfNone(int.MaxValue)).Map(pair => new Contact(None, first[pair.MeshIndexA].Faces.GetFaceCenter(pair.FaceIndexA)) {
                    Subject = pair.MeshIndexA, Other = pair.MeshIndexB, OnSubject = Some<ContactPlace>(pair.FaceIndexA), OnOther = Some<ContactPlace>(pair.FaceIndexB),
                }).Strict())));

    public IO<bool> Any(Conditions conditions, Operand subject, double clearance = 0d)
        => clearance is 0d
            ? Predicate(conditions, subject, (first, second, log, token) => {
                bool found = Intersection.MeshMeshPredicate(first, second, conditions.Tolerances.MeshIntersection, !Overlaps, log, token);
                return (found, found);
            })
            : Pairs(conditions, subject, clearance, 1).Map(static found => !found.IsEmpty);

    private IO<T> Predicate<T>(Conditions conditions, Operand subject, Func<Seq<Mesh>, IEnumerable<Mesh>?, TextLog, CancellationToken, (bool Found, T Result)> read)
        => OnMeshes(conditions, subject, (first, second, token) =>
            from built in IO.lift(() => Native.Available ? Search.Indexed([.. first, .. second.IfNone([])], token) : unit)
            from answer in IO.lift(Fin<T> () => {
                using TextLog log = new();
                (bool found, T result) = read(first, second.Map(static meshes => meshes.AsEnumerable()).ValueUnsafe(), log, token);
                return token.IsCancellationRequested ? Errors.Cancelled : found ? result : Conversions.Unreported(log.ToString()).Map(_ => result);
            })
            select answer);

    private IO<Seq<Contact>> Near(Conditions conditions, Operand subject, double clearance, Option<int> most)
        => OnMeshes(conditions, subject, (first, second, token) => {
            Seq<(Mesh Mesh, object Source, int Index)> subjects = Distinct(first, subject.Geometry);
            Option<Seq<(Mesh Mesh, object Source, int Index)>> others = second.Map(meshes => Distinct(meshes, Other.Map(static other => other.Geometry).IfNone([])));
            return from candidates in Search.Overlaps(Boxes(subjects), clearance, others.Map(Boxes))
                   from found in IO.lift(() => toSeq(candidates.AsEnumerable()
                       .TakeWhile(_ => !token.IsCancellationRequested)
                       .Select(pair => (A: subjects[pair.First], B: others.IfNone(subjects)[pair.Second]))
                       .Where(static pair => !ReferenceEquals(pair.A.Source, pair.B.Source))
                       .SelectMany(pair => MeshClash.Search(pair.A.Mesh, pair.B.Mesh, clearance, 1)
                           .Where(static clash => clash.MeshA is not null && clash.MeshB is not null)
                           .Select(clash => new Contact(None, clash.ClashPoint) { Subject = pair.A.Index, Other = pair.B.Index }))
                       .Take(most.IfNone(int.MaxValue))).Strict())
                   from completed in token.Active
                   select found;
        });

    private IO<T> OnMeshes<T>(Conditions conditions, Operand subject, Func<Seq<Mesh>, Option<Seq<Mesh>>, CancellationToken, IO<T>> read) {
        return Detached(subject, (subjects, others) =>
            from token in cancelToken
            from first in subjects.MapM(Body)
            from second in others.Traverse(items => items.MapM(Body)).As()
            from answer in read(first, second, token)
            select answer);

        IO<Mesh> Body(object item)
            => item is GeometryBase shape and (Mesh or Brep or Surface or SubD)
                ? Meshed(conditions, shape)
                : Lowered(conditions, item, item).Match(Some: lowered => lowered.Bind(Body), None: () => IO.fail<Mesh>(Fault.Of(RhinoReason.Mismatched, Kind(item))));
    }

    private static Seq<(Mesh Mesh, object Source, int Index)> Distinct(Seq<Mesh> meshes, Seq<GeometryBase> sources)
        => toSeq(meshes.Map((mesh, index) => (Mesh: mesh, Source: sources.IsEmpty ? mesh : (object)sources[index], Index: index))
            .DistinctBy(static row => row.Source, ReferenceEqualityComparer.Instance)).Strict();

    private static Seq<BoundingBox> Boxes(Seq<(Mesh Mesh, object Source, int Index)> meshes) => meshes.Map(static row => row.Mesh.GetBoundingBox(accurate: false)).Strict();
}
