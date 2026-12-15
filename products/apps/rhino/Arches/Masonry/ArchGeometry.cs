using Arches.Profiles;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Planar;
using Rasm.RhinoCommon.Modeling.Solids;

namespace Arches.Masonry;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal sealed record ArchGeometry : IOperation<Arch, Shapes<GeometryBase>> {
    public IO<Shapes<GeometryBase>> Run(Conditions conditions, Arch arch)
        => IO.lift(arch.Line).Bind(line => arch.Form.Switch(
            (Conditions: conditions, Arch: arch, Line: line),
            profile: static held => held.Line.Soffit(held.Conditions, held.Arch.Facing, held.Arch.Length)
                .Map(static made => new Shapes<GeometryBase>(made.Values.Map(static GeometryBase (curve) => curve).Strict())),
            body: static held =>
                (from fitted in IO.lift(held.Line.Fits(held.Arch.Length, held.Arch.Body))
                 from bedding in Products.Acquired(held.Line.Bedding(held.Conditions, held.Arch.Facing, held.Arch.Length))
                 from bed in bedding.Only
                 let split = int.DivRem(held.Arch.Body.Voussoirs, 2)
                 let whole = 2d * split.Quotient + split.Remainder * held.Arch.Body.Keystone.Map(static stone => stone.Width).IfNone(1d)
                 let sides = toSeq(Range(1, split.Quotient)).Map(stone => stone / whole).Strict()
                 from stations in IO.lift(new Spacing.Lengths(0d.Cons(sides) + sides.Map(static share => 1d - share).Add(1d)).On(held.Conditions.Tolerances, bed))
                 let cuts = stations.Map(at => new Line(bed.PointAt(at), Vector3d.CrossProduct(held.Arch.Facing.ZAxis, bed.TangentAt(at)), held.Arch.Body.Ring)).Strict()
                 let middle = held.Arch.Body.Voussoirs / 2
                 from soffits in Products.Acquired(held.Line.Soffit(held.Conditions, held.Arch.Facing, held.Arch.Length))
                 from soffit in soffits.Only
                 from extradoses in Products.Acquired(held.Line.Extrados(held.Conditions, held.Arch.Facing, held.Arch.Length, held.Arch.Body.Ring))
                 from extrados in extradoses.Only
                 from outlines in Products.Acquired(new RailOutlines(cuts).Run(held.Conditions, (soffit, extrados)).Catch(Bedded).As())
                 from raised in held.Arch.Body.CrownRing.Traverse(height =>
                     from lifted in Products.Acquired(held.Line.Extrados(held.Conditions, held.Arch.Facing, held.Arch.Length, height))
                     from outer in lifted.Only
                     from keyed in Products.Acquired(new RailOutlines(Seq(cuts[middle], cuts[middle + 1]).Map(cut => new Line(cut.From, cut.Direction, height)))
                         .Run(held.Conditions, (soffit, outer))
                         .Catch(Bedded)
                         .As())
                     from stone in keyed.Only
                     select stone).As()
                 from extrusions in Products.Acquired(new ProfileExtrusion.Each(held.Arch.Span.Frame, held.Arch.Body.Depth)
                     .Run(held.Conditions, outlines.Values.Map((outline, index) => raised.Filter(_ => index == middle).IfNone(outline)).Strict()))
                 from breps in Products.Acquired(new BrepConversion { SplitKinkyFaces = true }.Each(held.Conditions, extrusions.Values.Map(static GeometryBase (extrusion) => extrusion).Strict()))
                 from converted in IO.lift(guard<Error>(breps.Refused.IsEmpty, () => Error.Many(breps.Refused.Map(static row => row.Error))).ToFin())
                 from appended in new BrepCombination.Appended().Run(held.Conditions, breps.Made.Bind(static row => row.Made.Values).Strict())
                 select new Shapes<GeometryBase>(appended.Values.Map(static GeometryBase (brep) => brep).Strict())).Bracket()));

    private static IO<Shapes<Curve>> Bedded(Error error)
        => IO.fail<Shapes<Curve>>(error.Filter<Fault<RhinoReason>>().Head switch {
            Fault<RhinoReason> { Subject: Line cut } missing when missing.Reason == RhinoReason.Missing => Fault.Of(ArchReason.BedOutside, cut, missing.Index, error),
            _ => error,
        });
}
