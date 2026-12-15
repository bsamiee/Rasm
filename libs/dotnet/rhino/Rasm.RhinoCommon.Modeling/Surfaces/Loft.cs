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
    public sealed record Free : LoftEnd;

    public sealed record Point(Point3d At) : LoftEnd;

    public sealed record Tangent(BrepTrim Trim) : LoftEnd {
        public EdgeTangentMode Direction { get; init; } = EdgeTangentMode.Automatic;
    }

    public sealed record Straight : LoftEnd;

    public sealed record Loose : LoftEnd;

    public sealed record Tight : LoftEnd;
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
    public abstract IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections);

    public sealed record Sections : Loft {
        public LoftType Type { get; init; } = LoftType.Normal;
        public bool Closed { get; init; }
        public LoftEnd Start { get; init; } = new LoftEnd.Free();
        public LoftEnd End { get; init; } = new LoftEnd.Free();
        public CurveRebuild Fit { get; init; } = new CurveRebuild.AsIs();
        public HashMap<int, LoftSection> Held { get; init; }
        public bool Solid { get; init; }
        public bool SplitsAtTangents { get; init; } = true;

        private bool Managed
            => Held.IsEmpty && !Solid && SplitsAtTangents
            && Seq(Start, End).ForAll(static end => end is LoftEnd.Free or LoftEnd.Point or LoftEnd.Tangent { Direction: EdgeTangentMode.Automatic })
            && (Fit is CurveRebuild.AsIs || Seq(Start, End).ForAll(static end => end is not LoftEnd.Tangent));

        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections)
            => from start in IO.lift(Trimmed(Start))
               from end in IO.lift(Trimmed(End))
               from lofted in Managed ? Fitted(conditions, sections, start, end) : Lofted(conditions, sections, start, end)
               select new Shapes<Brep>(lofted);

        private IO<Seq<Brep>> Fitted(Conditions conditions, Seq<Curve> sections, Option<BrepTrim> start, Option<BrepTrim> end)
            => start.IsSome || end.IsSome
                ? Products.Many(() => Brep.CreateFromLoft(sections, Apex(Start), Apex(End), start.IsSome, end.IsSome, start.ValueUnsafe(), end.ValueUnsafe(), Type, Closed))
                : Products.Many(() => Fit switch {
                    CurveRebuild.AsIs => Brep.CreateFromLoft(sections, Apex(Start), Apex(End), Type, Closed, conditions.Tolerances.Angle),
                    CurveRebuild.Points { Count: var count } => Brep.CreateFromLoftRebuild(sections, Apex(Start), Apex(End), Type, Closed, conditions.Tolerances.Angle, count),
                    CurveRebuild.Refit { Accuracy: var accuracy } => Brep.CreateFromLoftRefit(sections, Apex(Start), Apex(End), Type, Closed, conditions.Tolerances.Angle, accuracy),
                });

        private unsafe IO<Seq<Brep>> Lofted(Conditions conditions, Seq<Curve> sections, Option<BrepTrim> start, Option<BrepTrim> end)
            => (from kind in IO.lift(Type switch {
                LoftType.Normal => Fin.Succ(rasm_rhino_loft_kind.normal),
                LoftType.Loose => Fin.Succ(rasm_rhino_loft_kind.loose),
                LoftType.Tight => Fin.Succ(rasm_rhino_loft_kind.tight),
                LoftType.Straight => Fin.Succ(rasm_rhino_loft_kind.straight),
                LoftType.Uniform => Fin.Succ(rasm_rhino_loft_kind.uniform),
                _ => Fin.Fail<rasm_rhino_loft_kind>(Fault.Of(RhinoReason.Unsupported, (Type, nameof(Held)))),
            })
                from bounded in IO.lift(Fault.Unless(Held.Keys.ForAll(index => index >= 0 && index < sections.Count), RhinoReason.OutOfRange, (nameof(Held), sections.Count)))
                from rows in IO.lift(() => Products.Each(sections, (section, index) => Section(section, Held.Find(index), Held.Find(index).Bind(static row => row.Along) | (index switch {
                    0 => start,
                    var last when last == sections.Count - 1 => end,
                    _ => Option<BrepTrim>.None,
                }), index)))
                let simplifying = Fit switch {
                    CurveRebuild.AsIs => (Method: rasm_rhino_loft_simplification.none, Accuracy: conditions.Tolerances.Absolute),
                    CurveRebuild.Points => (Method: rasm_rhino_loft_simplification.rebuild, Accuracy: conditions.Tolerances.Absolute),
                    CurveRebuild.Refit { Accuracy: var accuracy } => (Method: rasm_rhino_loft_simplification.refit, Accuracy: accuracy),
                }
                from array in use(static () => new SimpleArrayGeometryPointer())
                from made in IO.lift(() => Native.Value<byte>(nameof(Sections), _ => {
                    rasm_rhino_loft loft = new() {
                        start = Ending(Start),
                        end = Ending(End),
                        tolerance = conditions.Tolerances.Absolute,
                        angle_tolerance = conditions.Tolerances.Angle,
                        refit_tolerance = simplifying.Accuracy,
                        rebuild_points = Fit.Settings.Points,
                        kind = kind,
                        simplification = simplifying.Method,
                        closed = Closed,
                        solid = Solid,
                        splits_at_tangents = SplitsAtTangents,
                    };
                    fixed (rasm_rhino_loft_section* first = rows.AsSpan()) {
                        return ModelingNative.rasm_rhino_loft_create(&loft, first, (nuint)rows.Count, (void*)array.NonConstPointer());
                    }
                }, [.. sections, .. toSeq(Held.Values).Choose(static row => row.Along).Map(static trim => trim.Brep), .. (start.ToSeq() + end.ToSeq()).Map(static trim => trim.Brep)]))
                from breps in (
                    from pieces in Products.Acquired(Products.Many<GeometryBase>(() => array.ToNonConstArray()))
                    from typed in IO.lift(Products.Each(pieces, static (piece, index) => piece switch {
                        Brep brep => Fin.Succ(brep),
                        var other => Fault.Of(RhinoReason.Mismatched, other.ObjectType, index),
                    }))
                    select typed).BracketFail()
                select breps).Bracket();

        private static Fin<Option<BrepTrim>> Trimmed(LoftEnd end)
            => end switch {
                LoftEnd.Tangent { Trim.Edge: null } tangent => Fault.Of(RhinoReason.Mismatched, (nameof(BrepTrim.Edge), tangent.Trim.TrimIndex)),
                LoftEnd.Tangent { Trim: var trim } => Some(trim),
                LoftEnd.Free or LoftEnd.Point or LoftEnd.Straight or LoftEnd.Loose or LoftEnd.Tight => Option<BrepTrim>.None,
            };

        private static Point3d Apex(LoftEnd end)
            => end switch {
                LoftEnd.Point { At: var at } => at,
                LoftEnd.Free or LoftEnd.Tangent or LoftEnd.Straight or LoftEnd.Loose or LoftEnd.Tight => Point3d.Unset,
            };

        private static rasm_rhino_loft_end Ending(LoftEnd end)
            => end switch {
                LoftEnd.Free => new() { condition = rasm_rhino_loft_condition.natural },
                LoftEnd.Point { At: var at } => new() { condition = rasm_rhino_loft_condition.natural, point = at, has_point = true },
                LoftEnd.Tangent { Direction: var direction } => new() {
                    condition = rasm_rhino_loft_condition.tangent,
                    matches_tangent = true,
                    direction = direction switch {
                        EdgeTangentMode.Isocurve => rasm_rhino_tangent_direction.isocurve,
                        EdgeTangentMode.Perpendicular => rasm_rhino_tangent_direction.perpendicular,
                        _ => rasm_rhino_tangent_direction.automatic,
                    },
                },
                LoftEnd.Straight => new() { condition = rasm_rhino_loft_condition.straight },
                LoftEnd.Loose => new() { condition = rasm_rhino_loft_condition.loose },
                LoftEnd.Tight => new() { condition = rasm_rhino_loft_condition.tight },
            };

        private static unsafe Fin<rasm_rhino_loft_section> Section(Curve curve, Option<LoftSection> held, Option<BrepTrim> trim, int index)
            => trim.Exists(static along => along.Edge is null)
                ? Fault.Of(RhinoReason.Mismatched, nameof(BrepTrim.Edge), index)
                : new rasm_rhino_loft_section {
                    curve = (void*)Interop.NativeGeometryConstPointer(curve),
                    brep = (void*)trim.Map(static along => Interop.NativeGeometryConstPointer(along.Brep)).IfNone(nint.Zero),
                    trim = Conversions.Unset(trim.Map(static along => along.TrimIndex)),
                    plane = held.Bind(static row => row.Plane).IfNone(Plane.Unset),
                    planar = held.Exists(static row => row.Plane.IsSome),
                    seam = Conversions.Unset(held.Bind(static row => row.Seam)),
                    reversed = held.Exists(static row => row.Reversed),
                };
    }

    public sealed record Ruled : Loft {
        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections)
            => sections switch {
                [var first, var second] => Products.Acquired(Products.Of(() => NurbsSurface.CreateRuledSurface(first, second)))
                    .Bind(static surface => Products.Of(() => Brep.CreateFromSurface(surface)))
                    .Map(static brep => new Shapes<Brep>(brep))
                    .Bracket(),
                var other => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Ruled), other.Count))),
            };
    }

    public sealed record Developable(DevelopableRulings Rulings) : Loft {
        public override IO<Shapes<Brep>> Run(Conditions conditions, Seq<Curve> sections)
            => sections switch {
                [var first, var second] => (Rulings switch {
                    DevelopableRulings.Density density => Products.Many(() => Brep.CreateDevelopableLoft(first, second, density.ReverseFirst, density.ReverseSecond, density.Count)),
                    DevelopableRulings.Fixed held => (from rails in Products.Acquired(Products.Transfer(Seq(Products.Of(first.ToNurbsCurve), Products.Of(second.ToNurbsCurve))))
                                                      from rulings in held.Untwisted
                                                          ? IO.lift(() => {
                                                              IEnumerable<Point2d> untwisted = held.Parameters;
                                                              return Fault.Unless(DevelopableSrf.UntwistRulings(rails[0], rails[1], ref untwisted), RhinoReason.Declined, nameof(DevelopableSrf.UntwistRulings))
                                                                  .Map(_ => toSeq(untwisted).Strict());
                                                          })
                                                          : IO.pure(held.Parameters)
                                                      from lofted in Products.Many(() => Brep.CreateDevelopableLoft(rails[0], rails[1], rulings))
                                                      select lofted).Bracket(),
                }).Map(static lofted => new Shapes<Brep>(lofted)),
                var other => IO.fail<Shapes<Brep>>(Fault.Of(RhinoReason.Mismatched, (nameof(Developable), other.Count))),
            };
    }
}
