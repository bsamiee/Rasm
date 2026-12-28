using System.ComponentModel;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.ClangSharp;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects.Custom;
using Rhino.Geometry.Morphs;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Modeling.Deformation;

// --- [TYPES] ---------------------------------------------------------------------------

public enum PieceFit { Stretched, Sized, Rigid }

public closed record Morph {
    public sealed record Bend(Line Axis, Point3d Through) : Morph {
        [Description("In radians, on the side of the point. Without it the arc runs through the point")]
        public Option<double> Angle { get; init; }

        [Description("Bends what lies along the axis alone. Otherwise the point decides how far the bend reaches")]
        public bool Straight { get; init; }

        public bool Symmetric { get; init; }

        public bool Attenuated { get; init; } = true;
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

    [Description("Gives the axis a new length. A negative one turns it over")]
    public sealed record Stretch(Line Axis, double Length) : Morph {
        public static Stretch To(Line axis, Point3d end) => new(axis, axis.ClosestParameter(end) * axis.Length);
    }

    public sealed record Taper(Line Axis, double Start, double End) : Morph {
        public bool Flat { get; init; }

        public bool Infinite { get; init; }
    }

    public sealed record Cage(CageShape Shape) : Morph {
        public Seq<CageLocalizer> Localizers { get; init; }

        [Description("Part of the origin the cage moves: one interval of a curve, or one for each direction of a surface")]
        public Seq<Interval> Within { get; init; }

        public bool HasOpaqueLocalizers => !Opaque.IsEmpty;

        internal Seq<byte> Opaque { get; init; }

        internal bool Whole => Localizers.IsEmpty && Opaque.IsEmpty && Within.IsEmpty;

        internal Option<CageLattice> Everywhere => Shape is CageLattice lattice && Whole ? Some(lattice) : None;

        public Cage WithoutLocalizers() => this with { Localizers = [], Opaque = [] };

        [Description("Control object that lets a person edit this cage in a document")]
        public IO<MorphControl> Control(Conditions conditions) => MorphControls.Create(this, Settings(conditions));

        [Description("Cage a control object or a NURBS cage holds, with the settings of the object. Its curves or surfaces end with the scope")]
        public static IO<(Cage Cage, double Tolerance, bool QuickPreview)> Read(GeometryBase control) => MorphControls.Read(control);
    }

    public sealed record Along(Rail Base, Rail Target, Spacing Sampling) : Morph {
        public LawPlacement Placement { get; init; } = new();
    }

    public sealed record Function(Func<Point3d, Point3d> Map) : Morph;

    public sealed record Host(SpaceMorph Value) : Morph;

    public sealed record Sequence(Seq<Morph> Parts) : Morph;

    internal sealed record NativeMorph(NativeResource Handle, Seq<PointMap> Functions) {
        internal Fin<T> Answered<T>(Fin<T> outcome) => Functions.Rev().Fold(outcome, static (held, function) => function.Answered(held));
    }

    internal readonly union Part(MorphControl, Func<Point3d, Fin<Point3d>>, rhino_morph_definition);

    internal readonly union Built(NativeMorph, MorphControl, Func<Point3d, Fin<Point3d>>);

    private static readonly Func<Type, Option<FieldInfo>> s_address = memoUnsafe(static (Type type) => Conversions.Required(
        type.GetField("m_space_morph", BindingFlags.Instance | BindingFlags.NonPublic), subject: $"{type.Name}.m_space_morph, which keeps the points of a morph inside Rhino,")
        .MapFail(error => type.Assembly == typeof(SpaceMorph).Assembly ? Session.Failed(error).Return(error) : error)
        .ToOption());

    public bool PreserveStructure { get; init; }

    private Seq<GeometryBase> Guides
        => this switch {
            Flow flow => [flow.Base, flow.Target, .. flow.Onto.ToSeq()],
            Splop splop => [splop.Surface],
            Sporph sporph => [sporph.Base, sporph.Target],
            Cage cage => cage.Shape.Guides,
            Along along => [.. along.Base.Guides, .. along.Target.Guides],
            Bend or Twist or Maelstrom or Stretch or Taper or Function or Host or Sequence => [],
        };

    // --- [PREPARATION]

    public IO<T> With<T>(Conditions conditions, Func<PreparedMorph, IO<T>> use) => Prepare(conditions).Bind(use).Bracket();

    [Description("Morph a drag or many edits share, held until the scope ends or Release")]
    public IO<PreparedMorph> Prepare(Conditions conditions) {
        Seq<Morph> parts = toSeq(SuperEnumerable.TraverseDepthFirst(this, static part => part is Sequence nested ? nested.Parts : Seq<Morph>()))
            .Filter(static part => part is not Sequence).Strict();
        Seq<GeometryBase> guides = parts.Bind(static part => part.Guides).Strict();
        IO<Built> make =
            from native in IO.lift(static () => Native.Available)
            from made in parts.MapM(part => part.Made(conditions, native))
            from built in Composed(parts, made)
            select built;
        IO<PreparedMorph> prepare = Scopes.Acquired(Scopes.Transfer(Resources.NewIO(parent: null), resources =>
            make.Scoped(resources).Map(built => new PreparedMorph(this, guides, parts is [Cage cage] ? cage.Everywhere : None, built, Settings(conditions), resources))),
            static prepared => prepared.Release);
        return parts.Exists(static part => part is Flow) ? prepare.OnMainThread : Calls.OnGeometry(guides, prepare);
    }

    private rhino_morph_settings Settings(Conditions conditions)
        => new() { tolerance = conditions.Tolerances.Absolute, preserve_structure = PreserveStructure, quick_preview = conditions.Quality == Quality.Draft };

    // --- [PARTS]

    private unsafe IO<Part> Made(Conditions conditions, bool native)
        => this switch {
            Bend bend when bend.Angle.Exists(static radians => !RhinoMath.IsValidDouble(radians)) => IO.fail<Part>(Fault.Of(RhinoReason.Invalid, bend)),
            Bend { Attenuated: false } bend => Stated(native, new() {
                kind = rhino_morph_kind.bend,
                source = new() {
                    bend = new() {
                        spine = bend.Axis,
                        through = bend.Through,
                        angle_degrees = Conversions.Unset(bend.Angle.Map(double.RadiansToDegrees)),
                        straight = bend.Straight,
                        symmetric = bend.Symmetric,
                        non_attenuated = true,
                    },
                },
            }),
            Bend bend => Hosted(native, () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, Conversions.Unset(bend.Angle), bend.Straight, bend.Symmetric),
                static morph => morph.IsValid),
            Flow { Onto.IsNone: true, Radii.IsNone: true, Stairlike.IsNone: true } flow =>
                Hosted(native, () => new FlowSpaceMorph(flow.Base, flow.Target, flow.ReverseBase, flow.ReverseTarget, !flow.Stretching), static morph => morph.IsValid),
            Flow flow => Stated(native, new() {
                kind = rhino_morph_kind.flow,
                source = new() {
                    flow = new() {
                        origin = (ON_Geometry*)Interop.NativeGeometryConstPointer(flow.Base),
                        target = (ON_Geometry*)Interop.NativeGeometryConstPointer(flow.Target),
                        surface = (ON_Geometry*)flow.Onto.Map(static surface => Interop.NativeGeometryConstPointer(surface)).IfNone(0),
                        radii = Conversions.Unset(flow.Radii),
                        reverse_origin = flow.ReverseBase,
                        reverse_target = flow.ReverseTarget,
                        prevent_stretching = !flow.Stretching,
                        origin_up = Conversions.Unset(flow.Stairlike.Map(static up => up.Base)),
                        target_up = Conversions.Unset(flow.Stairlike.Map(static up => up.Target)),
                    },
                },
            }),
            Twist twist => Hosted(native, () => new TwistSpaceMorph { TwistAxis = twist.Axis, TwistAngleRadians = twist.Angle, InfiniteTwist = twist.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians)),
            Maelstrom whirl => Hosted(native, () => new MaelstromSpaceMorph(whirl.Plane, whirl.Inner, whirl.Outer, whirl.Angle), static morph => morph.IsValid),
            Splop splop => Hosted(native, () => new SplopSpaceMorph(splop.Plane, splop.Surface, splop.At, Conversions.Unset(splop.Scale), Conversions.Unset(splop.Angle)),
                static morph => morph.IsValid),
            Sporph sporph => Hosted(native, () => new SporphSpaceMorph(
                sporph.Base, sporph.Target, sporph.At.Map(static at => at.Base).IfNone(Point2d.Unset), sporph.At.Map(static at => at.Target).IfNone(Point2d.Unset)) {
                ConstrainNormal = Conversions.Unset(sporph.Normal),
            }, static morph => morph.IsValid),
            Stretch stretch => Hosted(native, () => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, stretch.Length), static morph => morph.IsValid),
            Taper taper => Hosted(native, () => new TaperSpaceMorph(taper.Axis.From, taper.Axis.To, taper.Start, taper.End, taper.Flat, taper.Infinite), static morph => morph.IsValid),
            Cage { Shape: ValueTuple<Mesh, Mesh>(var origin, var target), Whole: true } => Hosted(native, () => new MeshCageMorph(origin, target), static morph => morph.IsValid),
            Cage cage => cage.Everywhere.Filter(_ => !native).Match(
                Some: static lattice => IO.pure(PointsMap(lattice.At)),
                None: () => cage.Control(conditions).Map(control => native
                    ? (Part)new rhino_morph_definition { kind = rhino_morph_kind.control, source = new() { control = (ON_Geometry*)Interop.NativeGeometryConstPointer(control) } }
                    : control)),
            Along along => from source in IO.lift(new FrameArray.Along(along.Base, along.Sampling).Stations(conditions.Tolerances))
                           let matched = new Spacing.Stations(CurveMeasure.NormalizedLength, source.Map(static station => station.Normalized))
                           from target in IO.lift(new FrameArray.Along(along.Target, matched).Stations(conditions.Tolerances))
                           from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                           from origin in RailFlow.Of(along.Base.Path, source)
                           from destination in RailFlow.Of(along.Target.Path, target)
                           select (Part)new Func<Point3d, Fin<Point3d>>(point => origin.Flowed(destination, along.Placement, point)),
            Function function => IO.pure(PointsMap(function.Map)),
            Host { Value: var morph } => IO.lift(() => Lent(native, morph)),
            Sequence sequence => IO.fail<Part>(Fault.Of(RhinoReason.Unsupported, sequence)),
        };

    private static Part PointsMap(Func<Point3d, Point3d> map) => new Func<Point3d, Fin<Point3d>>(point => map(point));

    private static IO<Part> Stated(bool native, rhino_morph_definition definition) => native ? IO.pure<Part>(definition) : IO.fail<Part>(Native.Unavailable);

    private IO<Part> Hosted<TMorph>(bool native, Func<TMorph> create, Func<TMorph, bool> valid) where TMorph : SpaceMorph, IDisposable
        => Scopes.Acquired(IO.lift(create)).Bind(morph => IO.lift(() => Fault.Unless(valid(morph), RhinoReason.Declined, this).Map(_ => Lent(native, morph))));

    private static unsafe Part Lent(bool native, SpaceMorph morph)
        => Conversions.Present(native, morph.GetType()).Bind(s_address).Bind(field => Optional(field.GetValue(morph) as nint?)).Filter(static address => address is not 0).Match<Part>(
            Some: static address => new rhino_morph_definition { kind = rhino_morph_kind.host, source = new() { host = (ON_SpaceMorph*)address } },
            None: () => PointsMap(morph.MorphPoint));

    // --- [COMPOSITION]

    private IO<Built> Composed(Seq<Morph> parts, Seq<Part> made)
        => made switch {
            [MorphControl control] => IO.pure<Built>(control),
            _ when made.Exists(static part => part is rhino_morph_definition) =>
                from defined in made.MapM(Defined)
                from joined in Scopes.Acquired(IO.lift(() => Joined(defined.Map(static part => part.Definition).Strict())))
                select (Built)new NativeMorph(joined, defined.Choose(static part => part.Function).Strict()),
            _ => IO.lift(() => Calls.Each(made, (part, index) => part is Func<Point3d, Fin<Point3d>> map ? Fin.Succ(map) : Fault.Of(RhinoReason.Unavailable, parts[index], index)))
                .Map(static Built (maps) => new Func<Point3d, Fin<Point3d>>(point => maps.FoldM(point, static (at, map) =>
                    map(at).Bind(static moved => Fault.Ensure(moved, static held => held.IsValid, RhinoReason.Invalid))).As())),
        };

    private IO<(rhino_morph_definition Definition, Option<PointMap> Function)> Defined(Part part)
        => part switch {
            rhino_morph_definition definition => IO.pure((definition, Option<PointMap>.None)),
            Func<Point3d, Fin<Point3d>> map => Scopes.Acquired(IO.lift(() => new GCHandle<PointMap>(new PointMap(map)))).Map(static held => (PointMap.Lowered(held), Some(held.Target))),
            MorphControl or null => IO.fail<(rhino_morph_definition, Option<PointMap>)>(Fault.Of(RhinoReason.Missing, this)),
        };

    private unsafe Fin<NativeResource> Joined(Seq<rhino_morph_definition> definitions)
        => Native.Pinned(definitions, parts => Native.Value<nint>(this, morph => ModelingNative.rhino_morph_create(parts, (nuint)definitions.Count, (rhino_morph**)morph)))
            .Map(static address => new NativeResource(address, static held => ModelingNative.rhino_morph_destroy((rhino_morph*)held)));

    internal sealed class PointMap(Func<Point3d, Fin<Point3d>> map) {
        private Error? _failure;

        internal Option<Point3d> At(Point3d point)
            => _failure is null
                ? Try.lift(() => map(point)).Run().Match(
                    Succ: static moved => Some(moved),
                    Fail: error => {
                        _failure = error;
                        return Option<Point3d>.None;
                    })
                : None;

        internal Fin<T> Answered<T>(Fin<T> outcome) => Interlocked.Exchange(ref _failure, value: null) is { } failure ? failure : outcome;

        internal static unsafe rhino_morph_definition Lowered(GCHandle<PointMap> held)
            => new() { kind = rhino_morph_kind.function, source = new() { function = new() { context = (void*)GCHandle<PointMap>.ToIntPtr(held), place = &Placed } } };

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
        private static unsafe Point3d Placed(void* context, Point3d point) => GCHandle<PointMap>.FromIntPtr((nint)context).Target.At(point).IfNone(Point3d.Unset);
    }
}

