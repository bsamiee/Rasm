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

    internal Option<BrepTrim> Along => this is Tangent tangent ? Some(tangent.Trim) : None;

    internal Point3d Apex => this is Point point ? point.At : Point3d.Unset;

    internal bool Managed => this is Free or Point or Tangent { Direction: EdgeTangentMode.Automatic };

    internal rhino_loft_end Lowered
        => this switch {
            Free => new() { condition = rhino_loft_condition.natural },
            Point { At: var at } => new() { condition = rhino_loft_condition.natural, point = at, has_point = true },
            Tangent { Direction: var direction } => new() {
                condition = rhino_loft_condition.tangent,
                matches_tangent = true,
                direction = direction switch {
                    EdgeTangentMode.Automatic => rhino_tangent_direction.automatic,
                    EdgeTangentMode.Isocurve => rhino_tangent_direction.isocurve,
                    EdgeTangentMode.Perpendicular => rhino_tangent_direction.perpendicular,
                },
            },
            Straight => new() { condition = rhino_loft_condition.straight },
            Loose => new() { condition = rhino_loft_condition.loose },
            Tight => new() { condition = rhino_loft_condition.tight },
        };
}

public closed record DevelopableRulings {
    public sealed record Density(int Count) : DevelopableRulings {
        public bool ReverseFirst { get; init; }
        public bool ReverseSecond { get; init; }
    }

    public sealed record Fixed(Seq<Point2d> Parameters) : DevelopableRulings {
        public bool Untwisted { get; init; }
    }
}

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

        internal bool Managed => Held.IsEmpty && SplitsAtTangents && Start.Managed && End.Managed && (!Solid || !Native.Available);

        internal IO<Seq<Brep>> Finished(Conditions conditions, Seq<Brep> pieces)
            => Solid
                ? Scopes.Transfer(pieces.Map(piece => piece.IsSolid
                    ? BrepEdit.Outward(piece)
                    : Scopes.Transfer(Scopes.Acquired(IO.pure(piece)).Bind(new BrepEdit.Cap().Stepped(conditions).Run).Bracket(),
                        static capped => Calls.Accepted(() => (capped.IsSolid, capped)))))
                : IO.pure(pieces);
    }

    public sealed record Ruled : Loft;

    public sealed record Developable(DevelopableRulings Rulings) : Loft;

    // --- [RUN]

    public IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections)
        => Calls.OnGeometry(this is Sections settings
            ? [.. sections, .. settings.Start.Along.ToSeq(), .. settings.End.Along.ToSeq(), .. toSeq(settings.Held.Values).Choose(static row => row.Along)]
            : [.. sections], (this, sections) switch {
                (Sections loft, _) =>
                    from ends in IO.lift(() => Calls.Each(Seq(loft.Start, loft.End), static (boundary, index) => boundary switch {
                        LoftEnd.Tangent { Trim.Edge: null } tangent => Fault.Of(RhinoReason.Mismatched, tangent.Trim.TrimIndex, index),
                        LoftEnd.Tangent tangent => Conversions.Known(tangent.Direction).Map(_ => boundary.Along),
                        LoftEnd.Free or LoftEnd.Point or LoftEnd.Straight or LoftEnd.Loose or LoftEnd.Tight => boundary.Along,
                    }))
                    let start = ends[0]
                    let end = ends[1]
                    let first = loft.Start.Apex
                    let last = loft.End.Apex
                    from made in (loft.Managed, start.IsSome || end.IsSome, loft.Fit) switch {
                        (true, true, CurveRebuild.AsIs) when !Native.Available => Calls.Many(() => Brep.CreateFromLoft(
                            sections, first, last, start.IsSome, end.IsSome, start.ValueUnsafe(), end.ValueUnsafe(), loft.Type, loft.Closed)),
                        (true, false, CurveRebuild.AsIs) => Calls.Many(() => Brep.CreateFromLoft(sections, first, last, loft.Type, loft.Closed, conditions.Tolerances.Angle)),
                        (true, false, CurveRebuild.Points points) => Calls.Many(() =>
                            Brep.CreateFromLoftRebuild(sections, first, last, loft.Type, loft.Closed, conditions.Tolerances.Angle, points.Count)),
                        (true, false, CurveRebuild.Refit refit) => Calls.Many(() =>
                            Brep.CreateFromLoftRefit(sections, first, last, loft.Type, loft.Closed, conditions.Tolerances.Angle, refit.Accuracy)),
                        (true, true, _) or (false, _, _) => Lofted(conditions, loft, sections, start, end),
                    }
                    from finished in loft.Finished(conditions, made)
                    select finished,
                (Ruled, [var first, var second]) => Scopes.Acquired(Calls.Of(() => NurbsSurface.CreateRuledSurface(first, second)))
                    .Bind(static surface => Calls.Of(() => Brep.CreateFromSurface(surface))).Map(static brep => Seq(brep)).Bracket(),
                (Developable { Rulings: DevelopableRulings.Density density }, [var first, var second]) =>
                    Calls.Many(() => Brep.CreateDevelopableLoft(first, second, density.ReverseFirst, density.ReverseSecond, density.Count)),
                (Developable { Rulings: DevelopableRulings.Fixed held }, [var first, var second]) =>
                    (from rail0 in first.Nurbs
                     from rail1 in second.Nurbs
                     from parameters in IO.lift(() => {
                         IEnumerable<Point2d> rulings = held.Parameters;
                         return Fault.Unless(!held.Untwisted || DevelopableSrf.UntwistRulings(rail0, rail1, ref rulings), RhinoReason.Declined, held)
                             .Map(_ => rulings);
                     })
                     from made in Calls.Many(() => Brep.CreateDevelopableLoft(rail0, rail1, parameters))
                     select made).Bracket(),
                (Ruled or Developable, _) => IO.fail<Seq<Brep>>(Fault.Of(RhinoReason.Mismatched, (this, sections.Count))),
            }).Map(static made => new Shapes<Brep>(made));

    // --- [NATIVE]

    private static readonly HashMap<LoftType, rhino_loft_kind> s_kinds = HashMap(
        (LoftType.Normal, rhino_loft_kind.normal),
        (LoftType.Loose, rhino_loft_kind.loose),
        (LoftType.Tight, rhino_loft_kind.tight),
        (LoftType.Straight, rhino_loft_kind.straight),
        (LoftType.Uniform, rhino_loft_kind.uniform));

    private static unsafe IO<Seq<Brep>> Lofted(Conditions conditions, Sections lofted, Seq<Curve> sections, Option<BrepTrim> start, Option<BrepTrim> end)
        => (from kind in IO.lift(s_kinds.Find(lofted.Type).ToFin(Fault.Of(RhinoReason.Unsupported, (lofted.Type, nameof(Sections.Held)))))
            from bounded in IO.lift(Calls.Each(toSeq(lofted.Held.Keys), (index, _) => Conversions.Within(index, sections.Count)))
            from rows in IO.lift(() => Calls.Each(sections, (curve, index) => {
                Option<LoftSection> held = lofted.Held.Find(index);
                Option<BrepTrim> trim = held.Bind(static section => section.Along) | (index switch {
                    0 => start,
                    var last when last == sections.Count - 1 => end,
                    _ => Option<BrepTrim>.None,
                });
                return Fault.Unless(!trim.Exists(static along => along.Edge is null), RhinoReason.Mismatched, nameof(BrepTrim.Edge), index)
                    .Map(_ => held.Bind(static section => section.Plane).Fold(
                        new rhino_loft_section {
                            curve = (void*)Interop.NativeGeometryConstPointer(curve),
                            brep = (void*)trim.Map(static along => Interop.NativeGeometryConstPointer(along.Brep)).IfNone(nint.Zero),
                            trim = Conversions.Unset(trim.Map(static along => along.TrimIndex)),
                            seam = Conversions.Unset(held.Bind(static section => section.Seam)),
                            reversed = held.Exists(static section => section.Reversed),
                        },
                        static (section, plane) => section with { plane = plane, planar = true }));
            }))
            let simplified = lofted.Fit switch {
                CurveRebuild.AsIs => (Method: rhino_loft_simplification.none, Accuracy: conditions.Tolerances.Absolute),
                CurveRebuild.Points => (Method: rhino_loft_simplification.rebuild, Accuracy: conditions.Tolerances.Absolute),
                CurveRebuild.Refit { Accuracy: var accuracy } => (Method: rhino_loft_simplification.refit, Accuracy: accuracy),
            }
            from array in use(static () => new SimpleArrayGeometryPointer())
            from made in IO.lift(() => Native.Value<byte>(nameof(Sections), _ => {
                rhino_loft loft = new() {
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
                fixed (rhino_loft_section* first = rows.AsSpan())
                    return ModelingNative.rhino_loft_create(&loft, first, (nuint)rows.Count, (void*)array.NonConstPointer());
            }, [.. sections, .. toSeq(lofted.Held.Values).Choose(static row => row.Along).Map(static trim => trim.Brep),
                .. (start.ToSeq() + end.ToSeq()).Map(static trim => trim.Brep)]))
            from breps in Scopes.Acquired(Calls.Many(array.ToNonConstArray))
                .Bind(pieces => IO.lift(Calls.Each(pieces, static (piece, index) => piece switch {
                    Brep brep => Fin.Succ(brep),
                    var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
                })))
                .BracketFail()
            select breps).Bracket();
}
