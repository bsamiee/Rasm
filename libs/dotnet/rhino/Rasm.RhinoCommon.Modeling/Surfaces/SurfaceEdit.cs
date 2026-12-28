using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rhino;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SurfaceEdit : GeometryEdit<Surface> {
    public static SurfaceEdit Linearize { get; } = new Plain(nameof(Linearize), static conditions => Fitted(conditions.Tolerances, rhino_fit_kind.linearize, static surface => surface.Nurbs));
    public static SurfaceEdit Straighten { get; } = new Plain(nameof(Straighten), static conditions => Fitted(conditions.Tolerances, rhino_fit_kind.straighten, IO.pure));
    public static SurfaceEdit Transpose { get; } = new Plain(nameof(Transpose), static _ => Step.Of<Surface>(static surface => surface.Transpose(inPlace: true) is not null));

    private sealed record Plain(string Name, Func<Conditions, Step<Surface>> Steps) : SurfaceEdit {
        public override string ToString() => Name;
    }

    public sealed record Extend(IsoStatus Side, double Length) : SurfaceEdit {
        public bool Smoothed { get; init; } = true;
    }

    public sealed record Cover : SurfaceEdit {
        public Option<Interval> U { get; init; }
        public Option<Interval> V { get; init; }
    }

    public sealed record Reparameterize(SurfaceDirection Direction, Interval Domain) : SurfaceEdit;

    public sealed record Rebuild(int UPoints, int VPoints) : SurfaceEdit, IDomains<Rebuild> {
        internal const int PointLimit = 1000;

        [Range(1, KnotChange.MaximumDegree)] public int UDegree { get; init; } = 3;
        [Range(1, KnotChange.MaximumDegree)] public int VDegree { get; init; } = 3;

        public static Seq<DomainRule<Rebuild>> Domains { get; } = [
            DomainRule.Of(static (Rebuild held) => held.UPoints, static held => KnotChange.PointScale(held.UDegree, PointLimit)),
            DomainRule.Of(static (Rebuild held) => held.VPoints, static held => KnotChange.PointScale(held.VDegree, PointLimit)),
        ];
    }

    public sealed record RebuildAlong(SurfaceDirection Direction, int Points) : SurfaceEdit {
        public LoftType Type { get; init; } = LoftType.Normal;
        public Option<double> Accuracy { get; init; }
    }

    public sealed record Fit : SurfaceEdit {
        [Range(2, KnotChange.MaximumDegree)] public int UDegree { get; init; } = 3;
        [Range(2, KnotChange.MaximumDegree)] public int VDegree { get; init; } = 3;
        public Option<double> Accuracy { get; init; }
    }

    public sealed record Offset(double Distance) : SurfaceEdit {
        public Seq<(SurfaceAddress At, double Distance)> Varied { get; init; }
    }

    public sealed record Smooth(Smoothing Smoothing) : SurfaceEdit;

    public sealed record SoftMove(SurfaceAddress At, Vector3d Delta, double UFalloff, double VFalloff) : SurfaceEdit {
        public bool FixEdges { get; init; }
    }

    public sealed record Reverse(SurfaceDirection Direction) : SurfaceEdit;

    public sealed record Periodic(SurfaceDirection Direction) : SurfaceEdit {
        public bool Smoothed { get; init; } = true;
    }

    public sealed record Close(SurfaceDirection Direction) : SurfaceEdit;

    public sealed record Seam(SurfaceDirection Direction, double At) : SurfaceEdit;

    public sealed record Collapse(IsoStatus Side) : SurfaceEdit {
        public Option<Point3d> To { get; init; }
    }

    public sealed record Knots(SurfaceDirection Direction, KnotChange Change) : SurfaceEdit;

    public sealed record ControlPoints(params Seq<((int U, int V) At, ControlChange Change)> Changes) : SurfaceEdit;

    public sealed record MatchSide(IsoStatus Side, Curve Target) : SurfaceEdit {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public int Levels { get; init; } = 1;
    }

    public override Step<Surface> Stepped(Conditions conditions)
        => this switch {
            Extend { Side: var side, Length: var length, Smoothed: var smoothed } => Modified(surface => surface.Extend(side, length, smoothed)),
            Cover { U: var u, V: var v } => Step.Then<Surface>(surface =>
                from spans in IO.lift(() => Seq((Axis: 0, Kept: u.IfNone(surface.Domain(0))), (Axis: 1, Kept: v.IfNone(surface.Domain(1)))))
                from reached in Calls.Accepted(() => spans.ForAll(span => surface.Domain(span.Axis).IncludesInterval(span.Kept)
                    || surface.Extend(span.Axis, Interval.FromUnion(surface.Domain(span.Axis), span.Kept))))
                from kept in spans.ForAll(span => surface.Domain(span.Axis) == span.Kept) ? IO.pure(surface) : Calls.Of(() => surface.Trim(spans[0].Kept, spans[1].Kept))
                select kept),
            Reparameterize { Direction.Index: var axis, Domain: var domain } => Step.Write<Surface>(surface =>
                IO.lift(Fault.Unless(domain is { IsValid: true, IsIncreasing: true }, RhinoReason.OutOfRange, domain))
                    .Bind(_ => Calls.Accepted(() => surface.SetDomain(axis, domain) && surface.Domain(axis) == domain))),
            Rebuild rebuild => Step.Then<Surface>(surface => IO.lift(SurfaceForm.Degrees(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints, Rebuild.PointLimit))
                .Bind(_ => Calls.Of<Surface>(() => surface.Rebuild(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints)))),
            RebuildAlong { Direction: var direction, Points: var points, Type: var type, Accuracy: var accuracy } =>
                Modified(surface => surface.RebuildOneDirection(direction.Index, points, type, accuracy.IfNone(conditions.Tolerances.Absolute))),
            Fit { UDegree: < 2 or > KnotChange.MaximumDegree } or Fit { VDegree: < 2 or > KnotChange.MaximumDegree } =>
                Step.Then<Surface>(_ => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, this))),
            Fit { UDegree: var uDegree, VDegree: var vDegree, Accuracy: var accuracy } =>
                Modified(surface => surface.Fit(uDegree, vDegree, accuracy.IfNone(conditions.Tolerances.Absolute))),
            Offset { Distance: var distance, Varied.IsEmpty: true } => Modified(surface => surface.Offset(distance, conditions.Tolerances.Absolute)),
            Offset { Distance: var distance, Varied: var varied } => Step.Then<Surface>(surface =>
                from places in IO.lift(() => Calls.Each(varied, (row, index) => surface.Parameter(row.At, index).Map(at => (At: at, row.Distance))))
                let corners = Seq((0d, 0d), (0d, 1d), (1d, 0d), (1d, 1d)).Map(corner => new Point2d(surface.Domain(0).ParameterAt(corner.Item1), surface.Domain(1).ParameterAt(corner.Item2))).Strict()
                let raised = corners.Map(corner => places.Filter(row => row.At.EpsilonEquals(corner, RhinoMath.ZeroTolerance)).Last.Map(static row => row.Distance).IfNone(distance)).Strict()
                let inner = places.Filter(row => !corners.Exists(corner => row.At.EpsilonEquals(corner, RhinoMath.ZeroTolerance))).Strict()
                from made in Calls.Of(() => inner.IsEmpty
                    ? surface.VariableOffset(raised[0], raised[1], raised[2], raised[3], conditions.Tolerances.Absolute)
                    : surface.VariableOffset(raised[0], raised[1], raised[2], raised[3], inner.Map(static row => row.At), inner.Map(static row => row.Distance), conditions.Tolerances.Absolute))
                select made),
            Smooth { Smoothing: var smoothing } => smoothing.Surfaces,
            SoftMove { At: var at, Delta: var delta, UFalloff: var uFalloff, VFalloff: var vFalloff, FixEdges: var fixEdges } =>
                Step.Then<Surface>(surface => IO.lift(() => surface.Parameter(at)).Bind(uv =>
                    Calls.Of(() => Surface.CreateSoftEditSurface(surface, uv, delta, uFalloff, vFalloff, conditions.Tolerances.Absolute, fixEdges)))),
            ControlPoints points => Converted(surface => ControlChange.Edited(points.Changes,
                at => Conversions.Within(at.U, surface.Points.CountU).Bind(_ => Conversions.Within(at.V, surface.Points.CountV)).Map(_ => surface.Points.GetControlPoint(at.U, at.V)),
                at => Conversions.Present(surface.Points.UVNDirectionsAt(at.U, at.V, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                () => surface.IsRational || surface.MakeRational(),
                (at, point) => surface.Points.SetControlPoint(at.U, at.V, point))),
            Reverse { Direction.Index: var direction } => Step.Of<Surface>(surface => surface.Reverse(direction, inPlace: true) is not null),
            Plain plain => plain.Steps(conditions),
            Periodic { Direction: var direction, Smoothed: var smoothed } =>
                Modified(surface => Surface.CreatePeriodicSurface(surface, direction.Index, smoothed)),
            Close { Direction: var direction } => Converted(nurbs => Calls.Accepted(() => nurbs.MakeClosed(direction.Index, conditions.Tolerances.Absolute))),
            Seam { Direction: var direction, At: var at } => Converted(nurbs => Calls.Accepted(() => nurbs.ChangeClosedSurfaceSeam(direction.Index, at))),
            Collapse { Side: var side, To: var to } => Converted(nurbs => Calls.Accepted(() => nurbs.CollapseSide(side, Conversions.Unset(to)))),
            Knots { Direction: var direction, Change: var change } => Converted(nurbs => change.Applied(nurbs, direction)),
            MatchSide { Side: var side, Target: var target, EndDistance: var end, InteriorDistance: var interior, Levels: var levels } => Step.Then<Surface>(surface =>
                Calls.OnGeometry([target], surface.Nurbs
                    .Bind(nurbs => Calls.Of<Surface>(() => nurbs.MatchToCurve(side, target, end.IfNone(0d), interior.IfNone(0d), conditions.Tolerances.Absolute, levels)))
                    .Bracket())),
        };

    private static Step<Surface> Converted(Func<NurbsSurface, IO<Unit>> change) => Step.Then<Surface>(surface => surface.Nurbs.Bind(nurbs => change(nurbs).Map(Surface (_) => nurbs)).BracketFail());
}

