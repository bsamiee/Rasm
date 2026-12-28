using System.Runtime.InteropServices.Marshalling;
using Microsoft.Win32.SafeHandles;
using Rasm.Geometry.Splines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects.Custom;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record BendExtent {
    public sealed record ThroughPoint : BendExtent;

    public sealed record Spine : BendExtent;

    public sealed record Angle(double Radians) : BendExtent;
}

public readonly union StretchReach(double, Point3d);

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

    public sealed record Cage(MorphControl Control) : Morph;

    public sealed record MeshCage(Mesh Base, Mesh Target) : Morph;

    public sealed record Lattice : Morph {
        public Box Reference { get; }

        public ControlNet Net { get; }

        private Lattice(Box reference, ControlNet net) => (Reference, Net) = (reference, net);

        [MethodShape]
        public static Fin<Lattice> Validated(Box reference, ControlNet net)
            => Fault.Unless(net.Axes.Count is 3, RhinoReason.Mismatched, (nameof(ControlNet.Axes), net.Axes.Count)).Map(_ => new Lattice(reference, net));

        internal bool IsPolynomial => !Net.IsRational && Net.Axes.ForAll(static axis => axis.IsBezier);

        internal Point3d At(Point3d unit)
            => Net.At(new(Net.Axes[0].Domain.At(unit.X), Net.Axes[1].Domain.At(unit.Y), Net.Axes[2].Domain.At(unit.Z))).ToPoint3d();

        internal Transform WorldToUnit
            => Transform.Scale(Plane.WorldXY, Inverse(Reference.X), Inverse(Reference.Y), Inverse(Reference.Z))
                * Transform.Translation(-Reference.X.T0, -Reference.Y.T0, -Reference.Z.T0)
                * Transform.PlaneToPlane(Reference.Plane, Plane.WorldXY);

        internal unsafe rhino_morph_definition Definition(nint points, Transform worldToUnit) {
            rhino_morph_definition definition = new() {
                kind = rhino_morph_kind.lattice,
                source = new() { lattice = new() { world_to_unit = worldToUnit, points = (Point3d*)points, count = (uint)Net.Controls.Count } },
            };
            (definition.source.lattice.cv_count[0], definition.source.lattice.cv_count[1], definition.source.lattice.cv_count[2]) =
                (Net.Axes[0].Count, Net.Axes[1].Count, Net.Axes[2].Count);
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

    internal readonly union Built(NativeMorph, SpaceMorph, Func<Point3d, Fin<Point3d>>, MorphControl) {
        internal Fin<Func<Point3d, Fin<Point3d>>> Mapping(rhino_morph_settings settings, Morph source, Option<int> index = default)
            => this switch {
                Func<Point3d, Fin<Point3d>> map => map,
                SpaceMorph morph => new Func<Point3d, Fin<Point3d>>(point => Valid(morph.MorphPoint(point))),
                NativeMorph native => new Func<Point3d, Fin<Point3d>>(point => native.At(point, settings)),
                MorphControl or null => Fault.Of(RhinoReason.Unavailable, source, index),
            };
    }

    public bool PreserveStructure { get; init; }

    internal Seq<GeometryBase> Guides
        => this switch {
            Flow flow => [flow.Base, flow.Target, .. flow.Onto.ToSeq()],
            Splop splop => [splop.Surface],
            Sporph sporph => [sporph.Base, sporph.Target],
            Cage cage => [cage.Control],
            MeshCage meshes => [meshes.Base, meshes.Target],
            Along along => [.. along.Base.Guides, .. along.Target.Guides],
            Sequence sequence => sequence.Parts.Bind(static part => part.Guides).Strict(),
            Bend or Twist or Maelstrom or Stretch or Taper or Lattice or Function or Host => [],
        };

    // --- [PREPARATION]

    public IO<PreparedMorph> Prepare(Conditions conditions) {
        rhino_morph_settings settings = new() {
            tolerance = conditions.Tolerances.Absolute,
            preserve_structure = PreserveStructure,
            quick_preview = conditions.Fidelity == Fidelity.Draft,
        };
        Morph source = this is Sequence sequence
            ? sequence with {
                Parts = toSeq(SuperEnumerable.TraverseDepthFirst(this, static part => part is Sequence nested ? nested.Parts : Seq<Morph>()))
                    .Filter(static part => part is not Sequence).Strict(),
            }
            : this;
        Seq<GeometryBase> guides = source.Guides;
        IO<Built> make = IO.lift(static () => Native.Available).Bind(native => source.Made(conditions, settings, native));
        IO<PreparedMorph> prepare = Scopes.Acquired(Scopes.Transfer(Resources.NewIO(parent: null), resources =>
            make.Scoped(resources).Map(built => new PreparedMorph(source, built, settings, resources))), static prepared => prepared.Release);
        return source is Flow || (source is Sequence ordered && ordered.Parts.Exists(static part => part is Flow))
            ? prepare.OnMainThread
            : Calls.OnGeometry(guides, prepare);
    }

    // --- [APPLICATION]

    public IO<Seq<Point3d>> Points(Conditions conditions, Seq<Point3d> points)
        => Prepare(conditions).Bind(prepared => prepared.Points(points)).Bracket();

    public IO<Seq<Vector3d>> Vectors(Conditions conditions, Seq<(Point3d Tail, Vector3d Direction)> vectors)
        => Prepare(conditions).Bind(prepared => prepared.Vectors(vectors)).Bracket();

    public IO<Seq<Plane>> Planes(Conditions conditions, Seq<Plane> planes)
        => Prepare(conditions).Bind(prepared => prepared.Planes(planes)).Bracket();

    public IO<Shapes<T>> Copies<T>(Conditions conditions, params Seq<T> subjects) where T : GeometryBase
        => Prepare(conditions).Bind(prepared => prepared.Copies(subjects)).Bracket();

    // --- [MORPHERS]

    private unsafe IO<Built> Made(Conditions conditions, rhino_morph_settings settings, bool native)
        => this switch {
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
                None: () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, bend.Arc.Straight, bend.Symmetric)), static morph => morph.IsValid, settings),
            Flow flow when native || flow.Onto.IsSome || flow.Radii.IsSome || flow.Stairlike.IsSome => Created(new() {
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
            Flow flow => Hosted(() => new FlowSpaceMorph(flow.Base, flow.Target, flow.ReverseBase, flow.ReverseTarget, !flow.Stretching), static morph => morph.IsValid, settings),
            Twist twist when native => Created(new() {
                kind = rhino_morph_kind.twist,
                source = new() { twist = new() { axis = twist.Axis, angle = twist.Angle, infinite = twist.Infinite } },
            }),
            Twist twist => Hosted(() => new TwistSpaceMorph { TwistAxis = twist.Axis, TwistAngleRadians = twist.Angle, InfiniteTwist = twist.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians), settings),
            Maelstrom whirl => Hosted(() => new MaelstromSpaceMorph(whirl.Plane, whirl.Inner, whirl.Outer, whirl.Angle), static morph => morph.IsValid, settings),
            Splop splop => Hosted(() => new SplopSpaceMorph(splop.Plane, splop.Surface, splop.At, Conversions.Unset(splop.Scale), Conversions.Unset(splop.Angle)),
                static morph => morph.IsValid, settings),
            Sporph sporph => Hosted(() => sporph.At.Match(
                Some: at => new SporphSpaceMorph(sporph.Base, sporph.Target, at.Base, at.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) },
                None: () => new SporphSpaceMorph(sporph.Base, sporph.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) }), static morph => morph.IsValid, settings),
            Stretch { Reach: null } => IO.fail<Built>(Fault.Of(RhinoReason.Missing, nameof(Stretch.Reach))),
            Stretch stretch when native => Created(new() {
                kind = rhino_morph_kind.stretch,
                source = new() {
                    stretch = stretch.Reach switch {
                        double length => new() { axis = stretch.Axis, kind = rhino_stretch_reach_kind.length, reach = new() { length = length } },
                        Point3d point => new() { axis = stretch.Axis, kind = rhino_stretch_reach_kind.point, reach = new() { point = point } },
                    },
                },
            }),
            Stretch stretch => stretch.Reach switch {
                double length => Hosted(() => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, length), static morph => morph.IsValid, settings),
                Point3d end => Hosted(() => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, end), static morph => morph.IsValid, settings),
            },
            Taper taper => Hosted(() => new TaperSpaceMorph(taper.Axis.From, taper.Axis.To, taper.Start, taper.End, taper.Flat, taper.Infinite), static morph => morph.IsValid, settings),
            MeshCage meshes when native => Created(new() {
                kind = rhino_morph_kind.mesh_cage,
                source = new() { mesh_cage = new() { reference = (void*)Interop.NativeGeometryConstPointer(meshes.Base), target = (void*)Interop.NativeGeometryConstPointer(meshes.Target) } },
            }),
            MeshCage meshes => Hosted(() => new MeshCageMorph(meshes.Base, meshes.Target), static morph => morph.IsValid, settings),
            Cage cage when !cage.Control.IsValid => IO.fail<Built>(Fault.Of(RhinoReason.Declined, cage.Control.ObjectType)),
            Cage cage when native => Created(new() { kind = rhino_morph_kind.control, source = new() { control = (void*)Interop.NativeGeometryConstPointer(cage.Control) } }),
            Cage cage => Scopes.Acquired(Calls.Copied(cage.Control, held =>
                (held.SpaceMorphTolerance, held.PreserveStructure, held.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview))).Map(static Built (held) => held),
            Lattice lattice => from valid in IO.lift(Fault.Unless(lattice.Reference.IsValid, RhinoReason.Declined, lattice.Reference))
                               let local = lattice.WorldToUnit
                               from built in native && lattice.IsPolynomial
                                   ? Acquired(() => Native.Pinned<Point3d, Fin<NativeMorph>>(lattice.Net.Controls.Map(static control => new Point3d(control[0], control[1], control[2])).ToArray(),
                                       points => NativeMorph.Create(lattice, lattice.Definition((nint)points, local))))
                                   : IO.pure(PointsMap(point => lattice.At(local * point)))
                               select built,
            Along along => from source in IO.lift(new FrameArray.Along(along.Base, along.Sampling).Stations(conditions.Tolerances))
                           from target in IO.lift(new FrameArray.Along(along.Target, new Spacing.Lengths(source.Map(static station => station.Normalized))).Stations(conditions.Tolerances))
                           from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                           from origin in RailFlow.Of(along.Base.Path, source)
                           from destination in RailFlow.Of(along.Target.Path, target)
                           select (Built)new Func<Point3d, Fin<Point3d>>(point => origin.Flowed(destination, along.Placement, point).Bind(static moved => Valid(moved))),
            Function function => IO.pure(PointsMap(function.Map)),
            Host { Value: TwistSpaceMorph twist } => new Twist(twist.TwistAxis, twist.TwistAngleRadians) { Infinite = twist.InfiniteTwist, PreserveStructure = PreserveStructure }
                .Made(conditions, settings, native),
            Host host => IO.pure(PointsMap(host.Value.MorphPoint)),
            Sequence sequence => sequence.Parts.MapM(part => part.Made(conditions, settings, native)).Bind(parts => Composed(sequence, parts, settings)),
        };

    internal static Fin<Point3d> Valid(Point3d point, Option<int> index = default) => point.IsValid ? point : Fault.Of(RhinoReason.Invalid, point, index);

    private static Built PointsMap(Func<Point3d, Point3d> map) => new Func<Point3d, Fin<Point3d>>(point => Valid(map(point)));

    private IO<Built> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, rhino_morph_settings settings) where TMorph : SpaceMorph, IDisposable
        => Scopes.Acquired(IO.lift(create)).Bind(morph => IO.lift(() => Fault.Unless(valid(morph), RhinoReason.Declined, this).Map(_ => {
            (morph.Tolerance, morph.PreserveStructure, morph.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview);
            return (Built)morph;
        })));

    private IO<Built> Created(rhino_morph_definition definition) => Acquired(() => NativeMorph.Create(this, definition));

    private static IO<Built> Acquired(Func<Fin<NativeMorph>> make) => Scopes.Acquired(IO.lift(make)).Map(static Built (native) => native);

    private static unsafe IO<Built> Composed(Sequence sequence, Seq<Built> parts, rhino_morph_settings settings) {
        Seq<NativeMorph> natives = parts.Choose(static part => part is NativeMorph native ? Some(native) : None).Strict();
        return natives.Count == parts.Count && !natives.IsEmpty
            ? Acquired(() => Native.Pinned<nint, Fin<NativeMorph>>(natives.Map(static part => part.DangerousGetHandle()).ToArray(),
                handles => NativeMorph.Create(sequence, new() {
                    kind = rhino_morph_kind.sequence,
                    source = new() { sequence = new() { morphs = (void**)handles, count = (nuint)natives.Count } },
                }, natives)))
            : IO.lift(Calls.Each(parts, (part, index) => part.Mapping(settings, sequence.Parts[index], index)))
                .Map(static Built (maps) => new Func<Point3d, Fin<Point3d>>(point => maps.FoldM(point, static (at, map) => map(at)).As()));
    }

    internal sealed unsafe class NativeMorph : SafeHandleZeroOrMinusOneIsInvalid {
        private NativeMorph(nint address) : base(ownsHandle: true) => SetHandle(address);

        protected override bool ReleaseHandle() {
            ModelingNative.rhino_morph_destroy((void*)handle);
            return true;
        }

        internal static Fin<NativeMorph> Create(Morph subject, rhino_morph_definition definition, Seq<NativeMorph> parts = default)
            => Native.Value<nint>(subject, made => {
                rhino_morph_definition input = definition;
                return ModelingNative.rhino_morph_create(&input, (void**)made);
            }, parts).Bind(address => address == 0 ? Fault.Of(RhinoReason.Missing, subject) : Fin.Succ(new NativeMorph(address)));

        internal Fin<Point3d> At(Point3d point, rhino_morph_settings settings) {
            Point3d moved = point;
            rhino_morph_subjects subjects = new() { kind = rhino_morph_subject_kind.points, data = new() { points = &moved }, count = 1 };
            return Apply(settings, subjects).Status.ToFin(point, moved);
        }

        internal Fin<Seq<T>> Apply<T>(rhino_morph_settings settings, Seq<T> values, Func<nint, rhino_morph_subjects> subjects, Func<int, object> subject)
            where T : unmanaged {
            T[] moved = [.. values];
            fixed (T* first = moved) {
                (rhino_status status, nuint refused) = Apply(settings, subjects((nint)first) with { count = (nuint)moved.Length });
                return refused < (nuint)moved.Length ? status.ToFin(subject((int)refused), toSeq(moved), (int)refused) : status.ToFin(moved.Length, toSeq(moved));
            }
        }

        internal Fin<Shapes<T>> Copies<T>(rhino_morph_settings settings, Seq<T> subjects) where T : GeometryBase
            => Borrowed(address => {
                nint[] inputs = [.. subjects.Map(static geometry => Interop.NativeGeometryConstPointer(geometry))];
                nuint refused = (nuint)inputs.Length;
                return Native.GeometryRows<nuint, (int Source, T Copy)>(inputs.Length,
                    static (source, copy) => Calls.Validated<T>(copy.ValueUnsafe(), source).Map(value => (checked((int)source), value)),
                    rows => {
                        fixed (nint* first = inputs) {
                            nuint index = (nuint)inputs.Length;
                            rhino_status status = ModelingNative.rhino_morph_apply_copies((void*)address, settings, (void**)first, (nuint)inputs.Length, *rows, &index);
                            refused = index;
                            return status;
                        }
                    }, subjects)
                    .MapFail(error => refused < (nuint)inputs.Length ? error.Indexed((int)refused) : error)
                    .Map(static rows => new Shapes<T>(rows.Map(static row => row.Copy).Strict()) { Sources = rows.Map(static row => Seq(row.Source)).Strict() });
            });

        private (rhino_status Status, nuint Refused) Apply(rhino_morph_settings settings, rhino_morph_subjects subjects)
            => Borrowed(address => {
                rhino_morph_subjects batch = subjects;
                nuint refused = batch.count;
                rhino_status status = ModelingNative.rhino_morph_apply((void*)address, settings, &batch, &refused);
                return (status, refused);
            });

        private T Borrowed<T>(Func<nint, T> use) {
            SafeHandleMarshaller<NativeMorph>.ManagedToUnmanagedIn borrowed = new();
            try {
                borrowed.FromManaged(this);
                return use(borrowed.ToUnmanaged());
            } finally {
                borrowed.Free();
            }
        }
    }

    internal sealed class PointMorph : SpaceMorph {
        private readonly Func<Point3d, Fin<Point3d>> _map;
        private Error? _failure;

        internal PointMorph(Func<Point3d, Fin<Point3d>> map, rhino_morph_settings settings)
            => (_map, Tolerance, PreserveStructure, QuickPreview) = (map, settings.tolerance, settings.preserve_structure, settings.quick_preview);

        internal Fin<Unit> Apply(Func<SpaceMorph, bool> apply, object subject, Option<int> index = default) {
            bool accepted = apply(this);
            return Volatile.Read(ref _failure) is { } failure ? failure : Fault.Unless(accepted, RhinoReason.Declined, subject, index);
        }

        public override Point3d MorphPoint(Point3d point)
            => Volatile.Read(ref _failure) is null
                ? Try.lift(() => _map(point)).Run().IfFail(error => {
                    _ = Interlocked.CompareExchange(ref _failure, error, comparand: null);
                    return point;
                })
                : point;
    }
}

