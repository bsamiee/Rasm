using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;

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
        => (this switch {
            Sections { Divisions: var divisions, Creases: var creases } =>
                Lowered(sections).Bind(nurbs => Products.Of(() => SubD.CreateFromLoft(nurbs, Closed, Corners, creases, divisions))),
            OnRail { Rail: var rail, Placing: var placing } =>
                from frame in IO.lift(rail.Alignment switch {
                    Alignment.Freeform => Fin.Succ((Roadlike: false, Up: Vector3d.Unset)),
                    Alignment.Roadlike { Up: var up } => Fin.Succ((Roadlike: true, Up: up)),
                    Alignment.Frenet or Alignment.Surface => Fin.Fail<(bool Roadlike, Vector3d Up)>(Fault.Of(RhinoReason.Unsupported, (rail.Alignment, this))),
                })
                from shapes in placing switch {
                    ProfilePlacing.AsDrawn => IO.pure(sections),
                    ProfilePlacing.Driven => placing.Stations(conditions, rail, sections).Map(static stations => stations.Map(static station => station.Profile).Strict()),
                    ProfilePlacing.At or ProfilePlacing.OnBoth => IO.fail<Seq<Curve>>(Fault.Of(RhinoReason.Unsupported, (placing, this))),
                }
                from path in Lowered([rail.Path])
                from nurbs in Lowered(shapes)
                from made in Products.Of(() => SubD.CreateFromSweep(path[0], nurbs, Closed, Corners, frame.Roadlike, frame.Up))
                select made,
            OnRails { First: var first, Second: var second } =>
                from rails in Lowered([first, second])
                from nurbs in Lowered(sections)
                from made in Products.Of(() => SubD.CreateFromSweep(rails[0], rails[1], nurbs, Closed, Corners))
                select made,
        })
            .Map(static made => new Shapes<SubD>(made))
            .Bracket();

    private static IO<Seq<NurbsCurve>> Lowered(Seq<Curve> curves) => Products.Acquired(Products.Many(() => curves.Map(static curve => curve.ToNurbsCurve())));
}
