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
        => IO.lift(arch.Line).Bind(IO<Seq<GeometryBase>> (ArchLine line) => arch.Form.Switch(
                (Conditions: conditions, Arch: arch, Line: line),
                profile: static IO<Seq<GeometryBase>> (held) => held.Line.Soffit(held.Conditions, held.Arch.Facing, held.Arch.Length).Map(static made => made.Geometry),
                body: static IO<Seq<GeometryBase>> (held) =>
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
                     from outlines in Products.Acquired(new RailOutlines(cuts).Run(held.Conditions, (soffit, extrados)).MapFail(Bedded))
                     from raised in held.Arch.Body.CrownRing.Traverse(K<IO, Curve> (double height) =>
                         Products.Acquired(held.Line.Extrados(held.Conditions, held.Arch.Facing, held.Arch.Length, height))
                             .Bind(static IO<Curve> (Shapes<Curve> lifted) => lifted.Only)
                             .Bind(IO<Shapes<Curve>> (Curve outer) => Products.Acquired(new RailOutlines(Seq(cuts[middle], cuts[middle + 1]).Map(Line (Line cut) => new(cut.From, cut.Direction, height)))
                                 .Run(held.Conditions, (soffit, outer))
                                 .MapFail(Bedded)))
                             .Bind(static IO<Curve> (Shapes<Curve> keyed) => keyed.Only)).As()
                     from extrusions in Products.Acquired(new ProfileExtrusion.Each(held.Arch.Span.Frame, held.Arch.Body.Depth)
                         .Run(held.Conditions, outlines.Values.Map((outline, index) => raised.Filter(_ => index == middle).IfNone(outline)).Strict()))
                     from breps in Products.Acquired(Products.Transfer(extrusions.Values.Map(extrusion =>
                         new BrepConversion { SplitKinkyFaces = true }.Run(held.Conditions, extrusion))))
                     from appended in new BrepCombination.Appended().Run(held.Conditions, breps.Bind(static made => made.Values).Strict())
                     select appended.Geometry).Bracket()))
            .Map(static pieces => new Shapes<GeometryBase>(pieces));

    private static Error Bedded(Error error)
        => error.Filter<Fault<RhinoReason>>().Head switch {
            Fault<RhinoReason> { Subject: Line cut } missing when missing.Reason == RhinoReason.Missing => Fault.Of(ArchReason.BedOutside, cut, missing.Index, error),
            _ => error,
        };
}