public sealed class PreparedMorph {
    private readonly Morph _source;
    private readonly Morph.Built _built;
    private readonly rhino_morph_settings _settings;
    private readonly Lock _gate = new();
    private Resources? _resources;

    internal PreparedMorph(Morph source, Morph.Built built, rhino_morph_settings settings, Resources resources)
        => (_source, _built, _settings, _resources) = (source, built, settings, resources);

    private IO<T> Using<T>(Func<Fin<T>> run) => IO.lift(() => {
        lock (_gate) return _resources is null ? Fault.Of(RhinoReason.Unavailable, _source) : run();
    });

    public Step<T> Stepped<T>() where T : GeometryBase => Step.Then<T>(Edited);

    public IO<Shapes<T>> Copies<T>(params Seq<T> subjects) where T : GeometryBase
        => Calls.OnGeometry([.. _source.Guides, .. subjects], unitIO.Bind(_ =>
            _built is Morph.NativeMorph native && subjects.ForAll(piece => piece.IsDeformable
                && (_source.PreserveStructure || piece is not ((Surface and not Extrusion) or (Curve and not NurbsCurve))))
                ? Using(() => native.Copies(_settings, subjects))
                : EditSequence<T>.Copies(subjects, [[Stepped<T>()]])));

    internal IO<T> Edited<T>(T copy) where T : GeometryBase
        => copy switch {
            Surface surface and not Extrusion when !_source.PreserveStructure =>
                (from brep in Scopes.Acquired(Calls.Of(surface.ToBrep))
                 from moved in Moved(brep)
                 from face in Scopes.Transfer(Calls.Of(moved.Faces[0].DuplicateSurface), static surface => IO.lift(Conversions.Cast<T>(surface, surface.ObjectType)))
                 select face).Bracket(),
            Curve curve and not NurbsCurve when !_source.PreserveStructure =>
                Scopes.Transfer(Calls.Of(curve.ToNurbsCurve), nurbs => Moved(nurbs).Bind(moved => IO.lift(Conversions.Cast<T>(moved, moved.ObjectType)))),
            _ => (from deformable in Scopes.Retained(copy, Step.Deformable<T>().Run(copy))
                  from carried in IO.lift(() => ignore(!ReferenceEquals(copy, deformable) && UserData.Copy(copy, deformable)))
                  from moved in Moved(deformable)
                  select moved).BracketFail(),
        };

