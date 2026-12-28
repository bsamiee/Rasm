using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Skia.Editing.Properties;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union SurfaceOffset(double, (double MinMin, double MinMax, double MaxMin, double MaxMax));

public closed record SurfaceEdit : GeometryEdit<Surface> {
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

    public sealed record Offset(SurfaceOffset Distance) : SurfaceEdit {
        public Seq<(Point2d At, double Distance)> Inner { get; init; }
    }

    public sealed record Smooth(Smoothing Smoothing) : SurfaceEdit;

    public sealed record SoftMove(Point2d At, Vector3d Delta, double UFalloff, double VFalloff) : SurfaceEdit {
        public bool FixEdges { get; init; }
    }

    public sealed record Straighten : SurfaceEdit;

    public sealed record Linearize : SurfaceEdit;

    public sealed record Reverse(SurfaceDirection Direction) : SurfaceEdit;

    public sealed record Transpose : SurfaceEdit;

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
            Rebuild rebuild => Step.Then<Surface>(surface => IO.lift(SurfaceFit.Degrees(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints, Rebuild.PointLimit))
                .Bind(_ => Calls.Of<Surface>(() => surface.Rebuild(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints)))),
            RebuildAlong { Direction: var direction, Points: var points, Type: var type, Accuracy: var accuracy } =>
                Modified(surface => surface.RebuildOneDirection(direction.Index, points, type, accuracy.IfNone(conditions.Tolerances.Absolute))),
            Fit { UDegree: < 2 or > KnotChange.MaximumDegree } or Fit { VDegree: < 2 or > KnotChange.MaximumDegree } =>
                Step.Then<Surface>(_ => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, this))),
            Fit { UDegree: var uDegree, VDegree: var vDegree, Accuracy: var accuracy } =>
                Modified(surface => surface.Fit(uDegree, vDegree, accuracy.IfNone(conditions.Tolerances.Absolute))),
            Offset { Distance: double distance, Inner.IsEmpty: true } => Modified(surface => surface.Offset(distance, conditions.Tolerances.Absolute)),
            Offset { Distance: double distance, Inner: var inner } => Raised(conditions.Tolerances.Absolute, (distance, distance, distance, distance), inner),
            Offset { Distance: ValueTuple<double, double, double, double> corners, Inner: var inner } => Raised(conditions.Tolerances.Absolute, corners, inner),
            Offset { Distance: null } => Step.Then<Surface>(static _ => IO.fail<Surface>(Fault.Of(RhinoReason.Missing, nameof(SurfaceOffset)))),
            Smooth { Smoothing: var smoothing } => smoothing.Surfaces,
            SoftMove { At: var at, Delta: var delta, UFalloff: var uFalloff, VFalloff: var vFalloff, FixEdges: var fixEdges } =>
                Modified(surface => Surface.CreateSoftEditSurface(surface, at, delta, uFalloff, vFalloff, conditions.Tolerances.Absolute, fixEdges)),
            Straighten => Fitted(conditions.Tolerances, rhino_fit_kind.straighten, IO.pure),
            Linearize => Fitted(conditions.Tolerances, rhino_fit_kind.linearize, static surface => surface.Nurbs),
            ControlPoints points => Converted(surface => ControlChange.Edited(points.Changes,
                at => Conversions.Within(at.U, surface.Points.CountU).Bind(_ => Conversions.Within(at.V, surface.Points.CountV)).Map(_ => surface.Points.GetControlPoint(at.U, at.V)),
                at => Conversions.Present(surface.Points.UVNDirectionsAt(at.U, at.V, out Vector3d u, out Vector3d v, out Vector3d n), (u, v, n)),
                () => surface.IsRational || surface.MakeRational(),
                (at, point) => surface.Points.SetControlPoint(at.U, at.V, point))),
            Reverse { Direction.Index: var direction } => Step.Of<Surface>(surface => surface.Reverse(direction, inPlace: true) is not null),
            Transpose => Step.Of<Surface>(static surface => surface.Transpose(inPlace: true) is not null),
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

    private Step<Surface> Raised(double tolerance, (double MinMin, double MinMax, double MaxMin, double MaxMax) corners, Seq<(Point2d At, double Distance)> inner)
        => Modified(surface => inner.IsEmpty
            ? surface.VariableOffset(corners.MinMin, corners.MinMax, corners.MaxMin, corners.MaxMax, tolerance)
            : surface.VariableOffset(corners.MinMin, corners.MinMax, corners.MaxMin, corners.MaxMax, inner.Map(static row => row.At), inner.Map(static row => row.Distance), tolerance));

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

    public closed record Fitting(Curve Cutter) : SurfaceDivision {
        public Vector3d Projection { get; init; }
        public Seq<double> Knots { get; init; }
        public bool MeetCurve { get; init; }
    }

    public sealed record Refit(Curve Cutter) : Fitting(Cutter) {
        public bool Sections { get; init; }
    }

    public sealed record RefitSimply(Curve Cutter) : Fitting(Cutter) {
        public RefitTrimKnotMode KnotMode { get; init; } = RefitTrimKnotMode.None;
        public int AddedKnots { get; init; }
        public RefitTrimSectionMode Sections { get; init; } = RefitTrimSectionMode.NoSections;
        public int CrossSpans { get; init; }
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
            Refit refit => Divided(surface, refit, (lower, upper, edges) => {
                Curve? onSurface = null;
                Curve? cut = null;
                int sections = surface.RefitSplit(
                    refit.Cutter, refit.Projection, conditions.Tolerances.Absolute, refit.Knots, refit.MeetCurve, refit.Sections,
                    lower, upper, edges, ref onSurface, ref cut);
                return (sections > 0, sections, None, onSurface, cut);
            }),
            RefitSimply { OutputSurface: false, OutputCurve: false } simply => IO.fail<DividedSurface>(Fault.Of(RhinoReason.OutOfRange, simply)),
            RefitSimply simply => Divided(surface, simply, (lower, upper, edges) => {
                int sections = 0;
                double deviation = 0d;
                Curve? onSurface = null;
                Curve? cut = null;
                bool accepted = surface.RefitSimplySplitSurface(
                    simply.Cutter, simply.Projection, conditions.Tolerances.Absolute, simply.KnotMode, simply.AddedKnots, simply.Knots, simply.Sections, simply.CrossSpans, simply.MeetCurve,
                    simply.Kept.IsSome, Conversions.Unset(simply.Kept), simply.OutputSurface, simply.OutputCurve,
                    ref sections, lower, upper, edges, ref deviation, ref onSurface, ref cut);
                return (accepted, sections, Conversions.Present(deviation), onSurface, cut);
            }),
        };

    private static IO<DividedSurface> Divided(
        Surface surface, Fitting fit,
        Func<List<Surface>, List<Surface>, List<Curve>, (bool Accepted, int Sections, Option<double> Deviation, Curve? OnSurface, Curve? Cut)> split)
        => Calls.OnGeometry([surface, fit.Cutter],
            (from lists in Scopes.Captured(static () => (Lower: new List<Surface>(), Upper: new List<Surface>(), Edges: new List<Curve>()),
                 static rows => [.. rows.Lower, .. rows.Upper, .. rows.Edges])
             from result in Scopes.Captured(() => split(lists.Lower, lists.Upper, lists.Edges), static answer => [answer.OnSurface, answer.Cut])
             from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, fit))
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
             }).BracketFail());
}
