using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rhino;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record BendExtent {
    public sealed record ThroughPoint : BendExtent;

    public sealed record Spine : BendExtent;

    public sealed record Angle(double Radians) : BendExtent;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record StretchReach {
    public sealed record Length(double Value) : StretchReach;

    public sealed record Point(Point3d At) : StretchReach;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MorphCage {
    public sealed record Meshes(Mesh Base, Mesh Target) : MorphCage;

    public sealed record Control(MorphControl Value) : MorphCage;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Morph {
    public sealed record Bend(Line Axis, Point3d Through) : Morph {
        public BendExtent Extent { get; init; } = new BendExtent.ThroughPoint();

        public bool Symmetric { get; init; }

        public bool Attenuated { get; init; } = true;

        internal (Option<double> Angle, bool Straight) Arc
            => Extent switch {
                BendExtent.ThroughPoint => (None, false),
                BendExtent.Spine => (None, true),
                BendExtent.Angle { Radians: var radians } => (Some(radians), true),
            };
    }

    public sealed record Flow(Curve Base, Curve Target) : Morph {
        public bool ReverseBase { get; init; }

        public bool ReverseTarget { get; init; }

        public bool Stretching { get; init; } = true;

        public Option<Surface> Onto { get; init; }

        public Option<Interval> Radii { get; init; }

        public Option<(Vector3d Base, Vector3d Target)> Stairlike { get; init; }
    }

    public sealed record Twist(Line Axis, double Angle) : Morph {
        public bool Infinite { get; init; }
    }

    public sealed record Maelstrom(Plane Plane, double Inner, double Outer, double Angle) : Morph;

    public sealed record Splop(Plane Plane, Surface Surface, Point2d At) : Morph {
        public Option<double> Scale { get; init; }

        public Option<double> Angle { get; init; }
    }

    public sealed record Sporph(Surface Base, Surface Target) : Morph {
        public Option<(Point2d Base, Point2d Target)> At { get; init; }

        public Option<Vector3d> Normal { get; init; }
    }

    public sealed record Stretch(Line Axis, StretchReach Reach) : Morph;

    public sealed record Taper(Line Axis, double Start, double End) : Morph {
        public bool Flat { get; init; }

        public bool Infinite { get; init; }
    }

    public sealed record Cage(MorphCage Control) : Morph;

    public sealed record Lattice(Box Reference, BezierVolume Volume) : Morph {
        internal Transform WorldToUnit
            => Transform.Scale(Plane.WorldXY, Inverse(Reference.X), Inverse(Reference.Y), Inverse(Reference.Z))
                * Transform.Translation(-Reference.X.T0, -Reference.Y.T0, -Reference.Z.T0)
                * Transform.PlaneToPlane(Reference.Plane, Plane.WorldXY);

        internal unsafe rasm_rhino_morph_definition Definition(nint points, Transform worldToUnit) {
            rasm_rhino_morph_definition definition = new() {
                kind = rasm_rhino_morph_kind.lattice,
                source = new() { lattice = new() { world_to_unit = worldToUnit, points = (Point3d*)points, count = (uint)Volume.Controls.Count } },
            };
            (definition.source.lattice.cv_count[0], definition.source.lattice.cv_count[1], definition.source.lattice.cv_count[2]) =
                (Volume.UDegree + 1, Volume.VDegree + 1, Volume.WDegree + 1);
            return definition;
        }

        public Fin<CageDefinition> ToCage()
            => (CageDirection.Validated(Volume.UDegree + 1, Volume.UDegree + 1),
                    CageDirection.Validated(Volume.VDegree + 1, Volume.VDegree + 1),
                    CageDirection.Validated(Volume.WDegree + 1, Volume.WDegree + 1))
                .Apply(static (r, s, t) => (R: r, S: s, T: t))
                .As()
                .Bind(axes => CageDefinition.Validated(
                    Transform.PlaneToPlane(Plane.WorldXY, Reference.Plane)
                        * Transform.Translation(Reference.X.T0, Reference.Y.T0, Reference.Z.T0)
                        * Transform.Scale(Plane.WorldXY, Reference.X.Length, Reference.Y.Length, Reference.Z.Length),
                    axes.R,
                    axes.S,
                    axes.T,
                    toSeq(from r in Enumerable.Range(0, axes.R.PointCount)
                          from s in Enumerable.Range(0, axes.S.PointCount)
                          from t in Enumerable.Range(0, axes.T.PointCount)
                          select new ControlPoint(Volume.Controls[r + axes.R.PointCount * (s + axes.S.PointCount * t)].ToPoint3d())).Strict()));

        private static double Inverse(Interval span) => span.IsSingleton ? 0d : 1d / span.Length;
    }

    public sealed record Along(Rail Base, Rail Target, Spacing Sampling) : Morph {
        public LawPlacement Placement { get; init; } = new();
    }

    public sealed record Function(Func<Point3d, Point3d> Map) : Morph;

    public sealed record Host(SpaceMorph Value) : Morph;

    public sealed record Sequence(Seq<Morph> Parts) : Morph;

    private closed record Built {
        public sealed record Space(SpaceMorph Value) : Built;

        public sealed record Controlled(MorphControl Value) : Built;
    }

    // --- [SETTINGS]

    public bool PreserveStructure { get; init; }

    internal Seq<GeometryBase> Guides
        => this switch {
            Flow flow => [flow.Base, flow.Target, .. flow.Onto.ToSeq()],
            Splop splop => [splop.Surface],
            Sporph sporph => [sporph.Base, sporph.Target],
            Cage { Control: MorphCage.Meshes meshes } => [meshes.Base, meshes.Target],
            Cage { Control: MorphCage.Control control } => [control.Value],
            Along along => [along.Base.Path, along.Target.Path],
            Sequence sequence => sequence.Parts.Bind(static part => part.Guides).Strict(),
            Bend or Twist or Maelstrom or Stretch or Taper or Lattice or Function or Host => [],
        };

    private rasm_rhino_morph_settings Settings(Conditions conditions)
        => new() { tolerance = conditions.Tolerances.Absolute, preserve_structure = PreserveStructure, quick_preview = conditions.Fidelity == Fidelity.Draft };

    // --- [APPLICATION]

    public unsafe IO<Seq<Point3d>> Points(Conditions conditions, Seq<Point3d> points)
        => Mapped(conditions, points, static first => new() { kind = rasm_rhino_morph_subject_kind.points, data = new() { points = (Point3d*)first } },
            (space, _) => points.Map(PointMorph.Mapping(space)).Strict());

    public unsafe IO<Seq<Plane>> Planes(Conditions conditions, Seq<Plane> planes)
        => Mapped(conditions, planes, static first => new() { kind = rasm_rhino_morph_subject_kind.planes, data = new() { planes = (Plane*)first } },
            (space, settings) => Products.Each(planes, (plane, index) => PointMorph.Apply(space, settings, configured => configured.Morph(ref plane), plane, index).Map(_ => plane)));

    internal unsafe IO<Unit> Applied(Conditions conditions, Seq<GeometryBase> staged)
        => Made(conditions).Bind(built => built switch {
            Built.Controlled { Value: var control } => Controlled(control, Settings(conditions), staged),
            Built.Space { Value: var space } when NativeMorph.Pointer(space) is not 0 => IO.lift(() => Moved(space, Settings(conditions),
                staged.Map(static geometry => Interop.NativeGeometryNonConstPointer(geometry)),
                static first => new() { kind = rasm_rhino_morph_subject_kind.geometries, data = new() { geometries = (void**)first } }, index => staged[index].ObjectType)
                .Map(static _ => unit)),
            Built.Space { Value: var space } => IO.lift(() => Products.Each(staged, (geometry, index) =>
                PointMorph.Apply(space, Settings(conditions), configured => configured.Morph(geometry), geometry.ObjectType, index)).Map(static _ => unit)),
        }).Bracket();

    private IO<Seq<T>> Mapped<T>(
        Conditions conditions, Seq<T> values, Func<nint, rasm_rhino_morph_subjects> subjects, Func<SpaceMorph, rasm_rhino_morph_settings, Fin<Seq<T>>> managed) where T : unmanaged
        => Products.OnGeometry(Guides, Made(conditions).Bind(built => built switch {
            Built.Space { Value: var space } when NativeMorph.Pointer(space) is not 0 => IO.lift(() => Moved(space, Settings(conditions), values, subjects, index => values[index])),
            Built.Space { Value: var space } => IO.lift(() => managed(space, Settings(conditions))),
            Built.Controlled => IO.fail<Seq<T>>(Fault.Of(RhinoReason.Unavailable, this)),
        }).Bracket());

    private static unsafe Fin<Seq<T>> Moved<T>(
        SpaceMorph morph, rasm_rhino_morph_settings settings, Seq<T> values, Func<nint, rasm_rhino_morph_subjects> subjects, Func<int, object> subject) where T : unmanaged {
        T[] moved = [.. values];
        using NativeMorph.Borrowed source = new(morph);
        fixed (T* first = moved) {
            rasm_rhino_morph_subjects given = subjects((nint)first) with { count = (nuint)moved.Length };
            nuint refused = given.count;
            rasm_rhino_status status = ModelingNative.rasm_rhino_morph_apply((void*)source.Address, settings, &given, &refused);
            return (refused < given.count ? status.ToFin(subject((int)refused), unit, (int)refused) : status.ToFin(moved.Length, unit)).Map(_ => toSeq(moved));
        }
    }

    private static IO<Unit> Controlled(MorphControl control, rasm_rhino_morph_settings settings, Seq<GeometryBase> staged)
        => Products.Acquired(Products.Copied(control, held =>
                (held.SpaceMorphTolerance, held.PreserveStructure, held.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview)))
            .Bind(held => IO.lift(() => Products.Each(staged, (geometry, index) => Fault.Unless(held.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index))
                .Map(static _ => unit)));

    // --- [MORPHERS]

    private unsafe IO<Built> Made(Conditions conditions)
        => this switch {
            Bend { Extent: BendExtent.Angle { Radians: var radians } } bend when !RhinoMath.IsValidDouble(radians) => IO.fail<Built>(Fault.Of(RhinoReason.Invalid, bend.Extent)),
            Bend bend => iff(
                IO.lift(() => Native.Available || !bend.Attenuated),
                Natively(bend, new() {
                    kind = rasm_rhino_morph_kind.bend,
                    source = new() {
                        bend = new() {
                            spine = bend.Axis,
                            through = bend.Through,
                            angle_degrees = Conversions.Unset(bend.Arc.Angle.Map(double.RadiansToDegrees)),
                            straight = bend.Arc.Straight,
                            symmetric = bend.Symmetric,
                            non_attenuated = !bend.Attenuated,
                        },
                    },
                }, []),
                Hosted(() => bend.Arc.Angle.Match(
                    Some: radians => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, radians, bend.Arc.Straight, bend.Symmetric),
                    None: () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, bend.Arc.Straight, bend.Symmetric)), static morph => morph.IsValid)).As(),
            Flow flow when flow.Onto.IsSome || flow.Radii.IsSome || flow.Stairlike.IsSome => Natively(flow, new() {
                kind = rasm_rhino_morph_kind.flow,
                source = new() {
                    flow = new() {
                        origin = (void*)Interop.NativeGeometryConstPointer(flow.Base),
                        target = (void*)Interop.NativeGeometryConstPointer(flow.Target),
                        surface = (void*)flow.Onto.Map(static surface => Interop.NativeGeometryConstPointer(surface)).IfNone(0),
                        radii = Conversions.Unset(flow.Radii),
                        reverse_origin = flow.ReverseBase,
                        reverse_target = flow.ReverseTarget,
                        prevent_stretching = !flow.Stretching,
                        origin_up = Conversions.Unset(flow.Stairlike.Map(static up => up.Base)),
                        target_up = Conversions.Unset(flow.Stairlike.Map(static up => up.Target)),
                    },
                },
            }, [], flow.Base, flow.Target, flow.Onto),
            Flow flow => Hosted(() => new FlowSpaceMorph(flow.Base, flow.Target, flow.ReverseBase, flow.ReverseTarget, !flow.Stretching), static morph => morph.IsValid),
            Twist twist => iff(
                IO.lift(static () => Native.Available),
                Natively(twist, new() { kind = rasm_rhino_morph_kind.twist, source = new() { twist = new() { axis = twist.Axis, angle = twist.Angle, infinite = twist.Infinite } } }, []),
                Hosted(() => new TwistSpaceMorph { TwistAxis = twist.Axis, TwistAngleRadians = twist.Angle, InfiniteTwist = twist.Infinite },
                    static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians))).As(),
            Maelstrom maelstrom => Hosted(() => new MaelstromSpaceMorph(maelstrom.Plane, maelstrom.Inner, maelstrom.Outer, maelstrom.Angle), static morph => morph.IsValid),
            Splop splop => Hosted(() => new SplopSpaceMorph(splop.Plane, splop.Surface, splop.At, Conversions.Unset(splop.Scale), Conversions.Unset(splop.Angle)),
                static morph => morph.IsValid),
            Sporph sporph => Hosted(() => sporph.At.Match(
                Some: at => new SporphSpaceMorph(sporph.Base, sporph.Target, at.Base, at.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) },
                None: () => new SporphSpaceMorph(sporph.Base, sporph.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) }), static morph => morph.IsValid),
            Stretch stretch => iff(
                IO.lift(static () => Native.Available),
                Natively(stretch, new() {
                    kind = rasm_rhino_morph_kind.stretch,
                    source = new() {
                        stretch = stretch.Reach switch {
                            StretchReach.Length { Value: var length } => new() { axis = stretch.Axis, kind = rasm_rhino_stretch_reach_kind.length, reach = new() { length = length } },
                            StretchReach.Point { At: var end } => new() { axis = stretch.Axis, kind = rasm_rhino_stretch_reach_kind.point, reach = new() { point = end } },
                        },
                    },
                }, []),
                Hosted(() => stretch.Reach switch {
                    StretchReach.Length { Value: var length } => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, length),
                    StretchReach.Point { At: var end } => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, end),
                }, static morph => morph.IsValid)).As(),
            Taper taper => Hosted(() => new TaperSpaceMorph(taper.Axis.From, taper.Axis.To, taper.Start, taper.End, taper.Flat, taper.Infinite), static morph => morph.IsValid),
            Cage { Control: MorphCage.Meshes meshes } cage => iff(
                IO.lift(static () => Native.Available),
                Natively(cage, new() {
                    kind = rasm_rhino_morph_kind.mesh_cage,
                    source = new() {
                        mesh_cage = new() { reference = (void*)Interop.NativeGeometryConstPointer(meshes.Base), target = (void*)Interop.NativeGeometryConstPointer(meshes.Target) },
                    },
                }, [], meshes.Base, meshes.Target),
                Hosted(() => new MeshCageMorph(meshes.Base, meshes.Target), static morph => morph.IsValid)).As(),
            Cage { Control: MorphCage.Control { Value: var control } } cage => Products.Accepted(() => control.IsValid).Bind(_ => iff(
                IO.lift(static () => Native.Available),
                Natively(cage, new() { kind = rasm_rhino_morph_kind.control, source = new() { control = (void*)Interop.NativeGeometryConstPointer(control) } }, [], control),
                IO.pure<Built>(new Built.Controlled(control))).As()),
            Lattice lattice => from valid in Products.Accepted(() => lattice.Reference.IsValid)
                               let local = lattice.WorldToUnit
                               from built in iff(
                                   IO.lift(static () => Native.Available),
                                   IO.lift(() => Pinned(lattice.Volume.Controls.Map(static control => control.ToPoint3d())))
                                       .Bind(points => Natively(lattice, lattice.Definition(points.Address, local), [], points.Held)),
                                   IO.pure<Built>(new Built.Space(new PointMorph(point => lattice.Volume.At((local * point).ToVector3D()).ToPoint3d())))).As()
                               select built,
            Along along => from source in IO.lift(() => new FrameArray.Along(along.Base, along.Sampling).Stations(conditions.Tolerances))
                           from target in IO.lift(new FrameArray.Along(along.Target, new Spacing.Lengths(source.Map(static station => station.Normalized))).Stations(conditions.Tolerances))
                           from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                           from flows in IO.lift((RailFlow.Of(along.Base.Path, source), RailFlow.Of(along.Target.Path, target)).Apply(static (origin, destination) => (From: origin, To: destination)).As())
                           select (Built)new Built.Space(new PointMorph(point => flows.From.Flowed(flows.To, along.Placement, point).ThrowIfFail())),
            Function function => IO.pure<Built>(new Built.Space(new PointMorph(point => function.Map(point) switch {
                { IsValid: true } moved => moved,
                _ => Fin.Fail<Point3d>(Fault.Of(RhinoReason.Invalid, point)).ThrowIfFail(),
            }))),
            Host { Value: TwistSpaceMorph twist } => new Twist(twist.TwistAxis, twist.TwistAngleRadians) { Infinite = twist.InfiniteTwist, PreserveStructure = PreserveStructure }.Made(conditions),
            Host host => IO.pure<Built>(new Built.Space(host.Value)),
            Sequence sequence => Products.Each(sequence.Parts.Map(part => part.Made(conditions).Bind(built => built switch {
                Built.Space { Value: var space } => IO.pure(space),
                Built.Controlled => IO.fail<SpaceMorph>(Fault.Of(RhinoReason.Unavailable, part)),
            })))
                .Bind(parts => iff(
                    IO.lift(() => parts is not [] && parts.ForAll(static part => NativeMorph.Pointer(part) is not 0)),
                    IO.lift(() => Pinned(parts.Map(NativeMorph.Pointer))).Bind(handles => Natively(sequence, new() {
                        kind = rasm_rhino_morph_kind.sequence,
                        source = new() { sequence = new() { morphs = (void**)handles.Address, count = (nuint)handles.Held.Length } },
                    }, parts, handles.Held)),
                    IO.lift(() => parts.Map(PointMorph.Mapping).Strict())
                        .Map(static Built (maps) => new Built.Space(new PointMorph(point => maps.Fold(point, static (at, map) => map(at)))))).As()),
        };

    private static IO<Built> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        where TMorph : SpaceMorph, IDisposable
        => Products.Acquired(IO.lift(create)).Bind(morph => Products.Accepted(() => valid(morph), member, line).Map(Built (_) => new Built.Space(morph)));

    private static IO<Built> Natively(object subject, rasm_rhino_morph_definition definition, Seq<SpaceMorph> parts, params ReadOnlySpan<object?> held)
        => NativeMorph.Create(subject, definition, parts, held).Map(static Built (morph) => new Built.Space(morph));

    private static unsafe (T[] Held, nint Address) Pinned<T>(Seq<T> values) where T : unmanaged {
        T[] held = GC.AllocateUninitializedArray<T>(values.Count, pinned: true);
        values.AsSpan().CopyTo(held);
        return (held, (nint)Unsafe.AsPointer(ref MemoryMarshal.GetArrayDataReference(held)));
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class NativeMorph : SpaceMorph, IDisposable {

    // --- [LIFECYCLE]

    private sealed class Owned : SafeHandleZeroOrMinusOneIsInvalid {
        public Owned(nint address) : base(ownsHandle: true) => SetHandle(address);

        protected override bool ReleaseHandle() {
            ModelingNative.rasm_rhino_morph_destroy((void*)handle);
            return true;
        }
    }

    private readonly Owned _owned;
    private readonly Seq<SpaceMorph> _parts;

    private NativeMorph(nint address, Seq<SpaceMorph> parts) {
        _owned = new(address);
        _parts = parts;
    }

    public void Dispose() => _owned.Dispose();

    internal static IO<NativeMorph> Create(object subject, rasm_rhino_morph_definition definition, Seq<SpaceMorph> parts, params ReadOnlySpan<object?> held) {
        object?[] kept = held.ToArray();
        return Products.Acquired(IO.lift(() => Native.Value<nint>(subject, made => {
            rasm_rhino_morph_definition input = definition;
            return ModelingNative.rasm_rhino_morph_create(&input, (void**)made);
        }, kept).Map(address => new NativeMorph(address, parts))));
    }

    // --- [POINTERS]

    internal static nint Pointer(SpaceMorph morph) => morph is NativeMorph { _owned.IsClosed: false } native ? native._owned.DangerousGetHandle() : 0;

    internal readonly struct Borrowed(SpaceMorph morph) : IDisposable {
        public nint Address { get; } = Pointer(morph);

        public void Dispose() => GC.KeepAlive(morph);
    }

    // --- [POINTS]

    public override Point3d MorphPoint(Point3d point) {
        Point3d moved = point;
        rasm_rhino_morph_subjects subjects = new() { kind = rasm_rhino_morph_subject_kind.points, data = new() { points = &moved }, count = 1 };
        rasm_rhino_status status = ModelingNative.rasm_rhino_morph_apply((void*)_owned.DangerousGetHandle(), default, &subjects, refused: null);
        GC.KeepAlive(_parts);
        return status.ToFin(point, moved).ThrowIfFail();
    }
}

internal sealed class PointMorph(Func<Point3d, Point3d> map) : SpaceMorph {

    // --- [POINTS]

    private readonly Func<Point3d, Point3d> _map = map;

    public override Point3d MorphPoint(Point3d point) => _map(point);

    internal static Func<Point3d, Point3d> Mapping(SpaceMorph morph) => morph is PointMorph managed ? managed._map : morph.MorphPoint;

    // --- [APPLICATION]

    internal static Fin<Unit> Apply(SpaceMorph morph, rasm_rhino_morph_settings settings, Func<SpaceMorph, bool> apply, object subject, Option<int> index = default) {
        Application configured = new(Mapping(morph)) { Tolerance = settings.tolerance, PreserveStructure = settings.preserve_structure, QuickPreview = settings.quick_preview };
        bool accepted = apply(configured);
        return configured.Failure.Match(Some: Fin.Fail<Unit>, None: () => Fault.Unless(accepted, RhinoReason.Declined, subject, index));
    }

    private sealed class Application(Func<Point3d, Point3d> map) : SpaceMorph {
        private Error? _failure;

        public Option<Error> Failure => Optional(Volatile.Read(ref _failure));

        public override Point3d MorphPoint(Point3d point)
            => Volatile.Read(ref _failure) is null
                ? Try.lift(() => map(point)).Run().IfFail(error => {
                    _ = Interlocked.CompareExchange(ref _failure, error, comparand: null);
                    return point;
                })
                : point;
    }
}

file sealed class RailFlow {
    private readonly Curve _path;
    private readonly double _total;
    private readonly ImmutableArray<double> _reached;
    private readonly ImmutableArray<(Plane Frame, double Turn)> _stations;

    private RailFlow(Curve path, double total, Seq<(double Reached, Plane Frame)> stations, Seq<double> turns)
        => (_path, _total, _reached, _stations) = (path, total, [.. stations.Map(static station => station.Reached)], [.. stations.Zip(turns, static (station, turn) => (station.Frame, turn))]);

    public static Fin<RailFlow> Of(Curve path, Seq<Station> stations)
        => from total in path.GetLength() switch {
            > 0d and var length => Fin.Succ(length),
            _ => Fault.Of(RhinoReason.Invalid, path.ObjectType),
        }
           let held = stations.Map(station => (Reached: path.GetLength(new Interval(path.Domain.T0, station.Parameter)), station.Frame)).Strict()
           let looped = path.IsClosed
               ? (held[^1] with { Reached = held[^1].Reached - total }).Cons(held).Add(held[0] with { Reached = held[0].Reached + total })
               : held
           from turns in looped.Zip(looped.Tail).Traverse(static pair => Carried(pair.First.Frame, pair.Second.Frame.Origin, pair.Second.Frame.ZAxis)
               .Map(carried => Alignment.Turn(carried, pair.Second.Frame))).As()
           select new RailFlow(path, total, looped, turns.Add(0d));

    public Fin<Point3d> Flowed(RailFlow target, LawPlacement placement, Point3d point)
        => from t in Fault.Unless(_path.ClosestPoint(point, out double found), RhinoReason.Declined, point).Map(_ => found)
           let reached = _path.GetLength(new Interval(_path.Domain.T0, t))
           let normalized = reached / _total
           let onward = normalized * target._total
           from onTarget in Fault.Unless(target._path.LengthParameter(onward, out double along), RhinoReason.Declined, onward).Map(_ => along)
           from basis in Framed(reached, t)
           from frame in target.Framed(onward, onTarget)
           select placement.At(basis, frame, normalized, point);

    private Fin<Plane> Framed(double reached, double t) {
        int station = int.Max(_reached.BinarySearch(reached) switch { >= 0 and var exact => exact, var insert => ~insert - 1 }, 0);
        (Plane frame, double turn) = _stations[station];
        double span = _reached[int.Min(station + 1, _reached.Length - 1)] - _reached[station];
        return Carried(frame, _path.PointAt(t), _path.TangentAt(t)).Map(carried => Alignment.Spun(carried, span switch {
            > 0d => turn * double.Clamp((reached - _reached[station]) / span, 0d, 1d),
            _ => 0d,
        }));
    }

    private static Fin<Plane> Carried(Plane frame, Point3d origin, Vector3d tangent) {
        Vector3d chord = origin - frame.Origin;
        Vector3d side = Mirrored(Mirrored(frame.XAxis, chord), tangent - Mirrored(frame.ZAxis, chord));
        return Plane.CreateFromFrame(origin, side, Vector3d.CrossProduct(tangent, side)) switch {
            { IsValid: true } carried => carried,
            _ => Fault.Of(RhinoReason.Invalid, origin),
        };
    }

    private static Vector3d Mirrored(Vector3d vector, Vector3d normal)
        => normal.SquareLength switch {
            > 0d and var square => vector - 2d * (normal * vector) / square * normal,
            _ => vector,
        };
}