    private IO<T> Moved<T>(T staged) where T : GeometryBase
        => from morphable in IO.lift(() => Fault.Unless(SpaceMorph.IsMorphable(staged), RhinoReason.Mismatched, staged.ObjectType))
           from applied in ApplyInPlace(staged)
           from valid in IO.lift(() => Calls.Validated<T>(staged, staged.ObjectType))
           select valid;

    public unsafe IO<Seq<Point3d>> Points(Seq<Point3d> points)
        => Mapped(points, static first => new() { kind = rhino_morph_subject_kind.points, data = new() { points = (Point3d*)first } },
            static (map, point) => Morph.Valid(point).Bind(map));

    public unsafe IO<Seq<Vector3d>> Vectors(Seq<(Point3d Tail, Vector3d Direction)> vectors)
        => Mapped(vectors.Map(static vector => new rhino_morph_vector { tail = vector.Tail, direction = vector.Direction }),
            static first => new() { kind = rhino_morph_subject_kind.vectors, data = new() { vectors = (rhino_morph_vector*)first } },
            static (map, vector) =>
                from valid in Fault.Unless(vector.tail.IsValid && vector.direction.IsValid, RhinoReason.Invalid, vector)
                from tail in map(vector.tail)
                from tip in Morph.Valid(vector.tail + vector.direction).Bind(map)
                from direction in Fault.Ensure(tip - tail, static moved => moved.IsValid, RhinoReason.Invalid)
                select vector with { direction = direction })
            .Map(static moved => moved.Map(static row => row.direction).Strict());