public sealed record DividedSurface(params Seq<Surface> Values) : Shapes<Surface>(Values) {
    public int Sections { get; init; }

    public Seq<Surface> Upper { get; init; }
    public Seq<Curve> Edges { get; init; }
    public Option<Curve> OnSurface { get; init; }
    public Option<Curve> Cut { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Upper, .. Edges, .. OnSurface.ToSeq(), .. Cut.ToSeq()];
}

public closed record SurfaceDivision : IOperation<Surface, DividedSurface> {
    public sealed record At(SurfaceDirection Direction, double Parameter) : SurfaceDivision;

    public sealed record Refit(Curve Cutter) : SurfaceDivision {
        public Vector3d Projection { get; init; }

        public Seq<double> Knots { get; init; }

        [Range(0, int.MaxValue)] public int AddedKnots { get; init; }

        public bool PerSpan { get; init; }

        public RefitTrimSectionMode Sections { get; init; } = RefitTrimSectionMode.NoSections;

        public int CrossSpans { get; init; }

        public bool MeetCurve { get; init; }

        public Option<Point3d> Kept { get; init; }

        public bool OutputSurface { get; init; } = true;

        public bool OutputCurve { get; init; } = true;
    }

    public IO<DividedSurface> Run(Conditions conditions, Surface surface)
        => this switch {
            At { Direction.Index: var direction, Parameter: var parameter } => Calls.OnGeometry([surface],
                from at in IO.lift(() => Conversions.Within(surface.Domain(direction), parameter))
                from pieces in Calls.Many(() => surface.Split(direction, at))
                select new DividedSurface(pieces.Take(1)) { Upper = pieces.Skip(1) }),
            Refit { OutputSurface: false, OutputCurve: false } refit => IO.fail<DividedSurface>(Fault.Of(RhinoReason.OutOfRange, refit)),
            Refit { Knots.IsEmpty: false, AddedKnots: > 0 } refit => IO.fail<DividedSurface>(Fault.Of(RhinoReason.Unsupported, (refit.Knots, refit.AddedKnots))),
            Refit refit => Calls.OnGeometry([surface, refit.Cutter], Divided(conditions.Tolerances.Absolute, surface, refit)),
        };

    private static IO<DividedSurface> Divided(double tolerance, Surface surface, Refit refit)
        => (from lists in Scopes.Captured(static () => (Lower: new List<Surface>(), Upper: new List<Surface>(), Edges: new List<Curve>()),
                static rows => [.. rows.Lower, .. rows.Upper, .. rows.Edges])
            from result in Scopes.Captured(() => {
                int sections = 0;
                double deviation = 0d;
                Curve? onSurface = null;
                Curve? cut = null;
                RefitTrimKnotMode mode = (refit.Knots.IsEmpty, refit.AddedKnots, refit.PerSpan) switch {
                    (false, _, _) => RefitTrimKnotMode.Custom,
                    (_, <= 0, _) => RefitTrimKnotMode.None,
                    (_, _, true) => RefitTrimKnotMode.UniformPerSpan,
                    _ => RefitTrimKnotMode.UniformEntireSurface,
                };
                bool accepted = surface.RefitSimplySplitSurface(
                    refit.Cutter, refit.Projection, tolerance, mode, refit.AddedKnots, refit.Knots, refit.Sections, refit.CrossSpans, refit.MeetCurve,
                    refit.Kept.IsSome, Conversions.Unset(refit.Kept), refit.OutputSurface, refit.OutputCurve,
                    ref sections, lists.Lower, lists.Upper, lists.Edges, ref deviation, ref onSurface, ref cut);
                return (Accepted: accepted, Sections: sections, Deviation: Conversions.Present(deviation), OnSurface: onSurface, Cut: cut);
            }, static answer => [answer.OnSurface, answer.Cut])
            from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, refit))
            from lower in Calls.Many(() => lists.Lower, minimum: 0)
            from upper in Calls.Many(() => lists.Upper, minimum: 0)
            from edges in Calls.Many(() => lists.Edges, minimum: 0)
            from onSurface in Calls.Maybe(() => result.OnSurface)
            from cut in Calls.Maybe(() => result.Cut)
            select new DividedSurface(lower) {
                Sections = result.Sections,
                Upper = upper,
                Edges = edges,
                OnSurface = onSurface,
                Cut = cut,
                Findings = result.Deviation.Map(static Finding (deviation) => new Finding.Deviation(deviation)).ToSeq(),
            }).BracketFail();
}

