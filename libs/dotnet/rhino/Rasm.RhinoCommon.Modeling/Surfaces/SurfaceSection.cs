using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.SubDs;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record BoundaryCurve(Curve Curve) {
    public Option<BlendContinuity> Continuity { get; init; } = BlendContinuity.Position;
    public Option<BrepFace> Face { get; init; }
    public Option<Interval> Domain { get; init; }
    public Option<double> Seam { get; init; }
    public bool Reversed { get; init; }
    [Range(double.Epsilon, double.MaxValue)] public double Bulge { get; init; } = 1d;

    public static implicit operator BoundaryCurve(Curve curve) => new(curve);

    internal Seq<GeometryBase> Held => [Curve, .. Face.ToSeq()];

    internal bool Continues => Continuity.Exists(static asked => asked is not BlendContinuity.Position);

    internal Fin<BlendContinuity> Asked(BlendContinuity most, int index)
        => Continuity.ToFin(Fault.Of(RhinoReason.Missing, nameof(Continuity), index))
            .Bind(asked => Fault.Unless(asked >= BlendContinuity.Position && asked <= most, RhinoReason.Unsupported, asked, index).Map(_ => asked));

    internal static Fin<Option<BlendContinuity>> Shared(Seq<BoundaryCurve> curves) {
        Seq<(BoundaryCurve Curve, int Index)> rows = curves.Map(static (curve, index) => (Curve: curve, Index: index)).Strict();
        Seq<(BoundaryCurve Curve, int Index)> asked = rows.Exists(static row => row.Curve.Continues) ? rows.Filter(static row => row.Curve.Continues).Strict() : rows;
        Option<BlendContinuity> shared = asked.Head.Match(Some: static row => row.Curve.Continuity, None: static () => Some(BlendContinuity.Position));
        return asked.Find(row => row.Curve.Continuity != shared).Match<Fin<Option<BlendContinuity>>>(
            Some: row => Fault.Of(RhinoReason.Mismatched, (shared, row.Curve.Continuity), row.Index),
            None: () => shared);
    }

    // --- [FACES]

    internal Fin<BrepTrim> Beside(int index) {
        Seq<BrepTrim> trims = Curve switch {
            BrepTrim { Edge: not null } trim => [trim],
            BrepEdge edge => toSeq(edge.TrimIndices() ?? []).Map(at => edge.Brep.Trims[at]),
            _ => [],
        };
        return toSeq(trims.Filter(trim => Face.ForAll(face => ReferenceEquals(face.Brep, trim.Brep) && face.FaceIndex == trim.Face.FaceIndex))
                .DistinctBy(static trim => trim.Face.FaceIndex)).Strict() switch {
                    [var only] => only,
                    [] => Fault.Of(RhinoReason.Missing, (nameof(BrepFace), Curve.ObjectType), index),
                    var several => Fault.Of(RhinoReason.Mismatched, (nameof(Face), several.Map(static trim => trim.Face.FaceIndex).Strict()), index),
                };
    }

    internal Fin<(BrepEdge Edge, BrepFace Face)> Edged(int index) => Beside(index).Map(static trim => (trim.Edge, trim.Face));

    internal Fin<(BrepEdge Edge, BrepFace Face)> Whole(int index)
        => Fault.Unless(this == new BoundaryCurve(Curve) { Face = Face }, RhinoReason.Unsupported, this, index).Bind(_ => Edged(index));

    // --- [CURVES]

    internal IO<Curve> Drawn(int index)
        => Domain.IsNone && Seam.IsNone && !Reversed
            ? IO.pure(Curve)
            : Scopes.Acquired(Scopes.Transfer(
                IO.lift(() => Curve.Subdomain(Domain)).Bind(span => Calls.Of(() => Domain.IsSome ? Curve.Trim(span) : Curve.DuplicateCurve())), piece =>
                    from started in Seam.Traverse(at => Calls.Accepted(() => piece.ChangeClosedCurveSeam(at))).As()
                    from turned in when(Reversed, Calls.Accepted(piece.Reverse)).As()
                    select piece) | @catch(error => IO.fail<Curve>(error.Indexed(index))));

    internal IO<Curve> Rail(int index)
        => !Continues ? Drawn(index) : IO.lift(() =>
            from asked in Asked(BlendContinuity.Curvature, index)
            from whole in Fault.Unless(Domain.IsNone && Seam.IsNone && !Reversed, RhinoReason.Unsupported, this, index)
            from trim in Beside(index)
            select (Curve)trim);
}

