using System.Collections.Generic;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Loft : IOperation<Seq<SurfaceSection>, Shapes<Brep>> {
    public sealed record Sections : Loft {
        public LoftType Type { get; init; } = LoftType.Normal;
        public (LoftType Start, LoftType End) Ends { get; init; } = (LoftType.Normal, LoftType.Normal);
        public (EdgeTangentMode Start, EdgeTangentMode End) Tangents { get; init; } = (EdgeTangentMode.Automatic, EdgeTangentMode.Automatic);
        public bool Closed { get; init; }
        public Option<CurveRebuild> Fit { get; init; }
        public bool Solid { get; init; }
        public bool SplitsAtTangents { get; init; } = true;
        public Option<int> Divisions { get; init; }
        public bool Creases { get; init; }
        public bool Corners { get; init; }
    }

    public sealed record Ruled : Loft;

    public sealed record Developable : Loft {
        public Option<int> Density { get; init; }
        public Seq<Point2d> Rulings { get; init; }
        public bool Untwisted { get; init; }
    }

    private static readonly HashMap<LoftType, rhino_loft_kind> s_kinds = HashMap(
        (LoftType.Normal, rhino_loft_kind.normal),
        (LoftType.Loose, rhino_loft_kind.loose),
        (LoftType.Tight, rhino_loft_kind.tight),
        (LoftType.Straight, rhino_loft_kind.straight),
        (LoftType.Uniform, rhino_loft_kind.uniform));

    private static readonly HashMap<LoftType, rhino_loft_condition> s_conditions = HashMap(
        (LoftType.Normal, rhino_loft_condition.natural),
        (LoftType.Loose, rhino_loft_condition.loose),
        (LoftType.Tight, rhino_loft_condition.tight),
        (LoftType.Straight, rhino_loft_condition.straight));

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<SurfaceSection> sections) => Run<Brep>(conditions, sections);

    public IO<Shapes<T>> Run<T>(Conditions conditions, Seq<SurfaceSection> sections) where T : GeometryBase {
        return Calls.OnGeometry(sections.Bind(static section => section.Held), SectionOrder.Made<T>(Breps, Subdivision).Bracket());

        IO<SubD> Subdivision()
            => this switch {
                Sections loft when loft == new Sections { Divisions = loft.Divisions, Closed = loft.Closed, Corners = loft.Corners, Creases = loft.Creases } =>
                    from valid in IO.lift(Fault.Unless(loft.Divisions.ForAll(static value => value > 0), RhinoReason.OutOfRange, loft.Divisions))
                    from profiles in SectionOrder.Profiles(sections)
                    from made in Calls.Of(() => SubD.CreateFromLoft(profiles, loft.Closed, loft.Corners, loft.Creases, loft.Divisions.IfNone(1)))
                    select made,
                _ => IO.fail<SubD>(Fault.Of(RhinoReason.Unsupported, this)),
            };

        IO<Shapes<Brep>> Breps()
            => this is Sections { Divisions.IsSome: true } or Sections { Creases: true } or Sections { Corners: true }
                ? IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Unsupported, this))
                : from order in IO.lift(() => SectionOrder.Of(sections))
                  from curves in this is Sections ? IO.pure(Seq<Curve>()) : order.Plain
                  from made in (this, curves, order.Start | order.End) switch {
                      (Sections loft, _, _) => Lofted(conditions, loft, order),
                      (Ruled, [var first, var second], { IsNone: true }) => Sweep.Faced(() => NurbsSurface.CreateRuledSurface(first, second)),
                      (Ruled, [var only], { IsSome: true } apex) when sections.Count is 2 => Sweep.Faced(() => Surface.CreateExtrusionToPoint(only, Conversions.Unset(apex))),
                      (Developable { Rulings.IsEmpty: true, Untwisted: false, Density: { IsSome: true } density }, [var first, var second], { IsNone: true }) =>
                          Calls.Many(() => Brep.CreateDevelopableLoft(first, second, reverse0: false, reverse1: false, density.IfNone(0))),
                      (Developable { Rulings: { IsEmpty: false } stated, Untwisted: var untwisted, Density.IsNone: true }, [var first, var second], { IsNone: true }) =>
                          from rail0 in first.Nurbs
                          from rail1 in second.Nurbs
                          from parameters in IO.lift(() => {
                              IEnumerable<Point2d> rulings = stated;
                              return Fault.Unless(!untwisted || DevelopableSrf.UntwistRulings(rail0, rail1, ref rulings), RhinoReason.Declined, stated).Map(_ => rulings);
                          })
                          from developed in Calls.Many(() => Brep.CreateDevelopableLoft(rail0, rail1, parameters))
                          select developed,
                      (Ruled or Developable, _, _) => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Mismatched, (this, sections.Count))),
                  }
                  select new Shapes<Brep>(made);
    }

    private static IO<Seq<Brep>> Lofted(Conditions conditions, Sections loft, SectionOrder order) {
        (double tolerance, double angle, bool tangent) = (conditions.Tolerances.Absolute, conditions.Tolerances.Angle, order.Between.Exists(static row => row.Curve.Continues));
        bool plain = loft is { SplitsAtTangents: true, Ends: (LoftType.Normal, LoftType.Normal), Tangents: (EdgeTangentMode.Automatic, EdgeTangentMode.Automatic) }
            && order.Between.ForAll(static row => row.Plane.IsNone) && (!Native.Available || (!loft.Solid && !tangent));
        (Point3d first, Point3d last) = (Conversions.Unset(order.Start), Conversions.Unset(order.End));
        IO<Seq<Brep>> made =
            from kind in IO.lift(s_kinds.Find(loft.Type).ToFin(Fault.Of(RhinoReason.Unsupported, loft.Type)))
            from start in IO.lift(() => Ended(order.Between[0], loft.Ends.Start, loft.Tangents.Start, order.Start))
            from end in IO.lift(() => Ended(order.Between[^1], loft.Ends.End, loft.Tangents.End, order.End))
            from curves in order.Between.MapM(row => row.Curve.Continues && !plain ? IO.pure(row.Curve.Curve) : row.Curve.Drawn(row.Index))
            from trims in IO.lift(() => Calls.Each(order.Between, static (row, _) =>
                row.Curve.Continues
                    ? (row.Curve.Asked(BlendContinuity.Tangency, row.Index), row.Curve.Beside(row.Index)).Apply(static (_, trim) => Some(trim)).As()
                    : Option<BrepTrim>.None))
            from lofted in (plain, tangent) switch {
                (false, _) => Natively(conditions, loft, order, kind, (start, end), curves, trims),
                (true, true) when loft.Fit.IsNone && order.Between.Init.Tail.ForAll(static row => !row.Curve.Continues) => Calls.Many(() => Brep.CreateFromLoft(
                    curves, first, last, trims[0].IsSome, trims[^1].IsSome, trims[0].ValueUnsafe(), trims[^1].ValueUnsafe(), loft.Type, loft.Closed)),
                (true, true) => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Unsupported, (nameof(BoundaryCurve.Continuity), loft.Fit))),
                (true, false) => Calls.Many(() => CurveRebuild.Applied(loft.Fit,
                    () => Brep.CreateFromLoft(curves, first, last, loft.Type, loft.Closed, angle),
                    points => Brep.CreateFromLoftRebuild(curves, first, last, loft.Type, loft.Closed, angle, points),
                    accuracy => Brep.CreateFromLoftRefit(curves, first, last, loft.Type, loft.Closed, angle, accuracy))),
            }
            select lofted;
        return loft.Solid ? BrepEdit.Outward(made, tolerance, requireSolid: true) : made;
    }

    private static Fin<rhino_loft_end> Ended(
        (BoundaryCurve Curve, Option<Plane> Plane, Seq<double> At, int Index) section, LoftType condition, EdgeTangentMode direction, Option<Point3d> apex)
        => (section.Curve.Continues, apex.IsSome) switch {
            (true, true) => Fault.Of(RhinoReason.Unsupported, (section.Curve.Continuity, Apex: apex), section.Index),
            (true, false) => Conversions.Known(direction).Map(static known => new rhino_loft_end {
                condition = rhino_loft_condition.tangent, matches_tangent = true, direction = (rhino_tangent_direction)known,
            }),
            (false, _) => s_conditions.Find(condition).ToFin(Fault.Of(RhinoReason.Unsupported, condition, section.Index))
                .Map(held => apex.Fold(new rhino_loft_end { condition = held }, static (end, at) => end with { point = at, has_point = true })),
        };

    private static unsafe IO<Seq<Brep>> Natively(Conditions conditions, Sections lofted, SectionOrder order, rhino_loft_kind kind,
        (rhino_loft_end Start, rhino_loft_end End) ends, Seq<Curve> curves, Seq<Option<BrepTrim>> trims)
        => from whole in IO.lift(() => Calls.Each(order.Between, static (row, _) =>
               Fault.Unless(!row.Curve.Continues || row.Curve.Domain.IsNone, RhinoReason.Unsupported, row.Curve.Domain, row.Index)))
           let rows = order.Between.Map((row, at) => row.Plane.Fold(
               new rhino_loft_section {
                   curve = (ON_Geometry*)Interop.NativeGeometryConstPointer(curves[at]),
                   brep = (ON_Geometry*)trims[at].Map(static along => Interop.NativeGeometryConstPointer(along.Brep)).IfNone(nint.Zero),
                   trim = Conversions.Unset(trims[at].Map(static along => along.TrimIndex)),
                   seam = Conversions.Unset(row.Curve.Seam.Filter(_ => row.Curve.Continues)),
                   reversed = row.Curve.Continues && row.Curve.Reversed,
               },
               static (section, plane) => section with { plane = plane, planar = true })).Strict()
           let fit = CurveRebuild.Settings(lofted.Fit)
           from breps in IO.lift(() => Native.Refusing(refused => Native.GeometryRows(nameof(Sections), static made => Calls.Validated<Brep>(made.ValueUnsafe(), nameof(Sections)), receiver => {
               rhino_loft loft = new() {
                   start = ends.Start,
                   end = ends.End,
                   tolerance = conditions.Tolerances.Absolute,
                   angle_tolerance_radians = conditions.Tolerances.Angle,
                   refit_tolerance = fit.Accuracy,
                   rebuild_points = fit.Points,
                   kind = kind,
                   simplification = (rhino_loft_simplification)fit.Mode,
                   closed = lofted.Closed,
                   solid = lofted.Solid,
                   splits_at_tangents = lofted.SplitsAtTangents,
               };
               fixed (rhino_loft_section* first = rows.AsSpan())
                   return ModelingNative.rhino_loft_create(&loft, first, (nuint)rows.Count, *receiver, refused);
           }, [.. curves, .. trims.Somes().Map(static trim => trim.Brep)]), order.Between[0].Index))
           select breps;
}
