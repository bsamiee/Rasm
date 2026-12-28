using System.ComponentModel;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Units;

namespace Rasm.RhinoCommon.Modeling.Booleans;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A solid of one or more parts, less what a function takes out of each part, as the leaves of a cavity wall are cut each for itself. The parts come back in one brep")]
public sealed record PartwiseDifference(Func<Interior.Solid, IO<Seq<Brep>>> Voids) : ISingleOperation<GeometryBase, Brep> {
    public IO<Brep> Run(Conditions conditions, GeometryBase subject)
        => (from solid in Interior.Solid.Of(subject)
            from parts in Scopes.Acquired(GeometrySplit.Disjoint.Run<Brep>(conditions, solid.Brep))
            from pieces in Scopes.Acquired(Scopes.Transfer(parts.Values.Map(part => IO.lift(() => Interior.Solid.Validated(part)).Bind(held => Cut(conditions, held))))
                .Map(static cuts => cuts.Flatten().Strict()))
            from valid in IO.lift(() => Fault.Unless(!pieces.IsEmpty && pieces.ForAll(static piece => piece.IsSolid && piece.IsValid), RhinoReason.Declined, nameof(PartwiseDifference)))
            from whole in BrepCombination.Appended.Single(conditions, pieces)
            select whole).Bracket();

    private IO<Seq<Brep>> Cut(Conditions conditions, Interior.Solid part)
        => Scopes.Acquired(Voids(part)).Bind(voids => voids.IsEmpty
            ? Calls.Of(part.Brep.DuplicateBrep).Map(static whole => Seq(whole))
            : new GeometryBoolean(SetOperation.Difference) { Prepare = true }.Run<Brep>(conditions, new Operands([part.Brep], [.. voids])).Map(static cut => cut.Values)).Bracket();
}