public readonly union SurfaceSection(
    Curve, Point3d, SubDChain, BoundaryCurve, (BoundaryCurve Curve, Plane Plane), (Curve Shape, GeometryAddress At), (Curve Shape, GeometryAddress First, GeometryAddress Second),
    (Curve Shape, Plane Basis, Spacing Spacing, LawPlacement Placement)) {
    internal Seq<GeometryBase> Held
        => this switch {
            Curve shape => [shape],
            SubDChain chain => [.. chain.Owner.ToSeq()],
            BoundaryCurve curve => curve.Held,
            ValueTuple<BoundaryCurve, Plane>(var curve, _) => curve.Held,
            ValueTuple<Curve, GeometryAddress>(var shape, _) => [shape],
            ValueTuple<Curve, GeometryAddress, GeometryAddress>(var shape, _, _) => [shape],
            ValueTuple<Curve, Plane, Spacing, LawPlacement>(var shape, _, _, _) => [shape],
            Point3d or null => [],
        };

    internal static IO<Seq<SurfaceSection>> Repeated(Conditions conditions, Rail rail, Seq<SurfaceSection> sections, bool stationed = true)
        => sections is [ValueTuple<Curve, Plane, Spacing, LawPlacement>(var shape, var basis, var spacing, var placement)]
            ? from placed in IO.lift(() => new FrameArray.Along(rail, spacing).Placements(conditions.Tolerances, basis, placement))
              from present in IO.lift(Fault.Unless(!placed.IsEmpty, RhinoReason.Missing, spacing))
              from copies in Scopes.Acquired(Transformed.Copies([shape], placed.Map(static row => row.Xform)))
              select copies.Values.Zip(placed, (copy, row) => stationed ? new SurfaceSection((copy, new GeometryAddress(row.Station.Parameter))) : new SurfaceSection(copy)).Strict()
            : IO.pure(sections);
}

internal sealed record SectionOrder(Option<Point3d> Start, Seq<(BoundaryCurve Curve, Option<Plane> Plane, Seq<double> At, int Index)> Between, Option<Point3d> End) {
    internal static IO<Shapes<T>> Made<T>(Func<IO<Shapes<Brep>>> breps, Func<IO<SubD>> subdivision) where T : GeometryBase
        => (breps, subdivision) switch {
            (Func<IO<Shapes<T>>> many, _) => many(),
            (_, Func<IO<T>> one) => one().Map(static made => new Shapes<T>(made)),
            _ => IO.fail<Shapes<T>>(Fault.Of(RhinoReason.Unsupported, nameof(SurfaceSection))),
        };

    internal static IO<Seq<NurbsCurve>> Profiles(Seq<SurfaceSection> sections)
        => from resolved in sections.MapM(static section => section is SubDChain chain
               ? Scopes.Acquired(chain.Curve(forLoft: true)).Map(static SurfaceSection (curve) => curve)
               : IO.pure(section))
           from order in IO.lift(() => Of(resolved))
           from drawn in IO.lift(Fault.Unless(order.Start.IsNone && order.End.IsNone, RhinoReason.Unsupported, (order.Start, order.End)))
           from curves in order.Plain
           from lowered in curves.MapM(static curve => curve.Nurbs)
           select lowered;

    internal IO<Seq<Curve>> Plain
        => IO.lift(() => Calls.Each(Between, static (row, _) =>
                Fault.Unless(!row.Curve.Continues && row.Plane.IsNone, RhinoReason.Unsupported, (row.Curve.Continuity, row.Plane), row.Index)))
            .Bind(_ => Between.MapM(static row => row.Curve.Drawn(row.Index)));

    internal static Fin<SectionOrder> Of(Seq<SurfaceSection> sections, params Seq<Curve> rails) {
        (Option<Point3d> start, Option<Point3d> end) = (sections.Head.Bind(Apex), sections.Tail.Last.Bind(Apex));
        Seq<(SurfaceSection Section, int Index)> between = sections.Map(static (section, index) => (Section: section, Index: index))
            .Filter(row => (start.IsNone || row.Index > 0) && (end.IsNone || row.Index < sections.Count - 1)).Strict();
        return from rows in Calls.Each(between, (row, _) => Read(row.Section, rails).Map(held => (held.Curve, held.Plane, held.At, row.Index)).MapFail(error => error.Indexed(row.Index)))
               from present in Fault.Unless(!rows.IsEmpty, RhinoReason.Missing, nameof(SurfaceSection))
               from alike in Calls.Each(rows, (row, _) => Fault.Unless(row.At.Count == rows[0].At.Count, RhinoReason.Mismatched, (nameof(GeometryAddress), row.At.Count), row.Index))
               select new SectionOrder(start, rows, end);

        static Option<Point3d> Apex(SurfaceSection section) => section is Point3d apex ? Some(apex) : None;
    }

    private static Fin<(BoundaryCurve Curve, Option<Plane> Plane, Seq<double> At)> Read(SurfaceSection section, Seq<Curve> rails)
        => section switch {
            Curve curve => (new BoundaryCurve(curve), None, []),
            BoundaryCurve curve => (curve, None, []),
            ValueTuple<BoundaryCurve, Plane>(var curve, var plane) => (curve, Some(plane), []),
            ValueTuple<Curve, GeometryAddress>(var curve, var at) when rails is [var rail] => rail.Parameter(at).Map(t => (new BoundaryCurve(curve), Option<Plane>.None, Seq(t))),
            ValueTuple<Curve, GeometryAddress, GeometryAddress>(var curve, var one, var two) when rails is [var first, var second] =>
                (first.Parameter(one), second.Parameter(two)).Apply((a, b) => (new BoundaryCurve(curve), Option<Plane>.None, Seq(a, b))).As(),
            _ => Fault.Of(RhinoReason.Mismatched, (nameof(SurfaceSection), section.Value?.GetType())),
        };
}