public sealed class PreparedMorph {
    private static readonly Seq<Vector3d> s_axes = [Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis];
    private static readonly int s_probes = 1 + 2 * s_axes.Count;

    private readonly Morph _source;
    private readonly Seq<GeometryBase> _guides;
    private readonly Option<CageLattice> _lattice;
    private readonly Morph.Built _built;
    private readonly rhino_morph_settings _settings;
    private readonly Lock _gate = new();
    private Resources? _resources;

    internal PreparedMorph(Morph source, Seq<GeometryBase> guides, Option<CageLattice> lattice, Morph.Built built, rhino_morph_settings settings, Resources resources)
        => (_source, _guides, _lattice, _built, _settings, _resources) = (source, guides, lattice, built, settings, resources);

    public IO<Unit> Release => IO.lift(() => {
        lock (_gate) Interlocked.Exchange(ref _resources, value: null)?.Dispose();
    }).Uninterrupted;

    private IO<T> Using<T>(Func<Fin<T>> run) => IO.lift(() => {
        lock (_lattice.IsSome ? new Lock() : _gate) return Volatile.Read(ref _resources) is null ? Fault.Of(RhinoReason.Unavailable, _source) : run();
    });

    // --- [POINTS]

    public IO<Seq<Point3d>> Points(Seq<Point3d> points)
        => Calls.OnGeometry(_guides, Using(() => Checked(points).Bind(valid => _lattice.Match<Fin<Seq<Point3d>>>(
            Some: lattice => lattice.At(valid),
            None: () => _built switch {
                Morph.NativeMorph native => Moved(native, valid),
                Func<Point3d, Fin<Point3d>> map => Calls.Each(valid, (point, index) => map(point).MapFail(error => error.Indexed(index))),
                MorphControl or null => Fault.Of(RhinoReason.Unavailable, _source),
            })).Bind(static moved => Checked(moved))));

