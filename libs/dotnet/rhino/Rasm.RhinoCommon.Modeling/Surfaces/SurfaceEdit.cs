using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using System.Runtime.CompilerServices;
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

public closed record SurfaceEdit : GeometryEdit<Surface> {
    private static Step<Surface> Converted(Func<NurbsSurface, IO<Unit>> change, [CallerMemberName] string member = "", [CallerLineNumber] int line = 0)
        => Documents.Editing.Step.Then<Surface>(surface => Products.Acquired(Products.Of(surface.ToNurbsSurface)).Bind(nurbs => change(nurbs).Map(Surface (_) => nurbs)).BracketFail(), member, line);

    public sealed record Extend(IsoStatus Side, double Length) : SurfaceEdit {
        public new bool Smooth { get; init; } = true;

        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => surface.Extend(Side, Length, Smooth)));
    }

    public sealed record ExtendTo(SurfaceDirection Direction, Interval Domain) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Of<Surface>(surface => surface.Extend(Direction.Index, Domain));
    }

    public sealed record TrimTo(Interval U, Interval V) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => surface.Trim(U, V)));
    }

    public sealed record Rebuild(int UPoints, int VPoints) : SurfaceEdit, IDomains<Rebuild> {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;

        public static Seq<DomainRule<Rebuild>> Domains { get; } = [
            DomainRule.Of((Rebuild held) => held.UPoints, static held => Scale.Count.Above(held.UDegree + 1d)),
            DomainRule.Of((Rebuild held) => held.VPoints, static held => Scale.Count.Above(held.VDegree + 1d)),
        ];

        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of<Surface>(() => surface.Rebuild(UDegree, VDegree, UPoints, VPoints)));
    }

    public sealed record RebuildAlong(SurfaceDirection Direction, int Points) : SurfaceEdit {
        public LoftType Type { get; init; } = LoftType.Normal;
        public Option<double> Accuracy { get; init; }

        public override Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Of<Surface>(() => surface.RebuildOneDirection(Direction.Index, Points, Type, Accuracy.IfNone(conditions.Tolerances.Absolute))));
    }

    public sealed record Fit : SurfaceEdit {
        [Range(1, 11)] public int UDegree { get; init; } = 3;
        [Range(1, 11)] public int VDegree { get; init; } = 3;
        public Option<double> Accuracy { get; init; }

        public override Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => surface.Fit(UDegree, VDegree, Accuracy.IfNone(conditions.Tolerances.Absolute))));
    }

    public sealed record Offset(double Distance) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => surface.Offset(Distance, conditions.Tolerances.Absolute)));
    }

    public sealed record OffsetVarying((double MinMin, double MinMax, double MaxMin, double MaxMax) Corners) : SurfaceEdit {
        public Seq<(Point2d At, double Distance)> Inner { get; init; }

        public override Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => Inner.IsEmpty
                ? surface.VariableOffset(Corners.MinMin, Corners.MinMax, Corners.MaxMin, Corners.MaxMax, conditions.Tolerances.Absolute)
                : surface.VariableOffset(
                    Corners.MinMin, Corners.MinMax, Corners.MaxMin, Corners.MaxMax, Inner.Map(static inner => inner.At), Inner.Map(static inner => inner.Distance), conditions.Tolerances.Absolute)));
    }

    public sealed record Smooth(Smoothing Smoothing) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Smoothing.Surfaces;
    }

    public sealed record SoftMove(Point2d At, Vector3d Delta, double UFalloff, double VFalloff) : SurfaceEdit {
        public bool FixEdges { get; init; }

        public override Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => Surface.CreateSoftEditSurface(surface, At, Delta, UFalloff, VFalloff, conditions.Tolerances.Absolute, FixEdges)));
    }

    public sealed record Straighten : SurfaceEdit {
        public override unsafe Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => IO.lift(() => Native.Geometry<Surface>(
                    nameof(Straighten),
                    made => ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(surface), rasm_rhino_fit_kind.straighten, conditions.Tolerances.Absolute, (void**)made),
                    surface)
                .Found
                .Map(straightened => straightened.IfNone(surface))));
    }

    public sealed record Linearize : SurfaceEdit {
        public override unsafe Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Acquired(Products.Of(surface.ToNurbsSurface))
                .Bind(nurbs => IO.lift(() => Native.Geometry<Surface>(
                    nameof(Linearize),
                    made => ModelingNative.rasm_rhino_fit_create((void*)Interop.NativeGeometryConstPointer(nurbs), rasm_rhino_fit_kind.linearize, conditions.Tolerances.Absolute, (void**)made),
                    nurbs)))
                .Bracket());
    }

    public sealed record Reverse(SurfaceDirection Direction) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => surface.Reverse(Direction.Index)));
    }

    public sealed record Transpose : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(static surface => Products.Of(() => surface.Transpose()));
    }

    public sealed record Periodic(SurfaceDirection Direction) : SurfaceEdit {
        public new bool Smooth { get; init; } = true;

        public override Step<Surface> Step(Conditions conditions) => Documents.Editing.Step.Then<Surface>(surface => Products.Of(() => Surface.CreatePeriodicSurface(surface, Direction.Index, Smooth)));
    }

    public sealed record Close(SurfaceDirection Direction) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Converted(nurbs => Products.Accepted(() => nurbs.MakeClosed(Direction.Index, conditions.Tolerances.Absolute)));
    }

    public sealed record Seam(SurfaceDirection Direction, double At) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Converted(nurbs => Products.Accepted(() => nurbs.ChangeClosedSurfaceSeam(Direction.Index, At)));
    }

    public sealed record Collapse(IsoStatus Side, Point3d To) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions) => Converted(nurbs => Products.Accepted(() => nurbs.CollapseSide(Side, To)));
    }

    public sealed record Knots(SurfaceDirection Direction, KnotChange Change) : SurfaceEdit {
        public override Step<Surface> Step(Conditions conditions)
            => Converted(nurbs => Change switch {
                KnotChange.Degree { Value: var degree } => Products.Accepted(() => Direction.IncreaseDegree(nurbs, degree)),
                KnotChange.Insert { At: var at, Multiplicity: var multiplicity } => Products.Accepted(() => at.ForAll(knot => Direction.Knots(nurbs).InsertKnot(knot, multiplicity))),
                KnotChange.Remove { Span: var span } => IO.lift(() => Direction.Knots(nurbs)).Bind(knots =>
                    toSeq(Enumerable.Range(0, knots.Count)).Filter(index => span.IncludesParameter(knots[index])) switch {
                        [] => IO.fail<Unit>(Fault.Of(RhinoReason.OutOfRange, (nameof(KnotChange.Remove), span))),
                        [var first, ..] and [.., var last] => Products.Accepted(() => knots.RemoveKnots(first, last + 1)),
                    }),
                KnotChange.Uniform => Products.Accepted(() => nurbs.MakeUniform(Direction.Index)),
                KnotChange.Rational { Value: var rational } => Products.Accepted(() => rational ? nurbs.MakeRational() : nurbs.MakeNonRational()),
                KnotChange.Bezier or KnotChange.Like => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (Change, nameof(NurbsSurface)))),
            });
    }

    public sealed record MatchSide(IsoStatus Side, Curve Target) : SurfaceEdit {
        public Option<double> EndDistance { get; init; }
        public Option<double> InteriorDistance { get; init; }
        public int Levels { get; init; } = 1;

        public override Step<Surface> Step(Conditions conditions)
            => Documents.Editing.Step.Then<Surface>(surface => Products.Acquired(Products.Of(surface.ToNurbsSurface))
                .Bind(nurbs => Products.Of<Surface>(() => nurbs.MatchToCurve(Side, Target, EndDistance.IfNone(0d), InteriorDistance.IfNone(0d), conditions.Tolerances.Absolute, Levels)))
                .Bracket());
    }
}