public readonly union FaceBendConstraint(
    (int Trim, Curve Target), (int Trim, Surface Target), (IsoStatus Side, Curve Target), (IsoStatus Side, Surface Target),
    (Point2d At, Point3d Target), (IsoStatus Side, Point3d Target), (IsoStatus Side, bool SeamFromEnds)) {
    internal Fin<(rhino_bend_constraint Row, Option<GeometryBase> Target)> Lowered(int index) {
        static (rhino_bend_constraint, Option<GeometryBase>) Match(rhino_bend_constraint_kind kind, int at, GeometryBase? target = null)
            => (new() { kind = kind, trim_or_side = at }, Optional(target));

        static Surface Own(Surface surface) => surface is BrepFace face ? face.UnderlyingSurface() : surface;

        return this switch {
            ValueTuple<int, Curve>(var trim, var curve) => Match(rhino_bend_constraint_kind.trim_curve, trim, curve),
            ValueTuple<int, Surface>(var trim, var surface) => Match(rhino_bend_constraint_kind.trim_surface, trim, Own(surface)),
            ValueTuple<IsoStatus, Curve>(var side, var curve) => Match(rhino_bend_constraint_kind.side_curve, (int)side, curve),
            ValueTuple<IsoStatus, Surface>(var side, var surface) => Match(rhino_bend_constraint_kind.side_surface, (int)side, Own(surface)),
            ValueTuple<Point2d, Point3d>(var at, var target) =>
                (new rhino_bend_constraint { kind = rhino_bend_constraint_kind.point, uv = new Vector2d(at.X, at.Y), point = target }, Option<GeometryBase>.None),
            ValueTuple<IsoStatus, Point3d>(var side, var target) =>
                (new rhino_bend_constraint { kind = rhino_bend_constraint_kind.singular_side, trim_or_side = (int)side, point = target }, Option<GeometryBase>.None),
            ValueTuple<IsoStatus, bool>(var side, var seam) => Match(seam ? rhino_bend_constraint_kind.seam : rhino_bend_constraint_kind.closed_side, (int)side),
            null => Fault.Of(RhinoReason.Missing, nameof(FaceBendConstraint), index),
        };
    }
}