    private unsafe Fin<Seq<Point3d>> Moved(Morph.NativeMorph morph, Seq<Point3d> points) {
        Point3d[] moved = [.. points];
        rhino_status status = morph.Handle.Retained(held => {
            fixed (Point3d* first = moved) return ModelingNative.rhino_morph_apply((rhino_morph*)held, _settings, geometry: null, first, (nuint)moved.Length);
        });
        return morph.Answered(status.ToFin(moved.Length, toSeq(moved)))
            .MapFail(error => System.Array.FindIndex(moved, static point => !point.IsValid) switch { < 0 => error, var index => error.Indexed(index) });
    }

    private static Fin<Seq<Point3d>> Checked(Seq<Point3d> points)
        => points.ForAll(static point => point.IsValid)
            ? points
            : points.AsEnumerable().Index().First(static row => !row.Item.IsValid) switch { (var index, var point) => Fault.Of(RhinoReason.Invalid, point, index) };

    // --- [TANGENTS]

    [Description("Linear part of the morph at each point, which also carries a vector that starts there")]
    public IO<Seq<Transform>> Tangents(Seq<Point3d> at)
        => Points(at.Bind(Probed).Strict())
            .MapFail(static error => Error.Many(error.FoldM(static leaf =>
                Seq(leaf is Fault<RhinoReason> { Index.IsSome: true } fault ? fault with { Index = fault.Index.Map(static probe => probe / s_probes) } : leaf)).As()))
            .Bind(moved => IO.lift(() => Calls.Each(at, (point, index) => Tangent(point, moved.Skip(s_probes * index).Take(s_probes).Strict(), index))));