    public unsafe IO<Seq<Plane>> Planes(Seq<Plane> planes)
        => Mapped(planes, static first => new() { kind = rhino_morph_subject_kind.planes, data = new() { planes = (Plane*)first } }, MorphPlane);

    public unsafe IO<Unit> ApplyInPlace(params Seq<GeometryBase> staged) {
        return Calls.OnGeometry(_source.Guides + staged, Using(() => {
            Fin<Unit> applied = _built switch {
                Morph.NativeMorph native => native.Apply(_settings, staged.Map(static geometry => Interop.NativeGeometryNonConstPointer(geometry)),
                    static first => new() { kind = rhino_morph_subject_kind.geometries, data = new() { geometries = (void**)first } },
                    index => staged[index].ObjectType).Map(static _ => unit),
                MorphControl control => Each((geometry, index) => Fault.Unless(control.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index)),
                SpaceMorph morph => Each((geometry, index) => Fault.Unless(morph.Morph(geometry), RhinoReason.Declined, geometry.ObjectType, index)),
                Func<Point3d, Fin<Point3d>> map => MappedPoints(new Morph.PointMorph(map, _settings)),
                null => Fault.Of(RhinoReason.Unavailable, _source),
            };
            GC.KeepAlive(staged);
            return applied;
        }));

        Fin<Unit> Each(Func<GeometryBase, int, Fin<Unit>> apply)
            => staged.Map(static (geometry, index) => (geometry, index)).FoldM(unit, (_, row) => apply(row.geometry, row.index)).As();

        Fin<Unit> MappedPoints(Morph.PointMorph morph) => Each((geometry, index) => morph.Apply(value => value.Morph(geometry), geometry.ObjectType, index));
    }

