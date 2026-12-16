using Arches.Masonry;
using Rasm.Geometry;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Curves;

namespace Arches.Profiles;

// --- [MODELS] --------------------------------------------------------------------------

internal closed record ArchLine {
    public sealed record Struck(ArcChain Line, ArcChain Enclosure) : ArchLine;

    public sealed record Conic(Func<Conditions, Plane, double, IO<Shapes<Curve>>> Drawn) : ArchLine;

    // --- [CURVES]

    public IO<Shapes<Curve>> Soffit(Conditions conditions, Plane frame, double span)
        => this switch {
            Struck { Line: var line } => Placed(conditions, frame, span, Whole(line)),
            Conic { Drawn: var drawn } => drawn(conditions, frame, span),
        };

    public IO<Shapes<Curve>> Bedding(Conditions conditions, Plane frame, double span)
        => this switch {
            Struck { Enclosure: var enclosure } => Placed(conditions, frame, span, Whole(enclosure)),
            Conic => Soffit(conditions, frame, span),
        };

    public IO<Shapes<Curve>> Extrados(Conditions conditions, Plane frame, double span, double height)
        => this switch {
            Struck { Enclosure: var enclosure } => Placed(conditions, frame, span, Whole(enclosure).Bind(whole => Thickened(whole, height, span))),
            Conic { Drawn: var drawn } =>
                (from line in Products.Acquired(drawn(conditions, frame, span))
                 from only in line.Only
                 from offset in new CurveOffset.InPlane(frame, new OffsetReach.Distance(height)) { Corners = CurveOffsetCornerStyle.None }.Run(conditions, only)
                 select (Shapes<Curve>)offset).Bracket(),
        };

    public Fin<Unit> Fits(double span, ArchBody body)
        => this switch {
            Struck { Enclosure: var enclosure } =>
                Whole(enclosure).Bind(whole => body.Ring.Cons(body.CrownRing.ToSeq()).Traverse(height => Thickened(whole, height, span)).As()).Map(static _ => unit),
            Conic => unit,
        };

    // --- [CHAINS]

    private static Fin<ArcChain> Whole(ArcChain half) => half.Joined(half.Mirrored(System.Numerics.Complex.Zero, System.Numerics.Complex.ImaginaryOne).Reversed());

    private static Fin<ArcChain> Thickened(ArcChain chain, double height, double span)
        => chain.Offset(height / span, ArcCorner.Round).MapFail(inner => Fault.Of(ArchReason.RingThick, (height, span), inner: inner));

    private static IO<Shapes<Curve>> Placed(Conditions conditions, Plane frame, double span, Fin<ArcChain> chain)
        => IO.lift(chain).Bind(held => new CurveForm.Arcs(held) { Scale = span }.Run(conditions, frame));
}