    private Seq<Point3d> Probed(Point3d at) => [at, .. s_axes.Bind(axis => Seq(at + Reach(at) * axis, at - Reach(at) * axis))];

    private double Reach(Point3d at) => double.Max(_settings.tolerance, RhinoMath.SqrtEpsilon * double.Max(1d, at.MaximumCoordinate));

    private Fin<Transform> Tangent(Point3d at, Seq<Point3d> moved, int index) {
        double span = 2d * Reach(at);
        return Fault.Ensure(
            Transform.ChangeBasis(moved[0], (moved[1] - moved[2]) / span, (moved[3] - moved[4]) / span, (moved[5] - moved[6]) / span,
                Point3d.Origin, Vector3d.XAxis, Vector3d.YAxis, Vector3d.ZAxis) * Transform.Translation(Point3d.Origin - at),
            static tangent => tangent.IsValid, RhinoReason.Invalid, index);
    }

    public IO<Seq<Plane>> Planes(Seq<Plane> planes)
        => from valid in IO.lift(() => Calls.Each(planes, static (plane, index) => Fault.Ensure(plane, static held => held.IsValid, RhinoReason.Invalid, index)))
           from tangents in Tangents(valid.Map(static plane => plane.Origin).Strict())
           from moved in IO.lift(() => Calls.Each(valid, (plane, index) => Fault.Ensure(
               Plane.CreateFromFrame(tangents[index] * plane.Origin, tangents[index] * plane.XAxis, tangents[index] * plane.YAxis), static held => held.IsValid, RhinoReason.Declined, index)))
           select moved;