    private IO<Seq<T>> Mapped<T>(Seq<T> items, Func<nint, rhino_morph_subjects> subjects, Func<Func<Point3d, Fin<Point3d>>, T, Fin<T>> move) where T : unmanaged
        => Calls.OnGeometry(_source.Guides, Using(() => _built is Morph.NativeMorph native
            ? native.Apply(_settings, items, subjects, index => items[index])
            : _built.Mapping(_settings, _source).Bind(map => Calls.Each(items, (item, index) =>
                move(map, item).MapFail(error => error.Indexed(index))))));

    private Fin<Plane> MorphPlane(Func<Point3d, Fin<Point3d>> map, Plane source)
        => from valid in Fault.Unless(source.IsValid, RhinoReason.Invalid, source)
           let step = double.Max(_settings.tolerance, RhinoMath.SqrtEpsilon * double.Max(1d, source.Origin.MaximumCoordinate))
           from origin in map(source.Origin)
           from xTip in map(source.Origin + step * source.XAxis)
           from yTip in map(source.Origin + step * source.YAxis)
           let dx = (xTip - origin) / step
           let dy = (yTip - origin) / step
           from spans in Fault.Unless(dx.IsValid && dy.IsValid && !dx.IsTiny() && !dy.IsTiny()
               && Vector3d.CrossProduct(dx / dx.Length, dy / dy.Length).Length > RhinoMath.ZeroTolerance, RhinoReason.Declined, source)
           from frame in Fault.Ensure(Plane.CreateFromFrame(origin, dx, dy), static plane => plane.IsValid, RhinoReason.Declined)
           select frame;

