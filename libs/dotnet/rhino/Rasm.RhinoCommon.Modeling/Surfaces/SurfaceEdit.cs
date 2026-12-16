using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RefitOutput { Both, Surfaces, Curves }

// --- [MODELS] --------------------------------------------------------------------------

public closed record SurfaceEdit : GeometryEdit<Surface> {

    // --- [CASES]

    public sealed record Extend(IsoStatus Side, double Length) : SurfaceEdit {
        public bool Smoothed { get; init; } = true;
    }

    public sealed record ExtendTo(SurfaceDirection Direction, Interval Domain) : SurfaceEdit;

    public sealed record TrimTo(Interval U, Interval V) : SurfaceEdit;

    public sealed record Reparameterize(SurfaceDirection Direction, Interval Domain) : SurfaceEdit;

    public sealed record Rebuild(int UPoints, int VPoints) : SurfaceEdit, IDomains<Rebuild> {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;

        public static Seq<DomainRule<Rebuild>> Domains { get; } = [
            DomainRule.Of(static (Rebuild held) => held.UPoints, static held => Scale.Count.Within(held.UDegree + 1d, 1000d)),
            DomainRule.Of(static (Rebuild held) => held.VPoints, static held => Scale.Count.Within(held.VDegree + 1d, 1000d)),
        ];
    }

    public sealed record RebuildAlong(SurfaceDirection Direction, int Points) : SurfaceEdit {
        public LoftType Type { get; init; } = LoftType.Normal;
        public Option<double> Accuracy { get; init; }
    }

    public sealed record Fit : SurfaceEdit {
        [Range(2, 11)] public int UDegree { get; init; } = 3;
        [Range(2, 11)] public int VDegree { get; init; } = 3;
        public Option<double> Accuracy { get; init; }
    }

    public sealed record Offset(double Distance) : SurfaceEdit;

    public sealed record OffsetVarying((double MinMin, double MinMax, double MaxMin, double MaxMax) Corners) : SurfaceEdit {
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

    public sealed record Collapse(IsoStatus Side, Point3d To) : SurfaceEdit;

    public sealed record Clamp(SurfaceDirection Direction, CurveEnd End) : SurfaceEdit;

    public sealed record Knots(SurfaceDirection Direction, KnotChange Change) : SurfaceEdit;

    public sealed record MatchSide(IsoStatus Side, Curve Target) : SurfaceEdit {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public int Levels { get; init; } = 1;
    }

    // --- [STEPS]

    public override Step<Surface> Stepped(Conditions conditions)
        => this switch {
            Extend { Side: var side, Length: var length, Smoothed: var smoothed } => Step.Then<Surface>(surface => Products.Of(() => surface.Extend(side, length, smoothed))),
            ExtendTo { Direction: var direction, Domain: var domain } => Step.Of<Surface>(surface => surface.Extend(direction.Index, domain)),
            TrimTo { U: var u, V: var v } => Step.Then<Surface>(surface => Products.Of(() => surface.Trim(u, v))),
            Reparameterize { Direction.Index: var axis, Domain: var domain } => Step.Write<Surface>(surface =>
                IO.lift(Fault.Unless(domain.IsIncreasing, RhinoReason.OutOfRange, domain))
                    .Bind(_ => Products.Accepted(() => surface.SetDomain(axis, domain) && surface.Domain(axis) == domain))),
            Rebuild rebuild => Step.Then<Surface>(surface =>
                from degrees in IO.lift(SurfaceFit.Degrees(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints))
                from counts in IO.lift(Fault.Unless(rebuild.UPoints <= 1000 && rebuild.VPoints <= 1000, RhinoReason.OutOfRange, (rebuild.UPoints, rebuild.VPoints)))
                from made in Products.Of<Surface>(() => surface.Rebuild(rebuild.UDegree, rebuild.VDegree, rebuild.UPoints, rebuild.VPoints))
                select made),
            RebuildAlong { Direction: var direction, Points: var points, Type: var type, Accuracy: var accuracy } => Step.Then<Surface>(surface =>
                Products.Of<Surface>(() => surface.RebuildOneDirection(direction.Index, points, type, accuracy.IfNone(conditions.Tolerances.Absolute)))),
            Fit fit when !Validator.TryValidateObject(fit, new(fit), validationResults: null, validateAllProperties: true)
                => Step.Then<Surface>(_ => IO.fail<Surface>(Fault.Of(RhinoReason.OutOfRange, fit))),
            Fit { UDegree: var uDegree, VDegree: var vDegree, Accuracy: var accuracy } =>
                Step.Then<Surface>(surface => Products.Of(() => surface.Fit(uDegree, vDegree, accuracy.IfNone(conditions.Tolerances.Absolute)))),
            Offset { Distance: var distance } => Step.Then<Surface>(surface => Products.Of(() => surface.Offset(distance, conditions.Tolerances.Absolute))),
            OffsetVarying { Corners: var corners, Inner: var inner } => Step.Then<Surface>(surface => Products.Of(() => inner.IsEmpty
                ? surface.VariableOffset(corners.MinMin, corners.MinMax, corners.MaxMin, corners.MaxMax, conditions.Tolerances.Absolute)
                : surface.VariableOffset(
                    corners.MinMin, corners.MinMax, corners.MaxMin, corners.MaxMax, inner.Map(static row => row.At), inner.Map(static row => row.Distance), conditions.Tolerances.Absolute))),
            Smooth { Smoothing: var smoothing } => smoothing.Surfaces,
            SoftMove { At: var at, Delta: var delta, UFalloff: var uFalloff, VFalloff: var vFalloff, FixEdges: var fixEdges } => Step.Then<Surface>(surface =>
                Products.Of(() => Surface.CreateSoftEditSurface(surface, at, delta, uFalloff, vFalloff, conditions.Tolerances.Absolute, fixEdges))),
            Straighten => Step.Then<Surface>(surface => IO.lift(() => Fitted(surface, rhino_fit_kind.straighten, conditions.Tolerances.Absolute)
                .Found.Map(straightened => straightened.IfNone(surface)))),
            Linearize => Step.Then<Surface>(surface => Products.Acquired(Products.Of(surface.ToNurbsSurface))
                .Bind(nurbs => IO.lift(() => Fitted(nurbs, rhino_fit_kind.linearize, conditions.Tolerances.Absolute))).Bracket()),
            Reverse { Direction.Index: var direction } => Step.Of<Surface>(surface => surface.Reverse(direction, inPlace: true) is not null),
            Transpose => Step.Of<Surface>(static surface => surface.Transpose(inPlace: true) is not null),
            Periodic { Direction: var direction, Smoothed: var smoothed } =>
                Step.Then<Surface>(surface => Products.Of(() => Surface.CreatePeriodicSurface(surface, direction.Index, smoothed))),
            Close { Direction: var direction } => Converted(nurbs => Products.Accepted(() => nurbs.MakeClosed(direction.Index, conditions.Tolerances.Absolute))),
            Seam { Direction: var direction, At: var at } => Converted(nurbs => Products.Accepted(() => nurbs.ChangeClosedSurfaceSeam(direction.Index, at))),
            Collapse { Side: var side, To: var to } => Converted(nurbs => Products.Accepted(() => nurbs.CollapseSide(side, to))),
            Clamp { Direction: var direction, End: var end } => Converted(nurbs => Products.Accepted(() => direction.Knots(nurbs).ClampEnd(end))),
            Knots { Direction: var direction, Change: var change } => Converted(nurbs => change switch {
                KnotChange.Degree { Value: var degree } => Products.Accepted(() => direction.IncreaseDegree(nurbs, degree)),
                KnotChange.Insert insert => IO.lift(() => direction.Knots(nurbs))
                    .Bind(knots => Products.Accepted(() => insert.At.ForAll(knot => knots.InsertKnot(knot, insert.Multiplicity)))),
                KnotChange.Remove { Span: var span } =>
                    from knots in IO.lift(() => direction.Knots(nurbs))
                    let inside = toSeq(Enumerable.Range(0, knots.Count)).Filter(index => span.IncludesParameter(knots[index])).Strict()
                    from found in IO.lift(Fault.Unless(!inside.IsEmpty, RhinoReason.OutOfRange, span))
                    from removed in Products.Accepted(() => knots.RemoveKnots(inside[0], inside[^1] + 1))
                    select removed,
                KnotChange.Uniform => Products.Accepted(() => nurbs.MakeUniform(direction.Index)),
                KnotChange.Clamp { End: var end } => Products.Accepted(() => direction.Knots(nurbs).ClampEnd(end)),
                KnotChange.RemoveNearest { Parameter: var at } => IO.lift(() => nurbs.Domain(direction.Across.Index).Mid)
                    .Bind(across => Products.Accepted(() => direction.Knots(nurbs).RemoveKnotsAt(direction.Map(u: at, v: across), direction.Map(u: across, v: at)))),
                KnotChange.Multiple { Minimum: var minimum, Maximum: var maximum, Tolerance: var tolerance } =>
                    Products.Accepted(() => direction.Knots(nurbs).RemoveMultipleKnots(minimum, maximum, tolerance) > 0),
                KnotChange.Spaced { Step: var step, Periodic: var periodic } => IO.lift(() => direction.Knots(nurbs))
                    .Bind(knots => Products.Accepted(() => periodic ? knots.CreatePeriodicKnots(step) : knots.CreateUniformKnots(step))),
                KnotChange.Rational { Value: true } => Products.Accepted(nurbs.MakeRational),
                KnotChange.Rational => Products.Accepted(nurbs.MakeNonRational),
                KnotChange.Bezier or KnotChange.Like => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (change, nameof(NurbsSurface)))),
            }),
            MatchSide { Side: var side, Target: var target, EndDistance: var end, InteriorDistance: var interior, Levels: var levels } => Step.Then<Surface>(surface =>
                Products.Acquired(Products.Of(surface.ToNurbsSurface))
                    .Bind(nurbs => Products.Of<Surface>(() => nurbs.MatchToCurve(side, target, end.IfNone(0d), interior.IfNone(0d), conditions.Tolerances.Absolute, levels)))
                    .Bracket()),
        };

    // --- [NURBS]

    private static unsafe Fin<Surface> Fitted(Surface surface, rhino_fit_kind kind, double tolerance)
        => Native.Geometry<Surface>(kind, made => ModelingNative.rhino_fit_create((void*)Interop.NativeGeometryConstPointer(surface), kind, tolerance, (void**)made), surface);

    private static Step<Surface> Converted(Func<NurbsSurface, IO<Unit>> change)
        => Step.Then<Surface>(surface =>
            Products.Acquired(Products.Of(surface.ToNurbsSurface)).Bind(nurbs => change(nurbs).Map(Surface (_) => nurbs)).BracketFail());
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

    // --- [CASES]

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
        public RefitOutput Output { get; init; } = RefitOutput.Both;
    }

    // --- [RUN]

    public IO<DividedSurface> Run(Conditions conditions, Surface surface)
        => this switch {
            At { Direction.Index: var direction, Parameter: var parameter } => Products.OnGeometry([surface],
                from at in IO.lift(() => Conversions.Within(surface.Domain(direction), parameter))
                from pieces in Products.Many(() => surface.Split(direction, at))
                select new DividedSurface(pieces.Take(1)) { Upper = pieces.Skip(1) }),
            Fitting fit => Products.OnGeometry([surface, fit.Cutter], (from lists in IO.lift(static () => (Lower: new List<Surface>(), Upper: new List<Surface>(), Edges: new List<Curve>()))
                from released in Products.Released(() => {
                    lists.Lower.ForEach(static piece => piece?.Dispose());
                    lists.Upper.ForEach(static piece => piece?.Dispose());
                    lists.Edges.ForEach(static edge => edge?.Dispose());
                })
                from result in IO.lift(() => {
                    int sections = 0;
                    double deviation = 0d;
                    Curve? onSurface = null;
                    Curve? cut = null;
                    bool accepted = fit switch {
                        Refit refit => (sections = surface.RefitSplit(
                            fit.Cutter, fit.Projection, conditions.Tolerances.Absolute, fit.Knots, fit.MeetCurve, refit.Sections,
                            lists.Lower, lists.Upper, lists.Edges, ref onSurface, ref cut)) > 0,
                        RefitSimply simply => surface.RefitSimplySplitSurface(
                            fit.Cutter, fit.Projection, conditions.Tolerances.Absolute, simply.KnotMode, simply.AddedKnots, fit.Knots, simply.Sections, simply.CrossSpans, fit.MeetCurve,
                            simply.Kept.IsSome, Conversions.Unset(simply.Kept), simply.Output is not RefitOutput.Curves, simply.Output is not RefitOutput.Surfaces,
                            ref sections, lists.Lower, lists.Upper, lists.Edges, ref deviation, ref onSurface, ref cut),
                    };
                    return (Accepted: accepted, Sections: sections, Deviation: deviation, OnSurface: onSurface, Cut: cut);
                })
                from curves in Products.Released(() => {
                    result.OnSurface?.Dispose();
                    result.Cut?.Dispose();
                })
                from accepted in IO.lift(Fault.Unless(result.Accepted, RhinoReason.Declined, fit))
                from lower in Products.Many(() => lists.Lower, minimum: 0)
                from upper in Products.Many(() => lists.Upper, minimum: 0)
                from edges in Products.Many(() => lists.Edges, minimum: 0)
                from onSurface in Products.Maybe(() => result.OnSurface)
                from cut in Products.Maybe(() => result.Cut)
                select new DividedSurface(lower) {
                    Sections = result.Sections,
                    Upper = upper,
                    Edges = edges,
                    OnSurface = onSurface,
                    Cut = cut,
                    Findings = Conversions.Present<Finding>(fit is RefitSimply, new Finding.Deviation(result.Deviation)).ToSeq(),
                }).BracketFail()),
        };
}