    // --- [PIECES]

    [Description("Move that carries a rigid piece, a block or any other object, by the point it stands on")]
    public IO<Seq<Transform>> Placements(Seq<Point3d> at) => Moves(PieceFit.Rigid, at);

    private IO<Seq<Transform>> Moves(PieceFit fit, Seq<Point3d> at)
        => IO.lift(() => Conversions.Known(fit)).Bind(known => known is PieceFit.Stretched
            ? IO.pure(at.Map(static _ => Transform.Identity).Strict())
            : Tangents(at).Bind(tangents => IO.lift(() => Calls.Each(at, (center, index) => Placed(known, center, tangents[index], index)))));

    private static Fin<Transform> Placed(PieceFit fit, Point3d center, Transform tangent, int index) {
        bool split = tangent.DecomposeAffine(out _, out Transform turn, out Transform principal, out Vector3d stretch);
        Vector3d share = new(1d / double.Abs(stretch.X), 1d / double.Abs(stretch.Y), 1d / double.Abs(stretch.Z));
        (Point3d to, Transform local) = fit is PieceFit.Rigid ? (tangent * center, turn) : (center, principal * Transform.Diagonal(share) * principal.Transpose());
        Transform placed = Transform.Translation(to - Point3d.Origin) * local * Transform.Translation(Point3d.Origin - center);
        return Fault.Unless(split && placed.IsValid, RhinoReason.Declined, tangent, index).Map(_ => placed);
    }