public sealed record FaceBend(params Seq<FaceBendConstraint> Constraints) : ISingleOperation<BrepFace, NurbsSurface> {
    public Option<NodaTime.Duration> TimeLimit { get; init; }

    public unsafe IO<NurbsSurface> Run(Conditions conditions, BrepFace face)
        => from token in cancelToken
           from lowered in IO.lift(() => Calls.Each(Constraints, static (constraint, index) => constraint.Lowered(index)))
           from bent in Operations.Abandonable((Seq<GeometryBase>(face.Brep) + lowered.Choose(static row => row.Target)).Strict(), held => IO.lift(() => Native.Cancelable(cancellation =>
               Operations.Refusing(refused => Native.Geometry<NurbsSurface>(this, made => {
                   rhino_bend_constraint[] rows = [.. lowered.Map((row, index) => row.Target.IsNone ? row.Row : row.Row with {
                       geometry = (ON_Geometry*)Interop.NativeGeometryConstPointer(held[1 + lowered.Take(index).Count(static prior => prior.Target.IsSome)]),
                   })];
                   fixed (rhino_bend_constraint* first = rows) {
                       rhino_face_bend bend = new() {
                           constraints = first,
                           constraint_count = (nuint)rows.Length,
                           tolerance = conditions.Tolerances.Absolute,
                           seconds = TimeLimit.Map(static limit => limit.TotalSeconds).IfNone(0d),
                           cancellation = cancellation,
                           face = face.FaceIndex,
                       };
                       return ModelingNative.rhino_brep_face_bend((ON_Geometry*)Interop.NativeGeometryConstPointer(held[0]), &bend, (ON_Geometry**)made, refused);
                   }
               }, held)), token).BindFail(error => token.IsCancellationRequested ? Errors.Cancelled : error)))
           select bent;
}

