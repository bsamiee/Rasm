using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.Geometry;
using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Objects;
using Rhino;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;

namespace Rasm.Rhino.Modeling;

// --- [MODELS] --------------------------------------------------------------------------

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record BendExtent {
    public sealed record ThroughPoint : BendExtent;

    public sealed record Spine : BendExtent;

    public sealed record Angle(double Radians) : BendExtent;
}

[RegularUnion(MapMethods = SwitchMapMethodsGeneration.None)]
public abstract partial record MorphKind {
    public sealed record Bend(Line Axis, Point3d Through, BendExtent Extent, bool Symmetric) : MorphKind {
        public bool NonAttenuated { get; init; }
    }

    public sealed record Flow(Curve Base, Curve Target, bool ReverseBase, bool ReverseTarget, bool PreventStretching) : MorphKind {
        public Option<Surface> Onto { get; init; }
        public Option<Interval> Radii { get; init; }
        public bool Stairlike { get; init; }
    }

    public sealed record Twist(Line Axis, double Radians, bool Infinite) : MorphKind;

    public sealed record Maelstrom(Plane Plane, double Radius0, double Radius1, double Angle) : MorphKind;

    public sealed record Splop(Plane Plane, Surface Surface, Point2d Parameter, Option<double> Scale, Option<double> Angle) : MorphKind;

    public sealed record Sporph(Surface Source, Surface Target, Option<(Point2d Source, Point2d Target)> Parameters, Option<Vector3d> ConstrainNormal) : MorphKind;

    public sealed record StretchToLength(Point3d Start, Point3d End, double Length) : MorphKind;

    public sealed record StretchToPoint(Point3d Start, Point3d End, Point3d NewEnd) : MorphKind;

    public sealed record Taper(Point3d Start, Point3d End, double StartRadius, double EndRadius, bool Flat, bool Infinite) : MorphKind;

    public sealed record Space(SpaceMorph Morph) : MorphKind;

    public sealed record Cage(Mesh Reference, Mesh Target) : MorphKind;

    public sealed record Curves(NurbsCurve Origin, NurbsCurve Target) : MorphKind;

    public sealed record Surfaces(Surface Origin, Surface Target) : MorphKind;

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

    internal static PointSpaceMorph Configured(SpaceMorph morph, rasm_rhino_morph_settings settings) =>
        new(point => MappedPoint(morph, point)) {
            Tolerance = settings.tolerance,
            PreserveStructure = settings.preserve_structure,
            QuickPreview = settings.quick_preview,
        };

    internal static Point3d MappedPoint(SpaceMorph morph, Point3d point) =>
        morph is PointSpaceMorph managed ? managed.Map(point) : morph.MorphPoint(point);

    internal static Fin<bool> Applied(SpaceMorph morph, Func<bool> apply) =>
        morph is PointSpaceMorph { _outcome: var outcome }
            ? outcome.Swap(static _ => unit).Map(_ => apply()).Bind(accepted => outcome.Value.Map(_ => accepted))
            : apply();
}