    public IO<Shapes<T>> Copies<T>(Seq<T> subjects, PieceFit fit = default) where T : GeometryBase
        => Operations.Detached(subjects, held =>
            from moves in Moves(fit, held.Map(static piece => piece.GetBoundingBox(accurate: false).Center).Strict())
            from copies in held.ForAll(piece => piece.IsDeformable && !Refits(piece))
                ? Scopes.Acquired(Scopes.Transfer(held.Map(static piece => Calls.Copied<GeometryBase>(piece)))).Bind(pieces => Laid<T>(fit, moves, pieces)).BracketFail()
                : Scopes.Transfer(held.Map((piece, index) => EditSequence<T>.Apply(piece, Step.Then<T>(copy => Edited(copy, fit, moves[index])))))
            select Shapes<T>.Corresponding(copies));

    [Description("Edit of one object, so that each object of a document can take a fit of its own")]
    public Step<T> Stepped<T>(PieceFit fit = default) where T : GeometryBase
        => Step.Then<T>(copy => Moves(fit, [copy.GetBoundingBox(accurate: false).Center]).Bind(moves => Edited(copy, fit, moves[0])));

    private IO<T> Edited<T>(T copy, PieceFit fit, Transform move) where T : GeometryBase
        => (from placed in fit is PieceFit.Stretched ? IO.pure(copy) : Scopes.Retained(copy, Step.Transformed<T>(move).Run(copy))
            from edited in fit is PieceFit.Rigid ? IO.pure(placed) : Reshaped(placed)
            from carried in ReferenceEquals(copy, edited) ? unitIO : IO.lift(() => UserData.Copy(copy, edited))
            select edited).BracketFail();

    private bool Refits(GeometryBase piece) => !_settings.preserve_structure && piece is (Surface and not Extrusion) or (Curve and not NurbsCurve);

