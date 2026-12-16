using Microsoft.Win32.SafeHandles;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [MODELS] --------------------------------------------------------------------------

public closed record BendExtent {
    public sealed record ThroughPoint : BendExtent;

    public sealed record Spine : BendExtent;

    public sealed record Angle(double Radians) : BendExtent;
}

public readonly union StretchReach(double, Point3d);

public closed record MorphCage {
    public sealed record Meshes(Mesh Base, Mesh Target) : MorphCage;

    public sealed record Control(MorphControl Value) : MorphCage;
}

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

        internal unsafe rhino_morph_definition Definition(nint points, Transform worldToUnit) {
            rhino_morph_definition definition = new() {
                kind = rhino_morph_kind.lattice,
                source = new() { lattice = new() { world_to_unit = worldToUnit, points = (Point3d*)points, count = (uint)Volume.Controls.Count } },
            };
            (definition.source.lattice.cv_count[0], definition.source.lattice.cv_count[1], definition.source.lattice.cv_count[2]) =
                (Volume.UDegree + 1, Volume.VDegree + 1, Volume.WDegree + 1);
            return definition;
        }

        private static double Inverse(Interval span) => span.IsSingleton ? 0d : 1d / span.Length;
    }

    public sealed record Along(Rail Base, Rail Target, Spacing Sampling) : Morph {
        public LawPlacement Placement { get; init; } = new();
    }

    public sealed record Function(Func<Point3d, Point3d> Map) : Morph;

    public sealed record Host(SpaceMorph Value) : Morph;

    public sealed record Sequence(Seq<Morph> Parts) : Morph;

    private delegate Fin<Point3d> Mapping(Point3d point);

    private readonly union Built(NativeMorph, Mapping, MorphControl);

    // --- [SETTINGS]

    public bool PreserveStructure { get; init; }

    private Seq<GeometryBase> Guides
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

    private rhino_morph_settings Settings(Conditions conditions)
        => new() { tolerance = conditions.Tolerances.Absolute, preserve_structure = PreserveStructure, quick_preview = conditions.Fidelity == Fidelity.Draft };

    // --- [APPLICATION]

    public unsafe IO<Seq<Point3d>> Points(Conditions conditions, Seq<Point3d> points)
        => Mapped(conditions, points, static first => new() { kind = rhino_morph_subject_kind.points, data = new() { points = (Point3d*)first } },
            static (map, point, index) => point.IsValid ? map(point) : Fault.Of(RhinoReason.Invalid, point, index));

    public unsafe IO<Seq<Plane>> Planes(Conditions conditions, Seq<Plane> planes)
        => Mapped(conditions, planes, static first => new() { kind = rhino_morph_subject_kind.planes, data = new() { planes = (Plane*)first } },
            (map, plane, index) => new PointMorph(map, Settings(conditions)).Apply(morph => morph.Morph(ref plane), plane, index).Map(_ => plane));

    private IO<Seq<T>> Mapped<T>(Conditions conditions, Seq<T> values, Func<nint, rhino_morph_subjects> subjects, Func<Mapping, T, int, Fin<T>> managed)
        where T : unmanaged
        => Products.OnGeometry(Guides, Made(conditions).Bind(built => IO.lift(Fin<Seq<T>> () => built switch {
            NativeMorph native => native.Apply(Settings(conditions), values, subjects, index => values[index]),
            Mapping map => Products.Each(values, (value, index) => managed(map, value, index)),
            MorphControl => Fault.Of(RhinoReason.Unavailable, this),
        })).Bracket());

    internal unsafe IO<Unit> Applied(Conditions conditions, Seq<GeometryBase> staged) {
        rhino_morph_settings settings = Settings(conditions);
        return Products.OnGeometry(Guides + staged, Made(conditions).Bind(built => built switch {
            MorphControl control => Products.Acquired(Products.Copied(control, held =>
                    (held.SpaceMorphTolerance, held.PreserveStructure, held.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview)))
                .Bind(held => IO.lift(() => Products.Each(staged, (geometry, index) =>
                    Fault.Unless(held.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index)).Map(static _ => unit))),
            NativeMorph native => IO.lift(() => native.Apply(settings, staged.Map(static geometry => Interop.NativeGeometryNonConstPointer(geometry)),
                static first => new() { kind = rhino_morph_subject_kind.geometries, data = new() { geometries = (void**)first } }, index => staged[index].ObjectType).Map(static _ => unit)),
            Mapping map => IO.lift(() => Products.Each(staged, (geometry, index) =>
                new PointMorph(map, settings).Apply(morph => morph.Morph(geometry), geometry.ObjectType, index)).Map(static _ => unit)),
        }).Bracket());
    }

    // --- [MORPHERS]

    private unsafe IO<Built> Made(Conditions conditions)
        => IO.lift(static () => Native.Available).Bind(native => this switch {
            Bend { Extent: BendExtent.Angle { Radians: var radians } } bend when !RhinoMath.IsValidDouble(radians) => IO.fail<Built>(Fault.Of(RhinoReason.Invalid, bend.Extent)),
            Bend bend when native || !bend.Attenuated => Created(new() {
                kind = rhino_morph_kind.bend,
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
            }),
            Bend bend => Hosted(() => bend.Arc.Angle.Match(
                Some: radians => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, radians, bend.Arc.Straight, bend.Symmetric),
                None: () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, bend.Arc.Straight, bend.Symmetric)), static morph => morph.IsValid),
            Flow flow when flow.Onto.IsSome || flow.Radii.IsSome || flow.Stairlike.IsSome => Created(new() {
                kind = rhino_morph_kind.flow,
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
            }),
            Flow flow => Hosted(() => new FlowSpaceMorph(flow.Base, flow.Target, flow.ReverseBase, flow.ReverseTarget, !flow.Stretching), static morph => morph.IsValid),
            Twist twist when native => Created(new() {
                kind = rhino_morph_kind.twist,
                source = new() { twist = new() { axis = twist.Axis, angle = twist.Angle, infinite = twist.Infinite } },
            }),
            Twist twist => Hosted(() => new TwistSpaceMorph { TwistAxis = twist.Axis, TwistAngleRadians = twist.Angle, InfiniteTwist = twist.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians)),
            Maelstrom whirl => Hosted(() => new MaelstromSpaceMorph(whirl.Plane, whirl.Inner, whirl.Outer, whirl.Angle), static morph => morph.IsValid),
            Splop splop => Hosted(() => new SplopSpaceMorph(splop.Plane, splop.Surface, splop.At, Conversions.Unset(splop.Scale), Conversions.Unset(splop.Angle)),
                static morph => morph.IsValid),
            Sporph sporph => Hosted(() => sporph.At.Match(
                Some: at => new SporphSpaceMorph(sporph.Base, sporph.Target, at.Base, at.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) },
                None: () => new SporphSpaceMorph(sporph.Base, sporph.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) }), static morph => morph.IsValid),
            Stretch stretch when native => Created(new() {
                kind = rhino_morph_kind.stretch,
                source = new() {
                    stretch = stretch.Reach switch {
                        double length => new() { axis = stretch.Axis, kind = rhino_stretch_reach_kind.length, reach = new() { length = length } },
                        Point3d end => new() { axis = stretch.Axis, kind = rhino_stretch_reach_kind.point, reach = new() { point = end } },
                    },
                },
            }),
            Stretch stretch => Hosted(() => stretch.Reach switch {
                double length => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, length),
                Point3d end => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, end),
            }, static morph => morph.IsValid),
            Taper taper => Hosted(() => new TaperSpaceMorph(taper.Axis.From, taper.Axis.To, taper.Start, taper.End, taper.Flat, taper.Infinite), static morph => morph.IsValid),
            Cage { Control: MorphCage.Meshes meshes } when native => Created(new() {
                kind = rhino_morph_kind.mesh_cage,
                source = new() {
                    mesh_cage = new() { reference = (void*)Interop.NativeGeometryConstPointer(meshes.Base), target = (void*)Interop.NativeGeometryConstPointer(meshes.Target) },
                },
            }),
            Cage { Control: MorphCage.Meshes meshes } => Hosted(() => new MeshCageMorph(meshes.Base, meshes.Target), static morph => morph.IsValid),
            Cage { Control: MorphCage.Control { Value: var control } } => IO.lift(Fault.Unless(control.IsValid, RhinoReason.Declined, control.ObjectType))
                .Bind(_ => native
                    ? Created(new() { kind = rhino_morph_kind.control, source = new() { control = (void*)Interop.NativeGeometryConstPointer(control) } })
                    : IO.pure<Built>(control)),
            Lattice lattice => from valid in IO.lift(Fault.Unless(lattice.Reference.IsValid, RhinoReason.Declined, lattice.Reference))
                               let local = lattice.WorldToUnit
                               from built in native
                                   ? Acquired(() => Native.Pinned<Point3d, Fin<NativeMorph>>(lattice.Volume.Controls.Map(static control => control.ToPoint3d()).ToArray(),
                                       points => NativeMorph.Create(lattice, lattice.Definition((nint)points, local))))
                                   : IO.pure<Built>(new Mapping(point => Valid(lattice.Volume.At((local * point).ToVector3D()).ToPoint3d())))
                               select built,
            Along along => from source in IO.lift(new FrameArray.Along(along.Base, along.Sampling).Stations(conditions.Tolerances))
                           from target in IO.lift(new FrameArray.Along(along.Target, new Spacing.Lengths(source.Map(static station => station.Normalized))).Stations(conditions.Tolerances))
                           from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                           from origin in IO.lift(RailFlow.Of(along.Base.Path, source))
                           from destination in IO.lift(RailFlow.Of(along.Target.Path, target))
                           select (Built)new Mapping(point => origin.Flowed(destination, along.Placement, point).Bind(Valid)),
            Function function => IO.pure<Built>(new Mapping(point => Valid(function.Map(point)))),
            Host { Value: TwistSpaceMorph twist } => new Twist(twist.TwistAxis, twist.TwistAngleRadians) { Infinite = twist.InfiniteTwist, PreserveStructure = PreserveStructure }.Made(conditions),
            Host host => IO.pure<Built>(new Mapping(point => Valid(host.Value.MorphPoint(point)))),
            Sequence sequence => sequence.Parts.MapM(part => part.Made(conditions)).Bind(parts => Composed(sequence, parts)),
        });

    private static Fin<Point3d> Valid(Point3d point) => point.IsValid ? point : Fault.Of(RhinoReason.Invalid, point);

    private IO<Built> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid) where TMorph : SpaceMorph, IDisposable
        => Products.Acquired(IO.lift(create)).Bind(morph => IO.lift(Fault.Unless(valid(morph), RhinoReason.Declined, this))
            .Map(Built (_) => new Mapping(point => Valid(morph.MorphPoint(point)))));

    private IO<Built> Created(rhino_morph_definition definition) => Acquired(() => NativeMorph.Create(this, definition));

    private static IO<Built> Acquired(Func<Fin<NativeMorph>> make) => Products.Acquired(IO.lift(make)).Map(static Built (native) => native);

    private static unsafe IO<Built> Composed(Sequence sequence, Seq<Built> parts) {
        Seq<NativeMorph> natives = parts.Choose(static part => part is NativeMorph native ? Some(native) : None).Strict();
        return natives.Count == parts.Count && !natives.IsEmpty
            ? Acquired(() => Native.Pinned<nint, Fin<NativeMorph>>(natives.Map(static part => part.DangerousGetHandle()).ToArray(),
                handles => NativeMorph.Create(sequence, new() {
                    kind = rhino_morph_kind.sequence,
                    source = new() { sequence = new() { morphs = (void**)handles, count = (nuint)natives.Count } },
                }, natives)))
            : IO.lift(Products.Each(parts, (part, index) => part switch {
                Mapping map => Fin.Succ(map),
                NativeMorph native => Fin.Succ<Mapping>(native.At),
                MorphControl => Fin.Fail<Mapping>(Fault.Of(RhinoReason.Unavailable, sequence.Parts[index], index)),
            })).Map(static Built (maps) => new Mapping(point => maps.FoldM(point, static (at, map) => map(at)).As()));
    }

    // --- [NATIVE]

    private sealed unsafe class NativeMorph : SafeHandleZeroOrMinusOneIsInvalid {
        private readonly Seq<NativeMorph> _parts;

        private NativeMorph(nint address, Seq<NativeMorph> parts) : base(ownsHandle: true) {
            SetHandle(address);
            _parts = parts;
        }

        protected override bool ReleaseHandle() {
            ModelingNative.rhino_morph_destroy((void*)handle);
            GC.KeepAlive(_parts);
            return true;
        }

        internal static Fin<NativeMorph> Create(Morph subject, rhino_morph_definition definition, Seq<NativeMorph> parts = default)
            => Native.Value<nint>(subject, made => {
                rhino_morph_definition input = definition;
                return ModelingNative.rhino_morph_create(&input, (void**)made);
            }, subject, parts).Bind(address => address == 0 ? Fault.Of(RhinoReason.Missing, subject) : Fin.Succ(new NativeMorph(address, parts)));

        internal Fin<Point3d> At(Point3d point) {
            Point3d moved = point;
            rhino_morph_subjects subjects = new() { kind = rhino_morph_subject_kind.points, data = new() { points = &moved }, count = 1 };
            rhino_status status = ModelingNative.rhino_morph_apply((void*)handle, default, &subjects, refused: null);
            GC.KeepAlive(this);
            return status.ToFin(point, moved);
        }

        internal Fin<Seq<T>> Apply<T>(rhino_morph_settings settings, Seq<T> values, Func<nint, rhino_morph_subjects> subjects, Func<int, object> subject)
            where T : unmanaged {
            T[] moved = [.. values];
            fixed (T* first = moved) {
                rhino_morph_subjects given = subjects((nint)first) with { count = (nuint)moved.Length };
                nuint refused = given.count;
                rhino_status status = ModelingNative.rhino_morph_apply((void*)handle, settings, &given, &refused);
                GC.KeepAlive(this);
                return refused < given.count ? status.ToFin(subject((int)refused), toSeq(moved), (int)refused) : status.ToFin(moved.Length, toSeq(moved));
            }
        }
    }

    // --- [CALLBACKS]

    private sealed class PointMorph : SpaceMorph {
        private readonly Mapping _map;
        private Error? _failure;

        internal PointMorph(Mapping map, rhino_morph_settings settings)
            => (_map, Tolerance, PreserveStructure, QuickPreview) = (map, settings.tolerance, settings.preserve_structure, settings.quick_preview);

        internal Fin<Unit> Apply(Func<SpaceMorph, bool> apply, object subject, Option<int> index = default) {
            bool accepted = apply(this);
            return Volatile.Read(ref _failure) is { } failure ? failure : Fault.Unless(accepted, RhinoReason.Declined, subject, index);
        }

        public override Point3d MorphPoint(Point3d point)
            => Volatile.Read(ref _failure) is null
                ? Try.lift<Point3d>(() => _map(point)).Run().IfFail(error => {
                    _ = Interlocked.CompareExchange(ref _failure, error, comparand: null);
                    return point;
                })
                : point;
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class RailFlow {
    private readonly Curve _path;
    private readonly ArcLengths _lengths;
    private readonly ImmutableArray<double> _reached;
    private readonly ImmutableArray<(Plane Frame, double Turn)> _stations;

    private RailFlow(Curve path, ArcLengths lengths, Seq<(double Reached, Plane Frame)> stations, Seq<double> turns)
        => (_path, _lengths, _reached, _stations) = (path, lengths, [.. stations.Map(static station => station.Reached)], [.. stations.Zip(turns, static (station, turn) => (station.Frame, turn))]);

    public static Fin<RailFlow> Of(Curve path, Seq<Station> stations)
        => from lengths in ArcLengths.Of(path)
           from held in stations.TraverseM(station => lengths.At(station.Parameter).Map(reached => (Reached: reached, station.Frame))).As()
           let looped = path.IsClosed
               ? (held[^1] with { Reached = held[^1].Reached - lengths.Total }).Cons(held).Add(held[0] with { Reached = held[0].Reached + lengths.Total })
               : held
           from turns in looped.Zip(looped.Tail).Traverse(static pair => Carried(pair.First.Frame, pair.Second.Frame.Origin, pair.Second.Frame.ZAxis)
               .Map(carried => Alignment.Turn(carried, pair.Second.Frame))).As()
           select new RailFlow(path, lengths, looped, turns.Add(0d));

    public Fin<Point3d> Flowed(RailFlow target, LawPlacement placement, Point3d point)
        => from t in Fault.Unless(_path.ClosestPoint(point, out double found), RhinoReason.Declined, point).Map(_ => found)
           from reached in _lengths.At(t)
           let normalized = reached / _lengths.Total
           let onward = normalized * target._lengths.Total
           from onTarget in target._lengths.Parameter(onward)
           from basis in Framed(reached, t)
           from frame in target.Framed(onward, onTarget)
           select placement.At(basis, frame, normalized) * point;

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
        => normal.SquareLength > 0d ? Transform.Mirror(Point3d.Origin, normal) * vector : vector;
}
