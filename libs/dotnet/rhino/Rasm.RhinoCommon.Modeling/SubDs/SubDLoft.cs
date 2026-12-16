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
                OnRail { Rail: var rail, Placing: var placing } =>
                    from frame in IO.lift(rail.Alignment switch {
                        Alignment.Freeform => (Roadlike: false, Up: Vector3d.Unset),
                        Alignment.Roadlike { Up: var up } => Fault.Unless(up.IsValid && !up.IsZero, RhinoReason.Invalid, up).Map(_ => (Roadlike: true, Up: up)),
                        Alignment.Frenet or Alignment.Surface => Fault.Of(RhinoReason.Unsupported, (rail.Alignment, this)),
                    })
                    from shapes in placing switch {
                        ProfilePlacing.AsDrawn => IO.pure(sections),
                        ProfilePlacing.Driven => placing.Stations(conditions, rail, sections).Map(static stations => stations.Map(static station => station.Profile).Strict()),
                        ProfilePlacing.At or ProfilePlacing.OnBoth => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (placing, this))),
                    }
                    from path in rail.Path.Nurbs
                    from profiles in Lowered(shapes)
                    from made in Calls.Of(() => SubD.CreateFromSweep(path, profiles, Closed, Corners, frame.Roadlike, frame.Up))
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