public closed record SurfaceCombination : IOperation<(Surface First, Surface Second), Shapes<Surface>> {
    public static SurfaceCombination Compatible { get; } = new Plain(nameof(Compatible), static (one, other) => Shapes<Surface>.Accepted(
        () => (NurbsSurface.MakeCompatible(one, other, out NurbsSurface first, out NurbsSurface second), [first, second]), nameof(Compatible)));

    private sealed record Plain(string Name, Func<Surface, Surface, IO<Seq<Surface>>> Made) : SurfaceCombination {
        public override string ToString() => Name;
    }

    public sealed record Tween(int Count) : SurfaceCombination {
        public int Samples { get; init; } = 10;
    }

    public sealed record RollingBall([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceCombination {
        public (bool First, bool Second) Flips { get; init; }

        public Option<(SurfaceAddress First, SurfaceAddress Second)> Near { get; init; }
    }

    public IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
        => Calls.OnGeometry([subject.First, subject.Second], this switch {
            Tween tween when tween.Count <= 0 || tween.Samples <= 0 => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, tween)),
            Tween { Count: var count, Samples: var samples } => Calls.Many(() =>
                Surface.CreateTweenSurfacesWithSampling(subject.First, subject.Second, count, samples, conditions.Tolerances.Absolute)),
            Plain plain => plain.Made(subject.First, subject.Second),
            RollingBall { Radius: not (> 0d and < double.PositiveInfinity) } ball =>
                IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, ball.Radius)),
            RollingBall { Near.IsSome: true, Flips: not (false, false) } ball => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.Unsupported, ball)),
            RollingBall { Radius: var radius, Flips: var flips, Near: var near } => near.Match(
                Some: seeds => IO.lift(() => (subject.First.Parameter(seeds.First, 0), subject.Second.Parameter(seeds.Second, 1)).Apply(static (first, second) => (First: first, Second: second)).As())
                    .Bind(at => Calls.Many(() => Surface.CreateRollingBallFillet(subject.First, at.First, subject.Second, at.Second, radius, conditions.Tolerances.Absolute))),
                None: () => Calls.Many(() => Surface.CreateRollingBallFillet(subject.First, flips.First, subject.Second, flips.Second, radius, conditions.Tolerances.Absolute))),
        }).Map(static made => new Shapes<Surface>(made));
}
