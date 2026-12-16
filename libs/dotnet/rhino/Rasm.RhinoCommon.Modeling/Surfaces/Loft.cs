using System.Collections.Generic;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.Runtime;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record LoftSection {
    public Option<BrepTrim> Along { get; init; }
    public Option<Plane> Plane { get; init; }
    public Option<double> Seam { get; init; }
    public bool Reversed { get; init; }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record LoftEnd {

    // --- [CASES]

    public sealed record Free : LoftEnd;

    public sealed record Point(Point3d At) : LoftEnd;

    public sealed record Tangent(BrepTrim Trim) : LoftEnd {
        public EdgeTangentMode Direction { get; init; } = EdgeTangentMode.Automatic;
    }

    public sealed record Straight : LoftEnd;

    public sealed record Loose : LoftEnd;

    public sealed record Tight : LoftEnd;

    // --- [LOWERING]

    internal Fin<Option<BrepTrim>> TangentTrim
        => this switch {
            Tangent { Trim.Edge: null } tangent => Fault.Of(RhinoReason.Mismatched, (nameof(BrepTrim.Edge), tangent.Trim.TrimIndex)),
            Tangent { Trim: var trim } => Some(trim),
            Free or Point or Straight or Loose or Tight => Option<BrepTrim>.None,
        };

    internal Option<Point3d> Apex
        => this switch {
            Point { At: var at } => Some(at),
            Free or Tangent or Straight or Loose or Tight => Option<Point3d>.None,
        };

    internal bool Managed => this is Free or Point or Tangent { Direction: EdgeTangentMode.Automatic };

    internal rasm_rhino_loft_end Lowered
        => this switch {
            Free => new() { condition = rasm_rhino_loft_condition.natural },
            Point { At: var at } => new() { condition = rasm_rhino_loft_condition.natural, point = at, has_point = true },
            Tangent { Direction: var direction } => new() {
                condition = rasm_rhino_loft_condition.tangent,
                matches_tangent = true,
                direction = direction switch {
                    EdgeTangentMode.Automatic => rasm_rhino_tangent_direction.automatic,
                    EdgeTangentMode.Isocurve => rasm_rhino_tangent_direction.isocurve,
                    EdgeTangentMode.Perpendicular => rasm_rhino_tangent_direction.perpendicular,
                },
            },
            Straight => new() { condition = rasm_rhino_loft_condition.straight },
            Loose => new() { condition = rasm_rhino_loft_condition.loose },
            Tight => new() { condition = rasm_rhino_loft_condition.tight },
        };
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record DevelopableRulings {
    public sealed record Density(int Count) : DevelopableRulings {
        public bool ReverseFirst { get; init; }
        public bool ReverseSecond { get; init; }
    }

    public sealed record Fixed(Seq<Point2d> Parameters) : DevelopableRulings {
        public bool Untwisted { get; init; }
    }
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Loft : IOperation<Seq<Curve>, Shapes<Brep>> {

    // --- [CASES]

    public sealed record Sections : Loft {
        public LoftType Type { get; init; } = LoftType.Normal;
        public bool Closed { get; init; }
        public LoftEnd Start { get; init; } = new LoftEnd.Free();
        public LoftEnd End { get; init; } = new LoftEnd.Free();
        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();
        public HashMap<int, LoftSection> Held { get; init; }
        public bool Solid { get; init; }
        public bool SplitsAtTangents { get; init; } = true;

        internal bool Managed => Held.IsEmpty && !Solid && SplitsAtTangents && Start.Managed && End.Managed;
    }

    public sealed record Ruled : Loft;

    public sealed record Developable(DevelopableRulings Rulings) : Loft;

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections)
        => (this switch {
            Sections lofted =>
                from start in IO.lift(lofted.Start.TangentTrim)
                from end in IO.lift(lofted.End.TangentTrim)
                from made in (lofted.Managed, start.IsSome || end.IsSome, lofted.Fit) switch {
                    (true, true, CurveRebuild.AsIs) => Products.Many(() => Brep.CreateFromLoft(
                        sections, Conversions.Unset(lofted.Start.Apex), Conversions.Unset(lofted.End.Apex), start.IsSome, end.IsSome, start.ValueUnsafe(), end.ValueUnsafe(), lofted.Type, lofted.Closed)),
                    (true, false, CurveRebuild.AsIs) => Products.Many(() =>
                        Brep.CreateFromLoft(sections, Conversions.Unset(lofted.Start.Apex), Conversions.Unset(lofted.End.Apex), lofted.Type, lofted.Closed, conditions.Tolerances.Angle)),
                    (true, false, CurveRebuild.Points { Count: var count }) => Products.Many(() =>
                        Brep.CreateFromLoftRebuild(sections, Conversions.Unset(lofted.Start.Apex), Conversions.Unset(lofted.End.Apex), lofted.Type, lofted.Closed, conditions.Tolerances.Angle, count)),
                    (true, false, CurveRebuild.Refit { Accuracy: var accuracy }) => Products.Many(() =>
                        Brep.CreateFromLoftRefit(sections, Conversions.Unset(lofted.Start.Apex), Conversions.Unset(lofted.End.Apex), lofted.Type, lofted.Closed, conditions.Tolerances.Angle, accuracy)),
                    (true, true, CurveRebuild.Points or CurveRebuild.Refit) or (false, _, _) => Lofted(conditions, lofted, sections, start, end),
                }
                select made,
            Ruled => sections switch {
                [var first, var second] => Products.Acquired(Products.Of(() => NurbsSurface.CreateRuledSurface(first, second)))
                    .Bind(static surface => Products.Of(() => Brep.CreateFromSurface(surface)))
                    .Map(static brep => Seq(brep))
                    .Bracket(),
                var other => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Ruled), other.Count))),
            },
            Developable { Rulings: var rulings } => sections switch {
                [var first, var second] => rulings switch {
                    DevelopableRulings.Density density => Products.Many(() => Brep.CreateDevelopableLoft(first, second, density.ReverseFirst, density.ReverseSecond, density.Count)),
                    DevelopableRulings.Fixed { Untwisted: true } held =>
                        (from rails in Products.Acquired(Products.Transfer(Seq(Products.Of(first.ToNurbsCurve), Products.Of(second.ToNurbsCurve))))
                         from parameters in IO.lift(() => {
                             IEnumerable<Point2d> untwisted = held.Parameters;
                             return Fault.Unless(DevelopableSrf.UntwistRulings(rails[0], rails[1], ref untwisted), RhinoReason.Declined, nameof(DevelopableSrf.UntwistRulings))
                                 .Map(_ => toSeq(untwisted).Strict());
                         })
                         from made in Products.Many(() => Brep.CreateDevelopableLoft(rails[0], rails[1], parameters))
                         select made).Bracket(),
                    DevelopableRulings.Fixed held => Products.Acquired(Products.Transfer(Seq(Products.Of(first.ToNurbsCurve), Products.Of(second.ToNurbsCurve))))
                        .Bind(rails => Products.Many(() => Brep.CreateDevelopableLoft(rails[0], rails[1], held.Parameters)))
                        .Bracket(),
                },
                var other => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Developable), other.Count))),
            },
        }).Map(static made => new Shapes<Brep>(made));

    // --- [NATIVE]

    private static readonly HashMap<LoftType, rasm_rhino_loft_kind> s_kinds = HashMap(
        (LoftType.Normal, rasm_rhino_loft_kind.normal),
        (LoftType.Loose, rasm_rhino_loft_kind.loose),
        (LoftType.Tight, rasm_rhino_loft_kind.tight),
        (LoftType.Straight, rasm_rhino_loft_kind.straight),
        (LoftType.Uniform, rasm_rhino_loft_kind.uniform));

    private static unsafe IO<Seq<Brep>> Lofted(Conditions conditions, Sections lofted, Seq<Curve> sections, Option<BrepTrim> start, Option<BrepTrim> end)
        => (from kind in IO.lift(s_kinds.Find(lofted.Type).ToFin(Fault.Of(RhinoReason.Unsupported, (lofted.Type, nameof(Sections.Held)))))
            from bounded in IO.lift(Fault.Unless(lofted.Held.Keys.ForAll(index => index >= 0 && index < sections.Count), RhinoReason.OutOfRange, (nameof(Sections.Held), sections.Count)))
            from rows in IO.lift(() => Products.Each(sections, (section, index) => Row(section, lofted.Held.Find(index), lofted.Held.Find(index).Bind(static row => row.Along) | (index switch {
                0 => start,
                var last when last == sections.Count - 1 => end,
                _ => Option<BrepTrim>.None,
            }), index)))
            let simplified = lofted.Fit switch {
                CurveRebuild.AsIs => (Method: rasm_rhino_loft_simplification.none, Accuracy: conditions.Tolerances.Absolute),
                CurveRebuild.Points => (Method: rasm_rhino_loft_simplification.rebuild, Accuracy: conditions.Tolerances.Absolute),
                CurveRebuild.Refit { Accuracy: var accuracy } => (Method: rasm_rhino_loft_simplification.refit, Accuracy: accuracy),
            }
            from array in use(static () => new SimpleArrayGeometryPointer())
            from made in IO.lift(() => Native.Value<byte>(nameof(Sections), _ => {
                rasm_rhino_loft loft = new() {
                    start = lofted.Start.Lowered,
                    end = lofted.End.Lowered,
                    tolerance = conditions.Tolerances.Absolute,
                    angle_tolerance = conditions.Tolerances.Angle,
                    refit_tolerance = simplified.Accuracy,
                    rebuild_points = lofted.Fit.Settings.Points,
                    kind = kind,
                    simplification = simplified.Method,
                    closed = lofted.Closed,
                    solid = lofted.Solid,
                    splits_at_tangents = lofted.SplitsAtTangents,
                };
                fixed (rasm_rhino_loft_section* first = rows.AsSpan())
                    return ModelingNative.rasm_rhino_loft_create(&loft, first, (nuint)rows.Count, (void*)array.NonConstPointer());
            }, [.. sections, .. toSeq(lofted.Held.Values).Choose(static row => row.Along).Map(static trim => trim.Brep), .. (start.ToSeq() + end.ToSeq()).Map(static trim => trim.Brep)]))
            from breps in Products.Acquired(Products.Many(array.ToNonConstArray))
                .Bind(pieces => IO.lift(Products.Each(pieces, static (piece, index) => piece switch {
                    Brep brep => Fin.Succ(brep),
                    var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
                })))
                .BracketFail()
            select breps).Bracket();

    private static unsafe Fin<rasm_rhino_loft_section> Row(Curve curve, Option<LoftSection> held, Option<BrepTrim> trim, int index)
        => trim.Exists(static along => along.Edge is null)
            ? Fault.Of(RhinoReason.Mismatched, nameof(BrepTrim.Edge), index)
            : held.Bind(static row => row.Plane).Fold(
                new rasm_rhino_loft_section {
                    curve = (void*)Interop.NativeGeometryConstPointer(curve),
                    brep = (void*)trim.Map(static along => Interop.NativeGeometryConstPointer(along.Brep)).IfNone(nint.Zero),
                    trim = Conversions.Unset(trim.Map(static along => along.TrimIndex)),
                    seam = Conversions.Unset(held.Bind(static row => row.Seam)),
                    reversed = held.Exists(static row => row.Reversed),
                },
                static (section, plane) => section with { plane = plane, planar = true });
}
