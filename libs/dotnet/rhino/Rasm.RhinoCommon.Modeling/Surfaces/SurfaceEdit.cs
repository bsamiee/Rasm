using System.Collections.Generic;
using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What only a surface has. Every other change is a GeometryEdit")]
public closed record SurfaceEdit : GeometryEdit {
    public static SurfaceEdit Transpose { get; } = new Plain();

    private sealed record Plain : SurfaceEdit { public override string ToString() => nameof(Transpose); }

    [Description("Draws a surface again in one direction alone and keeps the other")]
    public sealed record RebuildAlong(SurfaceDirection Direction, int Points) : SurfaceEdit {
        public LoftType Type { get; init; } = LoftType.Normal;
        public Option<double> Accuracy { get; init; }
    }

    [Description("Draws a side together into one point")]
    public sealed record CollapseSide(IsoStatus Side) : SurfaceEdit {
        public Option<Point3d> To { get; init; }
    }

    public sealed record MatchSide(IsoStatus Side, Curve Target) : SurfaceEdit {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public int Levels { get; init; } = 1;
    }

    internal override bool SelfContained => this is not MatchSide;

    internal override Option<Step<Surface>> OnSurface(Conditions conditions)
        => this switch {
            Plain => Step.Of<Surface>(static surface => surface.Transpose(inPlace: true) is not null),
            RebuildAlong { Direction: var direction, Points: var points, Type: var type, Accuracy: var accuracy } =>
                Modified<Surface>(surface => surface.RebuildOneDirection(direction.Index, points, type, accuracy.IfNone(conditions.Tolerances.Absolute))),
            CollapseSide { Side: var side, To: var to } => OnNurbs(nurbs => Calls.Accepted(() => nurbs.CollapseSide(side, Conversions.Unset(to)))),
            MatchSide { Side: var side, Target: var target, EndDistance: var end, InteriorDistance: var interior, Levels: var levels } => Step.Then<Surface>(surface =>
                Calls.OnGeometry([target], surface.Nurbs
                    .Bind(nurbs => Calls.Of<Surface>(() => nurbs.MatchToCurve(side, target, end.IfNone(0d), interior.IfNone(0d), conditions.Tolerances.Absolute, levels)))
                    .Bracket())),
        };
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
               Native.Refusing(refused => Native.Geometry<NurbsSurface>(this, made => {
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

        public Option<(GeometryAddress First, GeometryAddress Second)> Near { get; init; }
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