public sealed record DividedSurface(params Seq<Surface> Values) : Shapes<Surface>(Values) {
    public Seq<Surface> Upper { get; init; }
    public Seq<Curve> Edges { get; init; }
    public Option<Curve> OnSurface { get; init; }
    public Option<Curve> Cut { get; init; }

    public override Seq<GeometryBase> Geometry => [.. Values, .. Upper, .. Edges, .. OnSurface.ToSeq(), .. Cut.ToSeq()];
}

public closed record SurfaceDivision : IOperation<Surface, DividedSurface> {
    public abstract IO<DividedSurface> Run(Conditions conditions, Surface surface);

    public sealed record At(SurfaceDirection Direction, double Parameter) : SurfaceDivision {
        public override IO<DividedSurface> Run(Conditions conditions, Surface surface)
            => Products.Many(() => surface.Split(Direction.Index, Parameter)).Map(static pieces => new DividedSurface(pieces.Take(1)) { Upper = pieces.Skip(1) });
    }

    public sealed record Refit(Curve Cutter) : SurfaceDivision {
        public Vector3d Projection { get; init; }
        public Seq<double> Knots { get; init; }
        public bool MeetCurve { get; init; }
        public bool Sections { get; init; }

        public override IO<DividedSurface> Run(Conditions conditions, Surface surface)
            => IO.lift(() => {
                List<Surface> lower = [];
                List<Surface> upper = [];
                List<Curve> edges = [];
                Curve? onSurface = null;
                Curve? cut = null;
                int sections = surface.RefitSplit(Cutter, Projection, conditions.Tolerances.Absolute, Knots, MeetCurve, Sections, lower, upper, edges, ref onSurface, ref cut);
                return (Sections: sections, Divided: new DividedSurface(toSeq(lower)) { Upper = toSeq(upper), Edges = toSeq(edges), OnSurface = Optional(onSurface), Cut = Optional(cut) });
            })
                .Bind(static made => made.Sections switch {
                    > 0 => IO.pure(made.Divided),
                    var sections => IO.lift(made.Divided.Dispose).Bind(_ => IO.fail<DividedSurface>(Fault.Of(RhinoReason.Declined, (nameof(Surface.RefitSplit), sections)))),
                });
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

        public override IO<DividedSurface> Run(Conditions conditions, Surface surface)
            => IO.lift(() => {
                List<Surface> lower = [];
                List<Surface> upper = [];
                List<Curve> edges = [];
                int sections = 0;
                double deviation = 0d;
                Curve? onSurface = null;
                Curve? cut = null;
                bool accepted = surface.RefitSimplySplitSurface(
                    Cutter, Projection, conditions.Tolerances.Absolute, KnotMode, AddedKnots, Knots, Sections, CrossSpans, MeetCurve, Kept.IsSome, Conversions.Unset(Kept),
                    !CurvesAlone, outputCurve: true, ref sections, lower, upper, edges, ref deviation, ref onSurface, ref cut);
                return (Accepted: accepted, Divided: new DividedSurface(toSeq(lower)) {
                    Upper = toSeq(upper), Edges = toSeq(edges), OnSurface = Optional(onSurface), Cut = Optional(cut), Findings = [new Finding.Deviation(deviation)],
                });
            })
                .Bind(static made => made.Accepted
                    ? IO.pure(made.Divided)
                    : IO.lift(made.Divided.Dispose).Bind(_ => IO.fail<DividedSurface>(Fault.Of(RhinoReason.Declined, nameof(Surface.RefitSimplySplitSurface)))));
    }
}