    private IO<T> Reshaped<T>(T copy) where T : GeometryBase
        => copy switch {
            Surface surface when Refits(surface) =>
                (from brep in Scopes.Acquired(Calls.Of(surface.ToBrep))
                 from moved in InPlace(brep)
                 from face in Scopes.Transfer(Calls.Of(brep.Faces[0].DuplicateSurface), static surface => IO.lift(Conversions.Cast<T>(surface, surface.ObjectType)))
                 select face).Bracket(),
            Curve curve when Refits(curve) =>
                Scopes.Transfer(Calls.Of(curve.ToNurbsCurve), nurbs => InPlace(nurbs).Bind(_ => IO.lift(Conversions.Cast<T>(nurbs, nurbs.ObjectType)))),
            _ => (from deformable in Scopes.Retained(copy, Step.Deformable<T>().Run(copy))
                  from moved in InPlace(deformable)
                  select deformable).BracketFail(),
        };

    private IO<Seq<GeometryBase>> InPlace(GeometryBase piece) => Laid<GeometryBase>(PieceFit.Stretched, [Transform.Identity], [piece]);

    private IO<Seq<T>> Laid<T>(PieceFit fit, Seq<Transform> moves, Seq<GeometryBase> pieces) where T : GeometryBase
        => cancelToken.Bind(token => Calls.OnGeometry(_guides + pieces, Using(() => {
            Fin<T>[] laid = new Fin<T>[pieces.Count];
            ParallelOptions pace = new() { MaxDegreeOfParallelism = _lattice.IsSome ? Environment.ProcessorCount : 1, CancellationToken = token };
            _ = Parallel.For(0, pieces.Count, pace, index => laid[index] =
                from placed in Fault.Unless(fit is PieceFit.Stretched || pieces[index].Transform(moves[index]), RhinoReason.Declined, pieces[index].ObjectType, index)
                from moved in fit is PieceFit.Rigid ? unit : Morphed(pieces[index]).MapFail(error => error.Indexed(index))
                from valid in Calls.Validated<T>(pieces[index], pieces[index].ObjectType, index)
                select valid);
            return Calls.Each(toSeq(laid), static (outcome, _) => outcome);
        })));

    private unsafe Fin<Unit> Morphed(GeometryBase piece) {
        rhino_morph_settings settings = _settings with { preserve_structure = _settings.preserve_structure && piece is not Brep { Faces.Count: > 1 } };
        return Fault.Unless(SpaceMorph.IsMorphable(piece), RhinoReason.Mismatched, piece.ObjectType).Bind(_ => _built switch {
            Morph.NativeMorph native => native.Answered(native.Handle.Retained(morph =>
                ModelingNative.rhino_morph_apply((rhino_morph*)morph, settings, (ON_Geometry*)Interop.NativeGeometryNonConstPointer(piece), points: null, count: 0)).ToFin(piece.ObjectType, unit)),
            MorphControl control => Fault.Unless(
                (control.PreserveStructure = settings.preserve_structure) == control.PreserveStructure && control.Morph(piece), RhinoReason.Declined, piece.ObjectType),
            Func<Point3d, Fin<Point3d>> map => new PointMorph(new Morph.PointMap(map), settings).Applied(piece),
            null => Fault.Of(RhinoReason.Unavailable, _source),
        });
    }

    private sealed class PointMorph : SpaceMorph {
        private readonly Morph.PointMap _map;

        internal PointMorph(Morph.PointMap map, rhino_morph_settings settings)
            => (_map, Tolerance, PreserveStructure, QuickPreview) = (map, settings.tolerance, settings.preserve_structure, settings.quick_preview);

        internal Fin<Unit> Applied(GeometryBase piece) => _map.Answered(Fault.Unless(Morph(piece), RhinoReason.Declined, piece.ObjectType));

        public override Point3d MorphPoint(Point3d point) => _map.At(point).IfNone(point);
    }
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
               .Map(carried => Rail.Turn(carried, pair.Second.Frame))).As()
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
        return Carried(frame, _path.PointAt(t), _path.TangentAt(t)).Map(carried => Rail.Spun(carried, span switch {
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
