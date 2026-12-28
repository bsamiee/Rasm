using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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

public closed record BendExtent {
    public static BendExtent ThroughPoint { get; } = new Plain(nameof(ThroughPoint));
    public static BendExtent Spine { get; } = new Plain(nameof(Spine));

    private sealed record Plain(string Name) : BendExtent { public override string ToString() => Name; }

    public sealed record Angle(double Radians) : BendExtent;
}

public readonly union StretchReach(double, Point3d);

public readonly union CageSource(MorphControl, CageControl);

public enum PieceFit { Stretched, Sized, Rigid }

public closed record Morph {
    public sealed record Bend(Line Axis, Point3d Through) : Morph {
        public BendExtent Extent { get; init; } = BendExtent.ThroughPoint;

        public bool Symmetric { get; init; }

        public bool Attenuated { get; init; } = true;

        internal (Option<double> Angle, bool Straight) Arc
            => (Extent is BendExtent.Angle { Radians: var radians } ? Some(radians) : None, Extent != BendExtent.ThroughPoint);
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

    public sealed record Cage(CageSource Source) : Morph;

    public sealed record MeshCage(Mesh Base, Mesh Target) : Morph;

    public sealed record Along(Rail Base, Rail Target, Spacing Sampling) : Morph {
        public LawPlacement Placement { get; init; } = new();
    }

    public sealed record Function(Func<Point3d, Point3d> Map) : Morph;

    public sealed record Host(SpaceMorph Value) : Morph;

    public sealed record Sequence(Seq<Morph> Parts) : Morph;

    internal sealed record NativeMorph(nint Address, Seq<PointMap> Functions) {
        internal Fin<T> Answered<T>(Fin<T> outcome) => Functions.Rev().Fold(outcome, static (held, function) => function.Answered(held));
    }

    internal readonly union Part(SpaceMorph, MorphControl, Func<Point3d, Fin<Point3d>>, rhino_morph_definition);

    internal readonly union Built(NativeMorph, SpaceMorph, MorphControl, Func<Point3d, Fin<Point3d>>);

    public bool PreserveStructure { get; init; }

    private Seq<GeometryBase> Guides
        => this switch {
            Flow flow => [flow.Base, flow.Target, .. flow.Onto.ToSeq()],
            Splop splop => [splop.Surface],
            Sporph sporph => [sporph.Base, sporph.Target],
            Cage { Source: MorphControl control } => [control],
            Cage { Source: CageControl control } => control.Shape.Guides,
            MeshCage meshes => [meshes.Base, meshes.Target],
            Along along => [.. along.Base.Guides, .. along.Target.Guides],
            Bend or Twist or Maelstrom or Stretch or Taper or Cage or Function or Host or Sequence => [],
        };

    // --- [PREPARATION]

    public IO<PreparedMorph> Prepare(Conditions conditions) {
        rhino_morph_settings settings = new() {
            tolerance = conditions.Tolerances.Absolute,
            preserve_structure = PreserveStructure,
            quick_preview = conditions.Fidelity == Fidelity.Draft,
        };
        Seq<Morph> parts = toSeq(SuperEnumerable.TraverseDepthFirst(this, static part => part is Sequence nested ? nested.Parts : Seq<Morph>()))
            .Filter(static part => part is not Sequence).Strict();
        Seq<GeometryBase> guides = parts.Bind(static part => part.Guides).Strict();
        IO<Built> make =
            from native in IO.lift(static () => Native.Available)
            from made in parts.MapM(part => part.Made(conditions, settings, native))
            from built in Composed(parts, made, native)
            select built;
        IO<PreparedMorph> prepare = Scopes.Acquired(Scopes.Transfer(Resources.NewIO(parent: null), resources =>
            make.Scoped(resources).Map(built => new PreparedMorph(this, guides, parts is [Cage { Source: CageControl control }] ? control.Everywhere : None, built, settings, resources))),
            static prepared => prepared.Release);
        return parts.Exists(static part => part is Flow) ? prepare.OnMainThread : Calls.OnGeometry(guides, prepare);
    }

    // --- [APPLICATION]

    public IO<Seq<Point3d>> Points(Conditions conditions, Seq<Point3d> points) => Prepare(conditions).Bind(prepared => prepared.Points(points)).Bracket();

    public IO<Seq<Transform>> Tangents(Conditions conditions, Seq<Point3d> at) => Prepare(conditions).Bind(prepared => prepared.Tangents(at)).Bracket();

    public IO<Seq<Vector3d>> Vectors(Conditions conditions, Seq<(Point3d Tail, Vector3d Direction)> vectors)
        => Prepare(conditions).Bind(prepared => prepared.Vectors(vectors)).Bracket();

    public IO<Seq<Plane>> Planes(Conditions conditions, Seq<Plane> planes) => Prepare(conditions).Bind(prepared => prepared.Planes(planes)).Bracket();

    public IO<Seq<Transform>> Fitted(Conditions conditions, PieceFit fit, Seq<GeometryBase> pieces)
        => Prepare(conditions).Bind(prepared => prepared.Fitted(fit, pieces)).Bracket();

    public IO<Shapes<T>> Copies<T>(Conditions conditions, Seq<T> subjects, PieceFit fit = default) where T : GeometryBase
        => Prepare(conditions).Bind(prepared => prepared.Copies(subjects, fit)).Bracket();

    // --- [MORPHERS]

    private unsafe IO<Part> Made(Conditions conditions, rhino_morph_settings settings, bool native)
        => this switch {
            Bend { Extent: BendExtent.Angle { Radians: var radians } } bend when !RhinoMath.IsValidDouble(radians) => IO.fail<Part>(Fault.Of(RhinoReason.Invalid, bend.Extent)),
            Bend { Attenuated: false } bend => Stated(native, new() {
                kind = rhino_morph_kind.bend,
                source = new() {
                    bend = new() {
                        spine = bend.Axis,
                        through = bend.Through,
                        angle_degrees = Conversions.Unset(bend.Arc.Angle.Map(double.RadiansToDegrees)),
                        straight = bend.Arc.Straight,
                        symmetric = bend.Symmetric,
                        non_attenuated = true,
                    },
                },
            }),
            Bend bend => Hosted(() => bend.Arc.Angle.Match(
                Some: radians => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, radians, bend.Arc.Straight, bend.Symmetric),
                None: () => new BendSpaceMorph(bend.Axis.From, bend.Axis.To, bend.Through, bend.Arc.Straight, bend.Symmetric)), static morph => morph.IsValid, settings),
            Flow { Onto.IsNone: true, Radii.IsNone: true, Stairlike.IsNone: true } flow => Hosted(
                () => new FlowSpaceMorph(flow.Base, flow.Target, flow.ReverseBase, flow.ReverseTarget, !flow.Stretching), static morph => morph.IsValid, settings),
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
            Twist twist => Hosted(() => new TwistSpaceMorph { TwistAxis = twist.Axis, TwistAngleRadians = twist.Angle, InfiniteTwist = twist.Infinite },
                static morph => morph.TwistAxis.IsValid && RhinoMath.IsValidDouble(morph.TwistAngleRadians), settings),
            Maelstrom whirl => Hosted(() => new MaelstromSpaceMorph(whirl.Plane, whirl.Inner, whirl.Outer, whirl.Angle), static morph => morph.IsValid, settings),
            Splop splop => Hosted(() => new SplopSpaceMorph(splop.Plane, splop.Surface, splop.At, Conversions.Unset(splop.Scale), Conversions.Unset(splop.Angle)),
                static morph => morph.IsValid, settings),
            Sporph sporph => Hosted(() => sporph.At.Match(
                Some: at => new SporphSpaceMorph(sporph.Base, sporph.Target, at.Base, at.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) },
                None: () => new SporphSpaceMorph(sporph.Base, sporph.Target) { ConstrainNormal = Conversions.Unset(sporph.Normal) }), static morph => morph.IsValid, settings),
            Stretch { Reach: double length } stretch => Hosted(() => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, length), static morph => morph.IsValid, settings),
            Stretch { Reach: Point3d end } stretch => Hosted(() => new StretchSpaceMorph(stretch.Axis.From, stretch.Axis.To, end), static morph => morph.IsValid, settings),
            Stretch => IO.fail<Part>(Fault.Of(RhinoReason.Missing, nameof(Stretch.Reach))),
            Taper taper => Hosted(() => new TaperSpaceMorph(taper.Axis.From, taper.Axis.To, taper.Start, taper.End, taper.Flat, taper.Infinite), static morph => morph.IsValid, settings),
            MeshCage meshes => Hosted(() => new MeshCageMorph(meshes.Base, meshes.Target), static morph => morph.IsValid, settings),
            Cage { Source: MorphControl { IsValid: false } control } => IO.fail<Part>(Fault.Of(RhinoReason.Declined, control.ObjectType)),
            Cage { Source: MorphControl control } => native
                ? IO.pure<Part>(control)
                : Scopes.Acquired(Calls.Copied(control, held =>
                    (held.SpaceMorphTolerance, held.PreserveStructure, held.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview))).Map(static Part (held) => held),
            Cage { Source: CageControl control } => control.Everywhere.Filter(_ => !native).Match(
                Some: static lattice => IO.pure(PointsMap(lattice.At)),
                None: () => (control with { Tolerance = settings.tolerance, PreserveStructure = settings.preserve_structure, QuickPreview = settings.quick_preview })
                    .Create().Map(static Part (held) => held)),
            Cage => IO.fail<Part>(Fault.Of(RhinoReason.Missing, nameof(Cage.Source))),
            Along along => from source in IO.lift(new FrameArray.Along(along.Base, along.Sampling).Stations(conditions.Tolerances))
                           from target in IO.lift(new FrameArray.Along(along.Target, new Spacing.Stations(CurveMeasure.NormalizedLength, source.Map(static station => station.Normalized))).Stations(conditions.Tolerances))
                           from paired in IO.lift(Fault.Unless(source.Count >= 2 && source.Count == target.Count, RhinoReason.Mismatched, (source.Count, target.Count)))
                           from origin in RailFlow.Of(along.Base.Path, source)
                           from destination in RailFlow.Of(along.Target.Path, target)
                           select (Part)new Func<Point3d, Fin<Point3d>>(point => origin.Flowed(destination, along.Placement, point)),
            Function function => IO.pure(PointsMap(function.Map)),
            Host { Value: var morph } => IO.pure(native && morph.Address is not 0 ? (Part)morph : PointsMap(morph.MorphPoint)),
            Sequence sequence => IO.fail<Part>(Fault.Of(RhinoReason.Unsupported, sequence)),
        };

    private static Part PointsMap(Func<Point3d, Point3d> map) => new Func<Point3d, Fin<Point3d>>(point => map(point));

    private static IO<Part> Stated(bool native, rhino_morph_definition definition) => native ? IO.pure<Part>(definition) : IO.fail<Part>(Native.Unavailable);

    private IO<Part> Hosted<TMorph>(Func<TMorph> create, Func<TMorph, bool> valid, rhino_morph_settings settings) where TMorph : SpaceMorph, IDisposable
        => Scopes.Acquired(IO.lift(create)).Bind(morph => IO.lift(() => Fault.Unless(valid(morph), RhinoReason.Declined, this).Map(_ => {
            (morph.Tolerance, morph.PreserveStructure, morph.QuickPreview) = (settings.tolerance, settings.preserve_structure, settings.quick_preview);
            return (Part)morph;
        })));

    // --- [COMPOSITION]

    private IO<Built> Composed(Seq<Morph> parts, Seq<Part> made, bool native)
        => made switch {
            _ when native && made.Exists(static part => part is not Func<Point3d, Fin<Point3d>>) =>
                from defined in made.MapM(Defined)
                from joined in Scopes.Acquired(IO.lift(() => Joined(defined.Map(static part => part.Definition).Strict(), defined.Choose(static part => part.Function).Strict())), Destroyed)
                select (Built)joined,
            [SpaceMorph morph] => IO.pure<Built>(morph),
            [MorphControl control] => IO.pure<Built>(control),
            _ => IO.lift(() => Calls.Each(made, (part, index) => Mapping(part, parts[index], index)))
                .Map(static Built (maps) => new Func<Point3d, Fin<Point3d>>(point => maps.FoldM(point, static (at, map) => map(at).Bind(static moved => Valid(moved))).As())),
        };

    private unsafe IO<(rhino_morph_definition Definition, Option<PointMap> Function)> Defined(Part part)
        => part switch {
            rhino_morph_definition definition => IO.pure((definition, Option<PointMap>.None)),
            MorphControl control => IO.pure((
                new rhino_morph_definition { kind = rhino_morph_kind.control, source = new() { control = (ON_Geometry*)Interop.NativeGeometryConstPointer(control) } }, Option<PointMap>.None)),
            SpaceMorph morph => IO.pure((new rhino_morph_definition { kind = rhino_morph_kind.host, source = new() { host = (ON_SpaceMorph*)morph.Address } }, Option<PointMap>.None)),
            Func<Point3d, Fin<Point3d>> map => Scopes.Acquired(IO.lift(() => new GCHandle<PointMap>(new PointMap(map)))).Map(static held => (
                new rhino_morph_definition { kind = rhino_morph_kind.function, source = new() { function = PointMap.Lowered(held) } }, Some(held.Target))),
            null => IO.fail<(rhino_morph_definition, Option<PointMap>)>(Fault.Of(RhinoReason.Missing, this)),
        };

    private static Fin<Func<Point3d, Fin<Point3d>>> Mapping(Part part, Morph source, int index)
        => part switch {
            Func<Point3d, Fin<Point3d>> map => map,
            SpaceMorph morph => new Func<Point3d, Fin<Point3d>>(point => morph.MorphPoint(point)),
            MorphControl or rhino_morph_definition or null => Fault.Of(RhinoReason.Unavailable, source, index),
        };

    private unsafe Fin<NativeMorph> Joined(Seq<rhino_morph_definition> definitions, Seq<PointMap> functions) {
        fixed (rhino_morph_definition* first = definitions.AsSpan()) {
            nint parts = (nint)first;
            return Native.Value<nint>(this, morph => ModelingNative.rhino_morph_create((rhino_morph_definition*)parts, (nuint)definitions.Count, (rhino_morph**)morph))
                .Map(address => new NativeMorph(address, functions));
        }
    }

    private static unsafe IO<Unit> Destroyed(NativeMorph morph) => IO.lift(() => ModelingNative.rhino_morph_destroy((rhino_morph*)morph.Address));

    private static Fin<Point3d> Valid(Point3d point) => point.IsValid ? point : Fault.Of(RhinoReason.Invalid, point);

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

        internal static unsafe rhino_morph_function Lowered(GCHandle<PointMap> held) => new() { context = (void*)GCHandle<PointMap>.ToIntPtr(held), place = &Placed };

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
        lock (_gate) return _resources is null ? Fault.Of(RhinoReason.Unavailable, _source) : run();
    });

    // --- [POINTS]

    public IO<Seq<Point3d>> Points(Seq<Point3d> points)
        => Calls.OnGeometry(_guides, Using(() => Checked(points).Bind(valid => _lattice.Match<Fin<Seq<Point3d>>>(
            Some: lattice => lattice.At(valid),
            None: () => _built switch {
                Morph.NativeMorph native => Moved(native, valid),
                SpaceMorph morph => valid.Map(morph.MorphPoint).Strict(),
                Func<Point3d, Fin<Point3d>> map => Calls.Each(valid, (point, index) => map(point).MapFail(error => error.Indexed(index))),
                MorphControl or null => Fault.Of(RhinoReason.Unavailable, _source),
            })).Bind(static moved => Checked(moved))));

    private static unsafe Fin<Seq<Point3d>> Moved(Morph.NativeMorph morph, Seq<Point3d> points) {
        Point3d[] moved = [.. points];
        fixed (Point3d* first = moved) {
            Fin<Seq<Point3d>> outcome = ModelingNative.rhino_morph_points_apply((rhino_morph*)morph.Address, first, (nuint)moved.Length).ToFin(moved.Length, toSeq(moved));
            return morph.Answered(outcome).MapFail(error => System.Array.FindIndex(moved, static point => !point.IsValid) switch { < 0 => error, var index => error.Indexed(index) });
        }
    }

    private static Fin<Seq<Point3d>> Checked(Seq<Point3d> points)
        => points.ForAll(static point => point.IsValid)
            ? points
            : points.AsEnumerable().Index().First(static row => !row.Item.IsValid) switch { (var index, var point) => Fault.Of(RhinoReason.Invalid, point, index) };

    // --- [TANGENTS]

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

    public IO<Seq<Vector3d>> Vectors(Seq<(Point3d Tail, Vector3d Direction)> vectors)
        => Tangents(vectors.Map(static vector => vector.Tail).Strict())
            .Map(tangents => tangents.Zip(vectors, static (tangent, vector) => tangent * vector.Direction).Strict());

    public IO<Seq<Plane>> Planes(Seq<Plane> planes)
        => from valid in IO.lift(() => Calls.Each(planes, static (plane, index) => Fault.Ensure(plane, static held => held.IsValid, RhinoReason.Invalid, index)))
           from tangents in Tangents(valid.Map(static plane => plane.Origin).Strict())
           from moved in IO.lift(() => Calls.Each(valid, (plane, index) => Fault.Ensure(
               Plane.CreateFromFrame(tangents[index] * plane.Origin, tangents[index] * plane.XAxis, tangents[index] * plane.YAxis), static held => held.IsValid, RhinoReason.Declined, index)))
           select moved;

    // --- [PIECES]

    public IO<Seq<Transform>> Fitted(PieceFit fit, Seq<GeometryBase> pieces)
        => from known in IO.lift(() => Conversions.Known(fit))
           let centers = pieces.Map(static piece => piece.GetBoundingBox(accurate: false).Center).Strict()
           from moves in known is PieceFit.Stretched
               ? IO.pure(centers.Map(static _ => Transform.Identity).Strict())
               : Tangents(centers).Bind(tangents => IO.lift(() => Calls.Each(centers, (center, index) => Placed(known, center, tangents[index], index))))
           select moves;

    private static Fin<Transform> Placed(PieceFit fit, Point3d center, Transform tangent, int index) {
        bool split = tangent.DecomposeAffine(out _, out Transform turn, out Transform principal, out Vector3d stretch);
        Vector3d share = new(1d / double.Abs(stretch.X), 1d / double.Abs(stretch.Y), 1d / double.Abs(stretch.Z));
        (Point3d to, Transform local) = fit is PieceFit.Rigid ? (tangent * center, turn) : (center, principal * Transform.Diagonal(share) * principal.Transpose());
        Transform placed = Transform.Translation(to - Point3d.Origin) * local * Transform.Translation(Point3d.Origin - center);
        return Fault.Unless(split && placed.IsValid, RhinoReason.Declined, tangent, index).Map(_ => placed);
    }

    public IO<Shapes<T>> Copies<T>(Seq<T> subjects, PieceFit fit = default) where T : GeometryBase
        => Calls.OnGeometry([.. _guides, .. subjects],
            from moves in Fitted(fit, subjects.Map(static GeometryBase (subject) => subject).Strict())
            from copies in subjects.ForAll(piece => piece.IsDeformable && !Refits(piece))
                ? Together(subjects, fit, moves)
                : Scopes.Transfer(subjects.Map((subject, index) => EditSequence<T>.Apply(subject, Step.Then<T>(copy => Edited(copy, fit, moves[index])))))
            select Shapes<T>.Corresponding(copies));

    private IO<Seq<T>> Together<T>(Seq<T> subjects, PieceFit fit, Seq<Transform> moves) where T : GeometryBase
        => (from copies in Scopes.Acquired(Scopes.Transfer(subjects.Map(static subject => Calls.Copied<GeometryBase>(subject))))
            from placed in IO.lift(() => fit is PieceFit.Stretched
                ? unit
                : Calls.Each(copies, (copy, index) => Fault.Unless(copy.Transform(moves[index]), RhinoReason.Declined, copy.ObjectType, index)).Map(static _ => unit))
            from moved in fit is PieceFit.Rigid ? unitIO : ApplyInPlace(copies)
            from valid in IO.lift(() => Calls.Each(copies, static (copy, index) => Calls.Validated<T>(copy, copy.ObjectType, index)))
            select valid).BracketFail();

    public Step<T> Stepped<T>(PieceFit fit = default) where T : GeometryBase => Step.Then<T>(copy => Fitted(fit, [copy]).Bind(moves => Edited(copy, fit, moves[0])));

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
                 from moved in ApplyInPlace(brep)
                 from face in Scopes.Transfer(Calls.Of(brep.Faces[0].DuplicateSurface), static surface => IO.lift(Conversions.Cast<T>(surface, surface.ObjectType)))
                 select face).Bracket(),
            Curve curve when Refits(curve) =>
                Scopes.Transfer(Calls.Of(curve.ToNurbsCurve), nurbs => ApplyInPlace(nurbs).Bind(_ => IO.lift(Conversions.Cast<T>(nurbs, nurbs.ObjectType)))),
            _ => (from deformable in Scopes.Retained(copy, Step.Deformable<T>().Run(copy))
                  from moved in ApplyInPlace(deformable)
                  select deformable).BracketFail(),
        };

    public IO<Unit> ApplyInPlace(params Seq<GeometryBase> staged) {
        return Calls.OnGeometry(_guides + staged, Using(() => _built switch {
            Morph.NativeMorph native => Each(geometry => Reshape(native, geometry)),
            MorphControl control => Each(geometry => {
                control.PreserveStructure = Preserves(geometry);
                return Fault.Unless(control.Morph(geometry), RhinoReason.Declined, geometry.ObjectType);
            }),
            SpaceMorph morph => Each(geometry => {
                morph.PreserveStructure = Preserves(geometry);
                return Fault.Unless(morph.Morph(geometry), RhinoReason.Declined, geometry.ObjectType);
            }),
            Func<Point3d, Fin<Point3d>> map => Each(geometry => PointMorph.Apply(new Morph.PointMap(map), _settings with { preserve_structure = Preserves(geometry) }, geometry)),
            null => Fault.Of(RhinoReason.Unavailable, _source),
        }));

        Fin<Unit> Each(Func<GeometryBase, Fin<Unit>> apply)
            => staged.Map(static (geometry, index) => (Geometry: geometry, Index: index)).FoldM(unit, (_, row) =>
                Fault.Unless(SpaceMorph.IsMorphable(row.Geometry), RhinoReason.Mismatched, row.Geometry.ObjectType)
                    .Bind(_ => apply(row.Geometry)).MapFail(error => error.Indexed(row.Index))).As();
    }

    private bool Preserves(GeometryBase piece) => _settings.preserve_structure && piece is not Brep { Faces.Count: > 1 };

    private unsafe Fin<Unit> Reshape(Morph.NativeMorph morph, GeometryBase geometry) {
        rhino_status status = ModelingNative.rhino_morph_geometry_apply(
            (rhino_morph*)morph.Address, _settings with { preserve_structure = Preserves(geometry) }, (ON_Geometry*)Interop.NativeGeometryNonConstPointer(geometry));
        GC.KeepAlive(geometry);
        return morph.Answered(status.ToFin(geometry.ObjectType, unit));
    }

    private sealed class PointMorph : SpaceMorph {
        private readonly Morph.PointMap _map;

        private PointMorph(Morph.PointMap map, rhino_morph_settings settings)
            => (_map, Tolerance, PreserveStructure, QuickPreview) = (map, settings.tolerance, settings.preserve_structure, settings.quick_preview);

        internal static Fin<Unit> Apply(Morph.PointMap map, rhino_morph_settings settings, GeometryBase geometry)
            => map.Answered(Fault.Unless(new PointMorph(map, settings).Morph(geometry), RhinoReason.Declined, geometry.ObjectType));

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

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class HostMorphs {
    extension(SpaceMorph morph) {
        internal nint Address => morph switch {
            BendSpaceMorph bend => Held(bend),
            FlowSpaceMorph flow => Held(flow),
            MaelstromSpaceMorph whirl => Held(whirl),
            MeshCageMorph cage => Held(cage),
            SplopSpaceMorph splop => Held(splop),
            SporphSpaceMorph sporph => Held(sporph),
            StretchSpaceMorph stretch => Held(stretch),
            TaperSpaceMorph taper => Held(taper),
            TwistSpaceMorph twist => Held(twist),
            _ => 0,
        };
    }

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(BendSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(FlowSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(MaelstromSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(MeshCageMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(SplopSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(SporphSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(StretchSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(TaperSpaceMorph morph);

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "m_space_morph")]
    private static extern ref nint Held(TwistSpaceMorph morph);
}
