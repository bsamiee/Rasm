using System.Runtime.CompilerServices;
using Rasm.Geometry;
using Rasm.Rhino.Document.Units;
using Rhino.Geometry.Morphs;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MorphKind {
    public sealed record Bend(Point3d Start, Point3d End, Point3d Through, Option<double> Angle, bool Straight, bool Symmetric) : MorphKind;

    public sealed record Flow(Curve Base, Curve Target, bool ReverseBase, bool ReverseTarget, bool PreventStretching) : MorphKind;

    public sealed record Maelstrom(Plane Plane, double Radius0, double Radius1, double Angle) : MorphKind;

    public sealed record Splop(Plane Plane, Surface Surface, Point2d Parameter, Option<double> Scale, Option<double> Angle) : MorphKind;

    public sealed record Sporph(Surface Source, Surface Target, Option<(Point2d Source, Point2d Target)> Parameters, Option<Vector3d> ConstrainNormal) : MorphKind;

    public sealed record StretchToLength(Point3d Start, Point3d End, double Length) : MorphKind;

    public sealed record StretchToPoint(Point3d Start, Point3d End, Point3d NewEnd) : MorphKind;

    public sealed record Taper(Point3d Start, Point3d End, double StartRadius, double EndRadius, bool Flat, bool Infinite) : MorphKind;

    public sealed record Space(SpaceMorph Morph) : MorphKind;

    public sealed record Cage(Mesh Reference, Mesh Target) : MorphKind;

    public sealed record Curves(NurbsCurve Origin, NurbsCurve Target) : MorphKind;

    public sealed record Control(MorphControl Source) : MorphKind;

    public sealed record Sequence(Seq<MorphKind> Parts) : MorphKind;

    public sealed record Point(Func<Point3d, Point3d> Map) : MorphKind;

    public sealed record Lattice(Box Reference, BezierVolume Volume) : MorphKind;

    public sealed record Along(SweepRail Source, SweepRail Target, Spacing Sampling) : MorphKind {
        public LawPlacement Placement { get; init; } = new();
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class PointSpaceMorph(Func<Point3d, Point3d> map) : SpaceMorph {

    // --- [STATE]

    private readonly Atom<Fin<Unit>> _outcome = Atom(Fin.Succ(unit));

    // --- [POINTS]

    internal Func<Point3d, Point3d> Map { get; } = map;

    public override Point3d MorphPoint(Point3d point) =>
        Try.lift(() => _outcome.Value.IsFail ? point : Map(point)).Run().IfFail(error => {
            _outcome.Swap(held => held.Bind(Fin<Unit> (_) => error));
            return point;
        });

    // --- [MORPHS]

    internal static Fin<bool> Applied(SpaceMorph morph, Func<bool> apply) =>
        morph is PointSpaceMorph { _outcome: var outcome }
            ? outcome.Swap(static _ => unit).Map(_ => apply()).Bind(accepted => outcome.Value.Map(_ => accepted))
            : apply();
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Morphs {

    // --- [GEOMETRY]

    public static IO<Seq<T>> Morph<T>(Tolerances tolerances, Seq<T> targets, MorphKind kind, bool preserveStructure, bool quickPreview) where T : GeometryBase =>
        Configured(kind, tolerances, preserveStructure, quickPreview).Bind(morph => Products.Each(targets
            .Map((target, index) => Morphed(target, index, morph, preserveStructure)))).Bracket();

    public static IO<Seq<Plane>> Morph(Tolerances tolerances, Seq<Plane> planes, MorphKind kind, bool quickPreview) =>
        (from morph in Configured(kind, tolerances, preserveStructure: false, quickPreview)
         from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
         from morphed in IO.lift(Products.Each(planes, (plane, index) => PointSpaceMorph.Applied(space, () => space.Morph(ref plane))
             .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, plane, index)).Map(_ => plane)))
         select morphed).Bracket();

    public static IO<Seq<Point3d>> MorphPoint(Tolerances tolerances, Seq<Point3d> points, MorphKind kind) =>
        Mapped(kind, tolerances).Bind(map => IO.lift(() => points.Map(map).Strict())).Bracket();

    private static IO<T> Morphed<T>(T target, int index, Either<MorphControl, SpaceMorph> morph, bool preserveStructure) where T : GeometryBase =>
        target switch {
            Surface surface and not Extrusion when !preserveStructure => Transformations.Successor<T>(Products.Of(surface.ToBrep)
                .Bind(brep => Moved(brep, index, morph))
                .Bind(static brep => Products.Of<GeometryBase>(brep.Faces[0].DuplicateSurface))),
            _ => Products.Copied(target)
                .Bind(copy => Transformations.Deformable(copy, index))
                .Bind(deformable => Moved(deformable, index, morph)),
        };

    private static IO<T> Moved<T>(T subject, int index, Either<MorphControl, SpaceMorph> morph) where T : GeometryBase =>
        IO.lift(() => morph.Match(
                Left: control => control.Morph(subject),
                Right: space => PointSpaceMorph.Applied(space, () => space.Morph(subject)))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, subject.ObjectType, index))
            .Bind(Fin<T> (_) => subject.IsValidWithLog(out string log) ? subject : Fault.Of(RhinoReason.Invalid, subject.ObjectType, index, Error.New(log))));

    // --- [MORPHERS]

    private static IO<Either<MorphControl, SpaceMorph>> Configured(MorphKind kind, Tolerances tolerances, bool preserveStructure, bool quickPreview) =>
        from morph in Made(kind, tolerances)
        let settings = (tolerances.Absolute, quickPreview, preserveStructure)
        from configured in morph.Match(
            Left: control => Products.Changed(() => (control.SpaceMorphTolerance, control.QuickPreview, control.PreserveStructure), value => (control.SpaceMorphTolerance, control.QuickPreview, control.PreserveStructure) = value, settings),
            Right: space => Products.Changed(() => (space.Tolerance, space.QuickPreview, space.PreserveStructure), value => (space.Tolerance, space.QuickPreview, space.PreserveStructure) = value, settings))
        select morph;

    private static IO<Func<Point3d, Point3d>> Mapped(MorphKind kind, Tolerances tolerances) =>
        from morph in Made(kind, tolerances)
        from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
        select space is PointSpaceMorph managed ? managed.Map : space.MorphPoint;

    private static IO<Either<MorphControl, SpaceMorph>> Made(MorphKind kind, Tolerances tolerances) =>
        kind.Switch(
            tolerances,
            bend: static (_, of) => Hosted(() => new BendSpaceMorph(of.Start, of.End, of.Through, Conversions.Unset(of.Angle), of.Straight, of.Symmetric), static morph => morph.IsValid),
            flow: static (_, of) => Hosted(() => new FlowSpaceMorph(of.Base, of.Target, of.ReverseBase, of.ReverseTarget, of.PreventStretching), static morph => morph.IsValid),
            maelstrom: static (_, of) => Hosted(() => new MaelstromSpaceMorph(of.Plane, of.Radius0, of.Radius1, of.Angle), static morph => morph.IsValid),
            splop: static (_, of) => Hosted(() => new SplopSpaceMorph(of.Plane, of.Surface, of.Parameter, Conversions.Unset(of.Scale), Conversions.Unset(of.Angle)), static morph => morph.IsValid),
            sporph: static (_, of) => Hosted(
                () => of.Parameters.IfNone((Point2d.Unset, Point2d.Unset)) switch {
                    var (source, target) => new SporphSpaceMorph(of.Source, of.Target, source, target) { ConstrainNormal = Conversions.Unset(of.ConstrainNormal) },
                },
                static morph => morph.IsValid),
            stretchToLength: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.Length), static morph => morph.IsValid),
            stretchToPoint: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.NewEnd), static morph => morph.IsValid),
            taper: static (_, of) => Hosted(() => new TaperSpaceMorph(of.Start, of.End, of.StartRadius, of.EndRadius, of.Flat, of.Infinite), static morph => morph.IsValid),
            space: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(of.Morph)),
            cage: static (_, of) => Hosted(() => new MeshCageMorph(of.Reference, of.Target), static morph => morph.IsValid),
            curves: static (held, of) => use(() => new MorphControl(of.Origin, of.Target)).Bind(control => Made(new MorphKind.Control(control), held)),
            control: static (_, of) => Products.Accepted(() => of.Source.IsValid).Map(_ => Left<MorphControl, SpaceMorph>(of.Source)),
            sequence: static (held, of) => Products.Each(of.Parts.Map(part => Mapped(part, held)))
                .Map(static chain => Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => chain.Fold(point, static (at, part) => part(at))))),
            point: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(new PointSpaceMorph(of.Map))),
            lattice: static (_, of) =>
                from valid in Products.Accepted(() => of.Reference.IsValid)
                let local = Transform.PlaneToPlane(of.Reference.Plane, Plane.WorldXY)
                select Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => (local * point) switch {
                    var at => of.Volume.At(new(of.Reference.X.NormalizedParameterAt(at.X), of.Reference.Y.NormalizedParameterAt(at.Y), of.Reference.Z.NormalizedParameterAt(at.Z))).ToPoint3d(),
                })),
            along: static (held, of) =>
                from source in IO.lift(() => new Frames.Along(of.Source, of.Sampling).Stations(held))
                from target in IO.lift(new Frames.Along(of.Target, new Spacing.Lengths(source.Map(static station => station.Normalized))).Stations(held))
                from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                let parameters = source.Map(static station => station.Parameter).ToArray()
                let length = of.Source.Path.GetLength()
                select Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => Flowed(of, parameters, length, source, target, point))));

    private static Point3d Flowed(MorphKind.Along of, double[] parameters, double length, Seq<Station> source, Seq<Station> target, Point3d point) =>
        length > 0d
        && of.Source.Path.ClosestPoint(point, out double t)
        && of.Source.Path.GetLength(new Interval(of.Source.Path.Domain.T0, t)) / length is var normalized
        && of.Target.Path.NormalizedLengthParameter(normalized, out double onTarget)
        && System.Array.BinarySearch(parameters, t) switch { >= 0 and var exact => exact, var insert => Math.Max(~insert - 1, 0) } is var station
            ? of.Placement.At(Transported(of.Source.Path, source[station].Frame, t), Transported(of.Target.Path, target[station].Frame, onTarget), normalized) * point
            : point;

    private static Plane Transported(Curve path, Plane frame, double t) =>
        path.TangentAt(t) switch {
            var tangent => new Plane(path.PointAt(t), frame.XAxis - (frame.XAxis * tangent * tangent), Vector3d.CrossProduct(tangent, frame.XAxis)),
        };

    private static IO<Either<MorphControl, SpaceMorph>> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where TMorph : SpaceMorph, IDisposable =>
        from morph in use(create)
        from accepted in Products.Accepted(() => valid(morph), member, line)
        select Right<MorphControl, SpaceMorph>(morph);
}
