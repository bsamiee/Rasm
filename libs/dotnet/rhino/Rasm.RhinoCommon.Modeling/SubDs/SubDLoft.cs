using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [MODELS] --------------------------------------------------------------------------

public closed record SubDLoft : IOperation<Seq<Curve>, Shapes<SubD>> {
    public bool Closed { get; init; }

    public bool Corners { get; init; }

    public sealed record Sections([property: Range(1, int.MaxValue)] int Divisions) : SubDLoft {
        public bool Creases { get; init; }
    }

    public sealed record OnRail(Rail Rail) : SubDLoft {
        public ProfilePlacing Placing { get; init; } = new ProfilePlacing.AsDrawn();
    }

    public sealed record OnRails(Curve First, Curve Second) : SubDLoft;

    // --- [LOFTS]

    public IO<Shapes<SubD>> FromChains(Conditions conditions, Seq<SubDChain> sections)
        => sections.MapM(static chain => Scopes.Acquired(chain.Curve(forLoft: true)))
            .Bind(curves => Run(conditions, [.. curves])).Bracket();

    public IO<Shapes<SubD>> Run(Conditions conditions, Seq<Curve> sections)
        => Calls.OnGeometry([.. sections, .. this switch {
                Sections => Seq<GeometryBase>(),
                OnRail sweep => sweep.Rail.Guides,
                OnRails sweep => Seq<GeometryBase>(sweep.First, sweep.Second),
            }],
            (this switch {
                Sections loft => IO.lift(Fault.Unless(loft.Divisions > 0, RhinoReason.OutOfRange, loft.Divisions))
                    .Bind(_ => Lowered(sections))
                    .Bind(profiles => Calls.Of(() => SubD.CreateFromLoft(profiles, Closed, Corners, loft.Creases, loft.Divisions))),
                OnRail { Placing: ProfilePlacing.At or ProfilePlacing.OnBoth } or OnRail { Rail.Alignment: Alignment.Surface } =>
                    IO.fail<SubD>(Fault.Of(RhinoReason.Unsupported, this)),
                OnRail { Rail: var rail, Placing: var placing } =>
                    from frame in IO.lift(() => rail.ForSweep)
                    from path in rail.Path.Nurbs
                    from made in placing.WithProfiles(conditions, rail, sections, (shapes, _) => Lowered(shapes)
                        .Bind(profiles => Calls.Of(() => SubD.CreateFromSweep(path, profiles, Closed, Corners, frame.Frame is SweepFrame.Roadlike, frame.Up))))
                    select made,
                OnRails sweep =>
                    from first in sweep.First.Nurbs
                    from second in sweep.Second.Nurbs
                    from profiles in Lowered(sections)
                    from made in Calls.Of(() => SubD.CreateFromSweep(first, second, profiles, Closed, Corners))
                    select made,
            }).Map(static made => new Shapes<SubD>(made)).Bracket());

    private static IO<Seq<NurbsCurve>> Lowered(Seq<Curve> curves)
        => curves.IsEmpty
            ? IO.fail<Seq<NurbsCurve>>(Fault.Of(RhinoReason.Missing, nameof(Curve)))
            : curves.MapM(static curve => curve.Nurbs);
}
