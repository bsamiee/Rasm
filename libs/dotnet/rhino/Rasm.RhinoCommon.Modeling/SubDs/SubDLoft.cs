using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SubDLoft : ISingleOperation<Seq<SurfaceSection>, SubD> {
    public sealed record Sections([property: Range(1, int.MaxValue)] int Divisions) : SubDLoft {
        public bool Creases { get; init; }
    }

    public sealed record OnRail(Rail Rail) : SubDLoft;

    public sealed record OnRails(Curve First, Curve Second) : SubDLoft;

    public bool Closed { get; init; }

    public bool Corners { get; init; }

    public IO<SubD> FromChains(Conditions conditions, Seq<SubDChain> sections)
        => sections.MapM(static chain => Scopes.Acquired(chain.Curve(forLoft: true)))
            .Bind(curves => Run(conditions, [.. curves])).Bracket();

    public IO<SubD> Run(Conditions conditions, Seq<SurfaceSection> sections) {
        Seq<GeometryBase> rails = this switch { Sections => [], OnRail one => one.Rail.Guides, OnRails two => [two.First, two.Second] };
        return Calls.OnGeometry(rails + sections.Bind(static section => section.Held), (this switch {
            Sections loft =>
                from valid in IO.lift(Fault.Unless(loft.Divisions > 0, RhinoReason.OutOfRange, loft.Divisions))
                from profiles in Lowered(sections)
                from made in Calls.Of(() => SubD.CreateFromLoft(profiles, Closed, Corners, loft.Creases, loft.Divisions))
                select made,
            OnRail { Rail: var rail } =>
                from frame in IO.lift(() => rail.ForSweep)
                from supported in IO.lift(Fault.Unless(frame.Frame is not SweepFrame.AlignWithSurface, RhinoReason.Unsupported, frame.Frame))
                from path in rail.Path.Nurbs
                from laid in SurfaceSection.Repeated(conditions, rail, sections)
                from profiles in Lowered(sections is [ValueTuple<Curve, Plane, Spacing, LawPlacement>]
                    ? laid.Map(static section => section is ValueTuple<Curve, CurveAddress>(var shape, _) ? new SurfaceSection(shape) : section)
                    : sections)
                from made in Calls.Of(() => SubD.CreateFromSweep(path, profiles, Closed, Corners, frame.Frame is SweepFrame.Roadlike, frame.Up))
                select made,
            OnRails two =>
                from first in two.First.Nurbs
                from second in two.Second.Nurbs
                from profiles in Lowered(sections)
                from made in Calls.Of(() => SubD.CreateFromSweep(first, second, profiles, Closed, Corners))
                select made,
        }).Bracket());
    }

    private static IO<Seq<NurbsCurve>> Lowered(Seq<SurfaceSection> sections)
        => from order in IO.lift(() => SectionOrder.Of(sections))
           from drawn in IO.lift(Fault.Unless(order.Start.IsNone && order.End.IsNone, RhinoReason.Unsupported, (order.Start, order.End)))
           from curves in order.Plain
           from lowered in curves.MapM(static curve => curve.Nurbs)
           select lowered;
}
