using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using Rasm.Geometry;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Objects;
using Rhino;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling;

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

file sealed class Rail {
    private readonly Curve _path;
    private readonly ArcLengths _arcs;
    private readonly ImmutableArray<double> _reached;
    private readonly ImmutableArray<(Plane Frame, double Turn)> _stations;

    private Rail(Curve path, ArcLengths arcs, Seq<(double Reached, Plane Frame)> stations)
        => (_path, _arcs, _reached, _stations) = (path, arcs, [.. stations.Map(static station => station.Reached)], [
            .. stations.Zip(stations.Tail, static (start, end) => (start.Frame, Alignment.Turn(Carried(start.Frame, end.Frame.Origin, end.Frame.ZAxis), end.Frame))),
            (stations[^1].Frame, 0d),
        ]);

    public static Fin<Rail> Of(Curve path, Seq<Station> stations)
        => from arcs in ArcLengths.Of(path)
           from held in Products.Each(stations, (station, _) => arcs.At(station.Parameter).Map(reached => (Reached: reached, station.Frame)))
           let looped = path.IsClosed
               ? (held[^1] with { Reached = held[^1].Reached - arcs.Total }).Cons(held).Add(held[0] with { Reached = held[0].Reached + arcs.Total })
               : held
           select new Rail(path, arcs, looped);

    public Fin<Point3d> Flowed(Rail target, LawPlacement placement, Point3d point)
        => from t in Fault.Unless(_path.ClosestPoint(point, out double found), RhinoReason.Declined, point).Map(_ => found)
           from reached in _arcs.At(t)
           let normalized = reached / _arcs.Total
           let onward = normalized * target._arcs.Total
           from onTarget in target._arcs.Parameter(onward)
           select placement.At(Framed(reached, t), target.Framed(onward, onTarget), normalized, point);

    private Plane Framed(double reached, double t) {
        int station = int.Max(_reached.BinarySearch(reached) switch { >= 0 and var exact => exact, var insert => ~insert - 1 }, 0);
        (Plane frame, double turn) = _stations[station];
        double span = _reached[int.Min(station + 1, _reached.Length - 1)] - _reached[station];
        (Point3d origin, Vector3d tangent) = CurveEvaluation.Ray(_path, t);
        return Alignment.Spun(Carried(frame, origin, tangent), span > 0d ? turn * double.Clamp((reached - _reached[station]) / span, 0d, 1d) : 0d);
    }

    private static Plane Carried(Plane frame, Point3d origin, Vector3d tangent) {
        Vector3d chord = origin - frame.Origin;
        Vector3d across = tangent - Mirrored(frame.ZAxis, chord);
        Vector3d side = Mirrored(Mirrored(frame.XAxis, chord), across);
        return new() { Origin = origin, XAxis = side, YAxis = Vector3d.CrossProduct(tangent, side), ZAxis = tangent };
    }

    private static Vector3d Mirrored(Vector3d vector, Vector3d normal)
        => normal.SquareLength > 0d ? vector - 2d * (normal * vector) / normal.SquareLength * normal : vector;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Morphs {

    // --- [DOCUMENTS]

    public static IO<Guid> Apply(RhinoDoc doc, Guid id, Tolerances tolerances, MorphKind kind, ObjectMorphMode mode, MorphPlacement placement, bool preserveStructure, bool quickPreview)
        => (from morph in Made(kind, tolerances)
            from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
            from applied in ObjectMorphs.Apply(doc, id, space, mode, placement, Settings(tolerances, preserveStructure, quickPreview))
            select applied).Bracket();

    // --- [GEOMETRY]

    public static IO<Seq<T>> Morph<T>(Tolerances tolerances, Seq<T> targets, MorphKind kind, bool preserveStructure, bool quickPreview) where T : GeometryBase
        => Made(kind, tolerances).Bind(morph => Moved(morph, targets, Settings(tolerances, preserveStructure, quickPreview))).Bracket();

    private static IO<Seq<T>> Moved<T>(Either<MorphControl, SpaceMorph> morph, Seq<T> targets, rasm_rhino_morph_settings settings) where T : GeometryBase
        => (from staged in targets.Map((target, index) => Staged(target, index, settings)).TraverseM(static stage => stage).As()
            from applied in morph.Match(
                Left: control => Controlled(control, settings, staged),
                Right: space => IO.lift(() => NativeAvailable && NativeGeometryMorph.CanBorrow(space)
                    ? NativeApply(space, staged, settings)
                    : Products.Each(staged, (geometry, index) => PointSpaceMorph.Apply(space, settings, configured => configured.Morph(geometry), geometry.ObjectType, index)).Map(static _ => unit)))
            from moved in staged.Map((geometry, index) =>
                from valid in IO.lift(() => geometry.IsValidWithLog(out string log) ? Fin.Succ(unit) : Fault.Of(RhinoReason.Invalid, geometry.ObjectType, index, Error.New(log)))
                from result in targets[index] is Surface and not Extrusion && geometry is Brep brep
                    ? Superseded(brep, Products.Acquired(Products.Of<GeometryBase>(brep.Faces[0].DuplicateSurface)))
                    : IO.pure(geometry)
                from typed in IO.lift(Conversions.Cast<T>(result, result.ObjectType))
                select typed).TraverseM(static move => move).As()
            select moved).BracketFail();

    private static IO<GeometryBase> Staged(GeometryBase target, int index, rasm_rhino_morph_settings settings)
        => target is Surface surface and not Extrusion && !settings.preserve_structure
            ? Products.Acquired(Products.OnGeometry([surface], Products.Of<GeometryBase>(surface.ToBrep)))
            : Products.Acquired(Products.Copied(target)).Bind(copy => Superseded(copy, Edits.Retained(copy, Edits.Deformable(copy, index))));

    private static IO<GeometryBase> Superseded(GeometryBase prior, IO<GeometryBase> make)
        => from made in make
           from released in when(!ReferenceEquals(prior, made), IO.lift(prior.Dispose)).As()
           select made;

    public static IO<Seq<Plane>> Morph(Tolerances tolerances, Seq<Plane> planes, MorphKind kind, bool quickPreview)
        => (from morph in Made(kind, tolerances)
            from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
            let settings = Settings(tolerances, preserveStructure: false, quickPreview)
            from morphed in NativeAvailable && NativeGeometryMorph.CanBorrow(space)
                ? NativePlanes(space, planes, settings)
                : IO.lift(() => Products.Each(planes, (plane, index) => PointSpaceMorph.Apply(space, settings, configured => configured.Morph(ref plane), plane, index)
                    .Map(_ => plane)))
            select morphed).Bracket();

    public static IO<Seq<Point3d>> MorphPoint(Tolerances tolerances, Seq<Point3d> points, MorphKind kind)
        => (from morph in Made(kind, tolerances)
            from space in IO.lift(morph.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, kind)))
            from morphed in NativeAvailable && NativeGeometryMorph.CanBorrow(space)
                ? NativePoints(space, points)
                : IO.lift(() => points.Map(PointSpaceMorph.Mapping(space)).Strict())
            select morphed).Bracket();

    private static IO<Unit> Controlled(MorphControl control, rasm_rhino_morph_settings settings, Seq<GeometryBase> subjects)
        => Products.Acquired(Products.Copied(control, held =>
                (held.SpaceMorphTolerance, held.PreserveStructure, held.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview)))
            .Bind(held => IO.lift(() => Products.Each(subjects, (geometry, index) => Fault.Unless(held.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index)).Map(static _ => unit)))
            .Bracket();

    // --- [MORPHERS]

    private static IO<Either<MorphControl, SpaceMorph>> Made(MorphKind kind, Tolerances tolerances)
        => kind.Switch(
            tolerances,
            bend: static (_, of) => of.Extent.Switch(
                of,
                throughPoint: static (bend, _) => Bent(bend, None, straight: false),
                spine: static (bend, _) => Bent(bend, None, straight: true),
                angle: static (bend, extent) =>
                    IO.lift(() => Fault.Unless(RhinoMath.IsValidDouble(extent.Radians), RhinoReason.Invalid, extent))
                        .Bind(_ => Bent(bend, Some(extent.Radians), straight: true))),
            flow: static (_, of) => of.Onto.IsSome || of.Radii.IsSome || of.Stairlike
                ? NativeAvailable ? NativeFlow(of) : IO.fail<Either<MorphControl, SpaceMorph>>(Fault.Of(RhinoReason.Unsupported, of))
                : Hosted(() => new FlowSpaceMorph(of.Base, of.Target, of.ReverseBase, of.ReverseTarget, of.PreventStretching), static morph => morph.IsValid),
            twist: static (_, of) => Hosted(() => new TwistSpaceMorph { TwistAxis = of.Axis, TwistAngleRadians = of.Radians, InfiniteTwist = of.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians)),
            maelstrom: static (_, of) => Hosted(() => new MaelstromSpaceMorph(of.Plane, of.Radius0, of.Radius1, of.Angle), static morph => morph.IsValid),
            splop: static (_, of) => Hosted(() => new SplopSpaceMorph(of.Plane, of.Surface, of.Parameter, Conversions.Unset(of.Scale), Conversions.Unset(of.Angle)), static morph => morph.IsValid),
            sporph: static (_, of) => Hosted(() => of.Parameters.Match(
                Some: parameters => new SporphSpaceMorph(of.Source, of.Target, parameters.Source, parameters.Target),
                None: () => new SporphSpaceMorph(of.Source, of.Target)), morph => {
                    morph.ConstrainNormal = Conversions.Unset(of.ConstrainNormal);
                    return morph.IsValid;
                }),
            stretchToLength: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.Length), static morph => morph.IsValid),
            stretchToPoint: static (_, of) => Hosted(() => new StretchSpaceMorph(of.Start, of.End, of.NewEnd), static morph => morph.IsValid),
            taper: static (_, of) => Hosted(() => new TaperSpaceMorph(of.Start, of.End, of.StartRadius, of.EndRadius, of.Flat, of.Infinite), static morph => morph.IsValid),
            space: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(of.Morph)),
            cage: static (_, of) => Hosted(() => new MeshCageMorph(of.Reference, of.Target), static morph => morph.IsValid),
            curves: static (held, of) => use(() => new MorphControl(of.Origin, of.Target)).Bind(control => Made(new MorphKind.Control(control), held)),
            surfaces: static (held, of) => new CageControl.Surfaces(of.Origin, of.Target).Create([]).Bind(control => Made(new MorphKind.Control(control), held)),
            control: static (_, of) => NativeAvailable ? NativeControl(of.Source)
                : Products.Accepted(() => of.Source.IsValid).Map(_ => Left<MorphControl, SpaceMorph>(of.Source)),
            sequence: static (held, of) => Products.Each(of.Parts.Map(part => Made(part, held).Bind(plan =>
                    IO.lift(plan.ToOption().ToFin(Fault.Of(RhinoReason.Unsupported, part)))))).Bind(static parts => NativeAvailable && AreNative(parts)
                    ? NativeSequence(parts)
                    : IO.pure(Right<MorphControl, SpaceMorph>(PointSpaceMorph.Sequence(parts)))),
            point: static (_, of) => IO.pure(Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => Conversions.Required(Conversions.Present(of.Map(point)), subject: point).ThrowIfFail()))),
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
                from rails in IO.lift(() => (Rail.Of(of.Source.Path, source), Rail.Of(of.Target.Path, target)).Apply(static (origin, goal) => (Source: origin, Target: goal)).As())
                select Right<MorphControl, SpaceMorph>(new PointSpaceMorph(point => rails.Source.Flowed(rails.Target, of.Placement, point).ThrowIfFail())));

    private static IO<Either<MorphControl, SpaceMorph>> Bent(MorphKind.Bend bend, Option<double> angle, bool straight)
        => !bend.NonAttenuated
            ? Hosted(() => angle.Match(
                Some: radians => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, radians, straight, bend.Symmetric),
                None: () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, straight, bend.Symmetric)), static morph => morph.IsValid)
            : NativeAvailable ? NativeDefinition(bend, new() {
                kind = rasm_rhino_morph_kind.bend,
                source = new() {
                    bend = new() {
                        spine = bend.Axis,
                        through = bend.Through,
                        angle_degrees = Conversions.Unset(angle.Map(double.RadiansToDegrees)),
                        straight = straight,
                        symmetric = bend.Symmetric,
                        non_attenuated = true,
                    },
                },
            })
            : IO.fail<Either<MorphControl, SpaceMorph>>(Fault.Of(RhinoReason.Unsupported, bend));

    // --- [NATIVE]

    [SupportedOSPlatformGuard("macos")]
    internal static bool NativeAvailable => OperatingSystem.IsMacOSVersionAtLeast(27) && Session.Native.IsSucc;

    [SupportedOSPlatform("macos")]
    private static bool AreNative(Seq<SpaceMorph> parts) => parts.ForAll(NativeGeometryMorph.CanBorrow);

    private static rasm_rhino_morph_settings Settings(Tolerances tolerances, bool preserveStructure, bool quickPreview)
        => new() { tolerance = tolerances.Absolute, preserve_structure = preserveStructure, quick_preview = quickPreview };

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeDefinition(object subject, rasm_rhino_morph_definition definition)
        => NativeGeometryMorph.Create(subject, (_, made) => {
            rasm_rhino_morph_definition input = definition;
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeControl(MorphControl control)
        => NativeGeometryMorph.Create(control.ObjectType, (_, made) => {
            rasm_rhino_morph_definition input = new() {
                kind = rasm_rhino_morph_kind.control,
                source = new() { control = (void*)Interop.NativeGeometryConstPointer(control) },
            };
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }, geometries: [control]).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeFlow(MorphKind.Flow flow)
        => NativeGeometryMorph.Create(flow, (_, made) => {
            Surface? surface = flow.Onto.ValueUnsafe();
            rasm_rhino_morph_definition input = new() {
                kind = rasm_rhino_morph_kind.flow,
                source = new() {
                    flow = new() {
                        origin = (void*)Interop.NativeGeometryConstPointer(flow.Base),
                        target = (void*)Interop.NativeGeometryConstPointer(flow.Target),
                        surface = surface is null ? null : (void*)Interop.NativeGeometryConstPointer(surface),
                        radii = Conversions.Unset(flow.Radii),
                        reverse_origin = flow.ReverseBase, reverse_target = flow.ReverseTarget, prevent_stretching = flow.PreventStretching, stairlike = flow.Stairlike,
                    },
                },
            };
            return NativeMethods.rasm_rhino_morph_create(&input, (void**)made);
        }, geometries: [flow.Base, flow.Target, .. flow.Onto.ToSeq()]).Map(static morph => Right<MorphControl, SpaceMorph>(morph));

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeSequence(Seq<SpaceMorph> parts)
        => from held in parts.TraverseM(static part => use(() => new NativeGeometryMorph.Borrowed(part))).As()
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
    private static unsafe IO<Either<MorphControl, SpaceMorph>> NativeLattice(MorphKind.Lattice lattice)
        => from valid in Products.Accepted(() => lattice.Reference.IsValid)
           from morph in NativeGeometryMorph.Create(lattice.Volume.Controls.Count, (_, made) => {
               static double Scale(Interval span) => span.IsSingleton ? 0d : 1d / span.Length;

               Box box = lattice.Reference;
               Transform normalize = Transform.Scale(Plane.WorldXY, Scale(box.X), Scale(box.Y), Scale(box.Z))
                   * Transform.Translation(-box.X.T0, -box.Y.T0, -box.Z.T0)
                   * Transform.PlaneToPlane(box.Plane, Plane.WorldXY);
               fixed (Vector3D<double>* first = lattice.Volume.Controls.AsSpan()) {
                   rasm_rhino_morph_definition definition = new() {
                       kind = rasm_rhino_morph_kind.lattice,
                       source = new() { lattice = new() { world_to_unit = normalize, points = (Point3d*)first, count = (uint)lattice.Volume.Controls.Count } },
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
    private static unsafe IO<Seq<Point3d>> NativePoints(SpaceMorph morph, Seq<Point3d> points)
        => IO.lift(() => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            Point3d[] values = [.. points];
            fixed (Point3d* buffer = values) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_points_morph((void*)source.Address, buffer, (nuint)values.Length, buffer);
                return status.ToFin(points.Count, unit).Map(_ => toSeq(values));
            }
        });

    [SupportedOSPlatform("macos")]
    private static unsafe IO<Seq<Plane>> NativePlanes(SpaceMorph morph, Seq<Plane> planes, rasm_rhino_morph_settings settings)
        => IO.lift(() => {
            using NativeGeometryMorph.Borrowed source = new(morph);
            Plane[] values = [.. planes];
            fixed (Plane* buffer = values) {
                rasm_rhino_status status = NativeMethods.rasm_rhino_planes_morph((void*)source.Address, settings, buffer, (nuint)values.Length, buffer);
                return status.ToFin(planes.Count, unit).Map(_ => toSeq(values));
            }
        });

    private static IO<Either<MorphControl, SpaceMorph>> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where TMorph : SpaceMorph, IDisposable
        => from morph in use(create)
           from accepted in Products.Accepted(() => valid(morph), member, line)
           select Right<MorphControl, SpaceMorph>(morph);
}