file sealed class MorphBatch : IDisposable {
    private readonly System.Collections.Generic.HashSet<GeometryBase> _owned = [with(ReferenceEqualityComparer.Instance)];

    public T Add<T>(T geometry) where T : GeometryBase {
        _owned.Add(geometry);
        return geometry;
    }

    public IO<GeometryBase> Stage<T>(T target, int index, rasm_rhino_morph_settings settings) where T : GeometryBase =>
        from documentOwned in IO.lift(() => target.IsDocumentControlled)
        let prepare = target switch {
            Surface surface and not Extrusion when !settings.preserve_structure => Products.Of<GeometryBase>(surface.ToBrep).Map(Add),
            _ => from copy in Products.Copied(target).Map(Add)
                 from deformable in Transformations.Deformable(copy, index)
                 select (GeometryBase)Add(deformable),
        }
        from staged in documentOwned ? prepare.OnUiThread() : prepare
        select staged;

    public Seq<T> Transfer<T>(Seq<T> geometry) where T : GeometryBase {
        geometry.Iter(part => _owned.Remove(part));
        return geometry;
    }

    public void Dispose() {
        toSeq(_owned).Iter(static geometry => geometry.Dispose());
        _owned.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Morphs {

    // --- [GEOMETRY]

    public static IO<Seq<T>> Morph<T>(Tolerances tolerances, Seq<T> targets, MorphKind kind, bool preserveStructure, bool quickPreview) where T : GeometryBase =>
        (from morph in Made(kind, tolerances)
         from owned in use(static () => new MorphBatch())
         let settings = Settings(tolerances, preserveStructure, quickPreview)
         from staged in targets.Map((target, index) => owned.Stage(target, index, settings)).TraverseM(static stage => stage).As()
         from applied in morph.Match(
             Left: control => IO.lift(() => ControlApply(control, settings, staged)),
             Right: space => NativeAvailable && NativeGeometryMorph.CanBorrow(space)
                 ? IO.lift(() => NativeApply(space, staged, settings))
                 : IO.lift(() => Applied(PointSpaceMorph.Configured(space, settings), staged)))
         from validated in staged.Map((geometry, index) =>
             from valid in IO.lift(() => geometry.IsValidWithLog(out string log)
                 ? Fin.Succ(unit)
                 : Fault.Of(RhinoReason.Invalid, geometry.ObjectType, index, Error.New(log)))
             from result in targets[index] is Surface and not Extrusion && geometry is Brep brep
                 ? Products.Of<GeometryBase>(brep.Faces[0].DuplicateSurface).Map(owned.Add)
                 : IO.pure(geometry)
             from typed in IO.lift(Conversions.Cast<T>(result, result.ObjectType))
             select typed).TraverseM(static validate => validate).As()
         select owned.Transfer(validated)).Bracket();

    public static IO<Seq<Plane>> Morph(Tolerances tolerances, Seq<Plane> planes, MorphKind kind, bool quickPreview) =>
        (from morph in Made(kind, tolerances)
         from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
         let settings = Settings(tolerances, preserveStructure: false, quickPreview)
         from morphed in NativeAvailable && NativeGeometryMorph.CanBorrow(space)
             ? NativePlanes(space, planes, settings)
             : IO.lift(() => {
                 PointSpaceMorph configured = PointSpaceMorph.Configured(space, settings);
                 return Products.Each<Plane, Plane>(planes, (plane, index) => PointSpaceMorph.Applied(configured, () => configured.Morph(ref plane))
                     .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, plane, index)).Map(_ => plane));
             })
         select morphed).Bracket();

    public static IO<Seq<Point3d>> MorphPoint(Tolerances tolerances, Seq<Point3d> points, MorphKind kind) =>
        (from morph in Made(kind, tolerances)
         from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
         from morphed in NativeAvailable && NativeGeometryMorph.CanBorrow(space)
             ? NativePoints(space, points)
             : IO.lift(() => points.Map(point => PointSpaceMorph.MappedPoint(space, point)).Strict())
         select morphed).Bracket();

    private static Fin<Unit> Applied(SpaceMorph morph, Seq<GeometryBase> subjects) =>
        Products.Each(subjects, (geometry, index) => PointSpaceMorph.Applied(morph, () => morph.Morph(geometry))
            .Bind(accepted => Fault.Unless(accepted, RhinoReason.Declined, geometry.ObjectType, index))).Map(static _ => unit);

    private static Fin<Unit> ControlApply(MorphControl control, rasm_rhino_morph_settings settings, Seq<GeometryBase> subjects) {
        lock (control) {
            (double, bool, bool) previous = (control.SpaceMorphTolerance, control.PreserveStructure, control.QuickPreview);
            try {
                (control.SpaceMorphTolerance, control.PreserveStructure, control.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview);
                return Products.Each(subjects, (geometry, index) => Fault.Unless(control.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index)).Map(static _ => unit);
            } finally {
                (control.SpaceMorphTolerance, control.PreserveStructure, control.QuickPreview) = previous;
            }
        }
    }

    // --- [MORPHERS]

    private static IO<Either<MorphControl, SpaceMorph>> Made(MorphKind kind, Tolerances tolerances) =>
        kind.Switch(
            tolerances,
            bend: static (_, of) => of.Extent.Switch(
                of,
                throughPoint: static (bend, _) => Bent(bend, RhinoMath.UnsetValue, straight: false),
                spine: static (bend, _) => Bent(bend, RhinoMath.UnsetValue, straight: true),
                angle: static (bend, extent) =>
                    IO.lift(() => Fault.Unless(RhinoMath.IsValidDouble(extent.Radians), RhinoReason.Invalid, extent))
                        .Bind(_ => Bent(bend, extent.Radians, straight: true))),
            flow: static (_, of) => of.Onto.IsSome || of.Radii.IsSome || of.Stairlike
                ? NativeAvailable ? NativeFlow(of) : IO.fail<Either<MorphControl, SpaceMorph>>(Fault.Of(RhinoReason.Unsupported, of))
                : Hosted(() => new FlowSpaceMorph(of.Base, of.Target, of.ReverseBase, of.ReverseTarget, of.PreventStretching), static morph => morph.IsValid),
            twist: static (_, of) => Hosted(() => new TwistSpaceMorph { TwistAxis = of.Axis, TwistAngleRadians = of.Radians, InfiniteTwist = of.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians)),
            maelstrom: static (_, of) => Hosted(() => new MaelstromSpaceMorph(of.Plane, of.Radius0, of.Radius1, of.Angle), static morph => morph.IsValid),
            splop: static (_, of) => Hosted(() => new SplopSpaceMorph(of.Plane, of.Surface, of.Parameter, Conversions.Unset(of.Scale), Conversions.Unset(of.Angle)), static morph => morph.IsValid),
            sporph: static (_, of) =>
                from parameters in IO.pure(of.Parameters.IfNone((Point2d.Unset, Point2d.Unset)))
                from morph in Hosted(() => new SporphSpaceMorph(of.Source, of.Target, parameters.Source, parameters.Target) {
                    ConstrainNormal = Conversions.Unset(of.ConstrainNormal),
                }, static morph => morph.IsValid)
                select morph,
            stretchToLength: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.Length), static morph => morph.IsValid),
            stretchToPoint: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.NewEnd), static morph => morph.IsValid),
            taper: static (_, of) => Hosted(() => new TaperSpaceMorph(of.Start, of.End, of.StartRadius, of.EndRadius, of.Flat, of.Infinite), static morph => morph.IsValid),
            space: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(of.Morph)),
            cage: static (_, of) => Hosted(() => new MeshCageMorph(of.Reference, of.Target), static morph => morph.IsValid),
            curves: static (held, of) => use(() => new MorphControl(of.Origin, of.Target)).Bind(control => Made(new MorphKind.Control(control), held)),
            surfaces: static (held, of) => NativeAvailable
                ? use(new CageControl.Surfaces(of.Origin, of.Target).Create([])).Bind(control => Made(new MorphKind.Control(control), held))
                : IO.fail<Either<MorphControl, SpaceMorph>>(Fault.Of(RhinoReason.Unsupported, of)),
            control: static (_, of) => NativeAvailable ? NativeControl(of.Source)
                : Products.Accepted(() => of.Source.IsValid).Map(_ => Left<MorphControl, SpaceMorph>(of.Source)),
            sequence: static (held, of) =>
                from parts in Products.Each(of.Parts.Map(part => Made(part, held).Bind(plan =>
                    IO.lift(plan.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, part))))))
                from lowered in NativeAvailable && AreNative(parts)
                    ? NativeSequence(parts)
                    : IO.pure(Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => parts.Fold(point, static (at, part) => PointSpaceMorph.MappedPoint(part, at)))))
                select lowered,
            point: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(new PointSpaceMorph(of.Map))),
            lattice: static (_, of) => NativeAvailable ? NativeLattice(of) :
                from valid in Products.Accepted(() => of.Reference.IsValid)
                let local = Transform.PlaneToPlane(of.Reference.Plane, Plane.WorldXY)
                select Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => {
                    Point3d at = local * point;
                    return of.Volume.At(new(of.Reference.X.NormalizedParameterAt(at.X), of.Reference.Y.NormalizedParameterAt(at.Y), of.Reference.Z.NormalizedParameterAt(at.Z))).ToPoint3d();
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

    private static Plane Transported(Curve path, Plane frame, double t) {
        Vector3d tangent = path.TangentAt(t);
        return new(path.PointAt(t), frame.XAxis - (frame.XAxis * tangent * tangent), Vector3d.CrossProduct(tangent, frame.XAxis));
    }

    private static IO<Either<MorphControl, SpaceMorph>> Bent(MorphKind.Bend bend, double angle, bool straight) =>
        !bend.NonAttenuated
            ? Hosted(() => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, angle, straight, bend.Symmetric), static morph => morph.IsValid)
            : NativeAvailable ? NativeDefinition(bend, new() {
                kind = rasm_rhino_morph_kind.bend,
                source = new() {
                    bend = new() {
                        spine = bend.Axis,
                        through = bend.Through,
                        angle_degrees = RhinoMath.IsValidDouble(angle) ? RhinoMath.ToDegrees(angle) : angle,
                        straight = straight,
                        symmetric = bend.Symmetric,
                        non_attenuated = true,
                    },
                },
            })
            : IO.fail<Either<MorphControl, SpaceMorph>>(Fault.Of(RhinoReason.Unsupported, bend));

    // --- [NATIVE]

    [SupportedOSPlatformGuard("macos")]
    private static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    [SupportedOSPlatform("macos")]
    private static bool AreNative(Seq<SpaceMorph> parts) => parts.ForAll(NativeGeometryMorph.CanBorrow);

    private static rasm_rhino_morph_settings Settings(Tolerances tolerances, bool preserveStructure, bool quickPreview) =>
        new() { tolerance = tolerances.Absolute, preserve_structure = preserveStructure, quick_preview = quickPreview };

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeDefinition(object subject, rasm_rhino_morph_definition definition) =>
        NativeGeometryMorph.Create(subject, (_, made) => {
            rasm_rhino_morph_definition input = definition;
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeControl(MorphControl control) =>
        NativeGeometryMorph.Create(control.ObjectType, (_, made) => {
            rasm_rhino_morph_definition input = new() {
                kind = rasm_rhino_morph_kind.control,
                source = new() { control = (void*)Interop.NativeGeometryConstPointer(control) },
            };
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }, geometries: [control]).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeFlow(MorphKind.Flow flow) =>
        NativeGeometryMorph.Create(flow, (_, made) => {
            Surface? surface = flow.Onto.ValueUnsafe();
            rasm_rhino_morph_definition input = new() {
                kind = rasm_rhino_morph_kind.flow,
                source = new() {
                    flow = new() {
                        origin = (void*)Interop.NativeGeometryConstPointer(flow.Base),
                        target = (void*)Interop.NativeGeometryConstPointer(flow.Target),
                        surface = surface is null ? null : (void*)Interop.NativeGeometryConstPointer(surface),
                        radii = flow.Radii.IfNone(Interval.Unset),
                        reverse_origin = flow.ReverseBase, reverse_target = flow.ReverseTarget, prevent_stretching = flow.PreventStretching, stairlike = flow.Stairlike,
                    },
                },
            };
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }, geometries: [flow.Base, flow.Target, .. flow.Onto.ToSeq()]).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeSequence(Seq<SpaceMorph> parts) =>
        from held in parts.TraverseM(static part => use(() => new NativeGeometryMorph.Borrowed(part))).As()
        from sequence in NativeGeometryMorph.Create(parts.Count, (_, made) => {
            nint[] handles = [.. held.Map(static part => part.Address)];
            fixed (nint* first = handles) {
                rasm_rhino_morph_definition definition = new() {
                    kind = rasm_rhino_morph_kind.sequence,
                    source = new() { sequence = new() { morphs = (void**)first, count = (nuint)handles.Length } },
                };
                return NativeMethods.rasm_rhino_morph_create(&definition, (void**)made);
            }
        }, parts)
        select Right<MorphControl, SpaceMorph>(sequence);

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeLattice(MorphKind.Lattice lattice) =>
        from valid in Products.Accepted(() => lattice.Reference.IsValid)
        from morph in NativeGeometryMorph.Create(lattice.Volume.Controls.Count, (_, made) => {
            static double Scale(Interval span) => span.IsSingleton ? 0d : 1d / span.Length;

            Box box = lattice.Reference;
            Transform normalize = Transform.Scale(Plane.WorldXY, Scale(box.X), Scale(box.Y), Scale(box.Z))
                * Transform.Translation(-box.X.T0, -box.Y.T0, -box.Z.T0)
                * Transform.PlaneToPlane(box.Plane, Plane.WorldXY);
            Point3d[] points = [.. lattice.Volume.Controls.Map(static point => point.ToPoint3d())];
            fixed (Point3d* first = points) {
                rasm_rhino_morph_definition definition = new() {
                    kind = rasm_rhino_morph_kind.lattice,
                    source = new() { lattice = new() { world_to_unit = normalize, points = first, count = (uint)points.Length } },
                };
                definition.source.lattice.cv_count[0] = lattice.Volume.UDegree + 1;
                definition.source.lattice.cv_count[1] = lattice.Volume.VDegree + 1;
                definition.source.lattice.cv_count[2] = lattice.Volume.WDegree + 1;
                return NativeMethods.rasm_rhino_morph_create(&definition, (void**)made);
            }
        })
        select Right<MorphControl, SpaceMorph>(morph);

    [SupportedOSPlatform("macos")]
    private static unsafe Fin<Unit> NativeApply(SpaceMorph morph, Seq<GeometryBase> staged, rasm_rhino_morph_settings settings) {
        using NativeGeometryMorph.Borrowed source = new(morph);
        nint[] pointers = [.. staged.Map(Interop.NativeGeometryNonConstPointer)];
        fixed (nint* first = pointers) {
            nuint rejected = (nuint)staged.Count;
            rasm_rhino_status status = NativeMethods.rasm_rhino_morph_apply((void*)source.Address, settings, (void**)first, (nuint)pointers.Length, &rejected);
            GC.KeepAlive(staged);
            return rejected < (nuint)staged.Count
                ? status.ToFin(staged[(int)rejected].ObjectType, unit, (int)rejected)
                : status.ToFin(staged.Count, unit);
        }
    }

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<Point3d>> NativePoints(SpaceMorph morph, Seq<Point3d> points) =>
        IO.lift(() => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            Point3d[] values = [.. points];
            fixed (Point3d* buffer = values) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_points_morph((void*)source.Address, buffer, (nuint)values.Length, buffer);
                return status.ToFin(points.Count, unit).Map(_ => toSeq(values));
            }
        });

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<Plane>> NativePlanes(SpaceMorph morph, Seq<Plane> planes, rasm_rhino_morph_settings settings) =>
        IO.lift(() => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            Plane[] values = [.. planes];
            fixed (Plane* buffer = values) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_planes_morph((void*)source.Address, settings, buffer, (nuint)values.Length, buffer);
                return status.ToFin(planes.Count, unit).Map(_ => toSeq(values));
            }
        });

    private static IO<Either<MorphControl, SpaceMorph>> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where TMorph : SpaceMorph, IDisposable =>
        from morph in use(create)
        from accepted in Products.Accepted(() => valid(morph), member, line)
        select Right<MorphControl, SpaceMorph>(morph);
}
