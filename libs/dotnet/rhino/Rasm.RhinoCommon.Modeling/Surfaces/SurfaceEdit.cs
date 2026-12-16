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

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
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
            DomainRule.Of(static (Rebuild held) => held.UPoints, static held => Scale.Count.Above(held.UDegree + 1d)),
            DomainRule.Of(static (Rebuild held) => held.VPoints, static held => Scale.Count.Above(held.VDegree + 1d)),
        ];
    }

    public sealed record RebuildAlong(SurfaceDirection Direction, int Points) : SurfaceEdit {
        public LoftType Type { get; init; } = LoftType.Normal;
        public Option<double> Accuracy { get; init; }
    }

    public sealed record Fit : SurfaceEdit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;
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

    public sealed record Knots(SurfaceDirection Direction, KnotChange Change) : SurfaceEdit;

    public sealed record MatchSide(IsoStatus Side, Curve Target) : SurfaceEdit {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public int Levels { get; init; } = 1;
    }

    // --- [STEPS]

    public override unsafe Step<Surface> Stepped(Conditions conditions)
        => this switch {
            Extend { Side: var side, Length: var length, Smoothed: var smoothed } => Step.Then<Surface>(surface => Products.Of(() => surface.Extend(side, length, smoothed))),
            ExtendTo { Direction: var direction, Domain: var domain } => Step.Of<Surface>(surface => surface.Extend(direction.Index, domain)),
            TrimTo { U: var u, V: var v } => Step.Then<Surface>(surface => Products.Of(() => surface.Trim(u, v))),
            Reparameterize { Direction: var direction, Domain: var domain } => Step.Of<Surface>(surface => surface.SetDomain(direction.Index, domain)),
            Rebuild { UPoints: var uPoints, VPoints: var vPoints, UDegree: var uDegree, VDegree: var vDegree } =>
                Step.Then<Surface>(surface => Products.Of<Surface>(() => surface.Rebuild(uDegree, vDegree, uPoints, vPoints))),
            RebuildAlong { Direction: var direction, Points: var points, Type: var type, Accuracy: var accuracy } => Step.Then<Surface>(surface =>
                Products.Of<Surface>(() => surface.RebuildOneDirection(direction.Index, points, type, accuracy.IfNone(conditions.Tolerances.Absolute)))),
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
            Straighten => Step.Then<Surface>(surface => IO.lift(() => Native.Geometry<Surface>(
                    this,
                    made => ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(surface), rasm_rhino_fit_kind.straighten, conditions.Tolerances.Absolute, (void**)made),
                    surface)
                .Found
                .Map(straightened => straightened.IfNone(surface)))),
            Linearize => Step.Then<Surface>(surface => Products.Acquired(Products.Of(surface.ToNurbsSurface))
                .Bind(nurbs => IO.lift(() => Native.Geometry<Surface>(
                    this,
                    made => ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(nurbs), rasm_rhino_fit_kind.linearize, conditions.Tolerances.Absolute, (void**)made),
                    nurbs)))
                .Bracket()),
            Reverse { Direction: var direction } => Step.Then<Surface>(surface => Products.Of(() => surface.Reverse(direction.Index))),
            Transpose => Step.Then<Surface>(static surface => Products.Of(() => surface.Transpose())),
            Periodic { Direction: var direction, Smoothed: var smoothed } =>
                Step.Then<Surface>(surface => Products.Of(() => Surface.CreatePeriodicSurface(surface, direction.Index, smoothed))),
            Close { Direction: var direction } => Converted(nurbs => Products.Accepted(() => nurbs.MakeClosed(direction.Index, conditions.Tolerances.Absolute))),
            Seam { Direction: var direction, At: var at } => Converted(nurbs => Products.Accepted(() => nurbs.ChangeClosedSurfaceSeam(direction.Index, at))),
            Collapse { Side: var side, To: var to } => Converted(nurbs => Products.Accepted(() => nurbs.CollapseSide(side, to))),
            Knots { Direction: var direction, Change: var change } => Converted(nurbs => change switch {
                KnotChange.Degree { Value: var degree } => Products.Accepted(() => direction.IncreaseDegree(nurbs, degree)),
                KnotChange.Insert { At: var at, Multiplicity: var multiplicity } => Products.Accepted(() => at.ForAll(knot => direction.Knots(nurbs).InsertKnot(knot, multiplicity))),
                KnotChange.Remove { Span: var span } =>
                    from knots in IO.lift(() => direction.Knots(nurbs))
                    let found = toSeq(Enumerable.Range(0, knots.Count)).Filter(index => span.IncludesParameter(knots[index])).Strict()
                    from ends in IO.lift((found.Head, found.Last).Apply(static (first, last) => (First: first, Last: last)).As()
                        .ToFin(Fault.Of(RhinoReason.OutOfRange, (nameof(KnotChange.Remove), span))))
                    from removed in Products.Accepted(() => knots.RemoveKnots(ends.First, ends.Last + 1))
                    select removed,
                KnotChange.Uniform => Products.Accepted(() => nurbs.MakeUniform(direction.Index)),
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

    private static Step<Surface> Converted(Func<NurbsSurface, IO<Unit>> change)
        => Step.Then<Surface>(surface =>
            Products.Acquired(Products.Of(surface.ToNurbsSurface)).Bind(nurbs => change(nurbs).Map(Surface (_) => nurbs)).BracketFail());
}

public sealed record DividedSurface(params Seq<Surface> Values) : Shapes<Surface>(Values) {
    public Seq<Surface> Upper { get; init; }
    public Seq<Curve> Edges { get; init; }
    public Option<Curve> OnSurface { get; init; }
    public Option<Curve> Cut { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Upper, .. Edges, .. OnSurface.ToSeq(), .. Cut.ToSeq()];
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SurfaceDivision : IOperation<Surface, DividedSurface> {

    // --- [CASES]

    public sealed record At(SurfaceDirection Direction, double Parameter) : SurfaceDivision;

    public sealed record Refit(Curve Cutter) : SurfaceDivision {
        public Vector3d Projection { get; init; }
        public Seq<double> Knots { get; init; }
        public bool MeetCurve { get; init; }
        public bool Sections { get; init; }
    }

    public sealed record RefitSimply(Curve Cutter) : SurfaceDivision {
        public Vector3d Projection { get; init; }
        public Seq<double> Knots { get; init; }
        public bool MeetCurve { get; init; }
        public RefitTrimKnotMode KnotMode { get; init; } = RefitTrimKnotMode.None;
        public int AddedKnots { get; init; }
        public RefitTrimSectionMode Sections { get; init; } = RefitTrimSectionMode.NoSections;
        public int CrossSpans { get; init; }
        public Option<Point3d> Kept { get; init; }
        public bool CurvesAlone { get; init; }
    }

    // --- [RUN]

    public IO<DividedSurface> Run(Conditions conditions, Surface surface)
        => this switch {
            At { Direction: var direction, Parameter: var parameter } =>
                Products.Many(() => surface.Split(direction.Index, parameter)).Map(static pieces => new DividedSurface(pieces.Take(1)) { Upper = pieces.Skip(1) }),
            Refit { Cutter: var cutter, Projection: var projection, Knots: var knots, MeetCurve: var meet, Sections: var sections } => Split((lower, upper, edges) => {
                Curve? onSurface = null;
                Curve? cut = null;
                int made = surface.RefitSplit(cutter, projection, conditions.Tolerances.Absolute, knots, meet, sections, lower, upper, edges, ref onSurface, ref cut);
                return (Accepted: made > 0, OnSurface: onSurface, Cut: cut, Findings: Seq<Finding>());
            }),
            RefitSimply simply => Split((lower, upper, edges) => {
                int sections = 0;
                double deviation = 0d;
                Curve? onSurface = null;
                Curve? cut = null;
                bool accepted = surface.RefitSimplySplitSurface(
                    simply.Cutter, simply.Projection, conditions.Tolerances.Absolute, simply.KnotMode, simply.AddedKnots, simply.Knots, simply.Sections, simply.CrossSpans, simply.MeetCurve,
                    simply.Kept.IsSome, Conversions.Unset(simply.Kept), !simply.CurvesAlone, outputCurve: true, ref sections, lower, upper, edges, ref deviation, ref onSurface, ref cut);
                return (Accepted: accepted, OnSurface: onSurface, Cut: cut, Findings: Seq<Finding>(new Finding.Deviation(deviation)));
            }),
        };

    // --- [SPLITS]

    private IO<DividedSurface> Split(Func<List<Surface>, List<Surface>, List<Curve>, (bool Accepted, Curve? OnSurface, Curve? Cut, Seq<Finding> Findings)> split)
        => from lists in IO.lift(static () => (Lower: new List<Surface>(), Upper: new List<Surface>(), Edges: new List<Curve>()))
           from made in IO.lift(() => split(lists.Lower, lists.Upper, lists.Edges))
           let divided = new DividedSurface(toSeq(lists.Lower)) {
               Upper = toSeq(lists.Upper),
               Edges = toSeq(lists.Edges),
               OnSurface = Optional(made.OnSurface),
               Cut = Optional(made.Cut),
               Findings = made.Findings,
           }
           from kept in iff(made.Accepted, IO.pure(divided), IO.lift(divided.Dispose).Bind(_ => IO.fail<DividedSurface>(Fault.Of(RhinoReason.Declined, this)))).As()
           select kept;
}