    public IO<Unit> Release => IO.lift(() => {
        lock (_gate) Interlocked.Exchange(ref _resources, value: null)?.Dispose();
    }).Uninterrupted;
}

file sealed class RailFlow {
    private readonly Curve _path;
    private readonly ArcLengths _lengths;
    private readonly ImmutableArray<double> _reached;
    private readonly ImmutableArray<(Plane Frame, double Turn)> _stations;

    private RailFlow(Curve path, ArcLengths lengths, Seq<(double Reached, Plane Frame)> stations, Seq<double> turns)
        => (_path, _lengths, _reached, _stations) = (path, lengths, [.. stations.Map(static station => station.Reached)], [.. stations.Zip(turns, static (station, turn) => (station.Frame, turn))]);

    public static IO<RailFlow> Of(Curve guide, Seq<Station> stations)
        => Scopes.Acquired(Calls.Of(guide.DuplicateCurve)).Bind(path => IO.lift(() =>
           from lengths in ArcLengths.Of(path)
           from held in stations.TraverseM(station => lengths.At(station.Parameter).Map(reached => (Reached: reached, station.Frame))).As()
           let looped = path.IsClosed
               ? (held[^1] with { Reached = held[^1].Reached - lengths.Total }).Cons(held).Add(held[0] with { Reached = held[0].Reached + lengths.Total })
               : held
           from turns in looped.Zip(looped.Tail).Traverse(static pair => Carried(pair.First.Frame, pair.Second.Frame.Origin, pair.Second.Frame.ZAxis)
               .Map(carried => Alignment.Turn(carried, pair.Second.Frame))).As()
           select new RailFlow(path, lengths, looped, turns.Add(0d))));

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

    private static Vector3d Mirrored(Vector3d vector, Vector3d normal) => normal.SquareLength > 0d ? Transform.Mirror(Point3d.Origin, normal) * vector : vector;
}
