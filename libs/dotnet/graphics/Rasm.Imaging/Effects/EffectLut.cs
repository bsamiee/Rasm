using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Color;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record EffectLut(int Size = 33, [property: Range(-24f, 16f)] float Low = -10f, [property: Range(1f, 40f)] float Span = 20f)
    : IDomains<EffectLut> {
    public static Seq<DomainRule<EffectLut>> Domains { get; } = [
        DomainRule.Of(static (EffectLut lut) => lut.Size, static lut => Scale.Count.Within(2d, lut.MaximumEdge)),
        DomainRule.Of(static (EffectLut lut) => lut.Gamut, static _ => Gamut.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Transfer, static _ => Transfer.Known),
        DomainRule.Of(static (EffectLut lut) => lut.Format, static _ => toSeq(LutFormat.Items).Filter(static format => format.WritesShapedLattice).Strict()),
    ];

    private Option<PixelExtent> Canvas { get; init; }

    private double MaximumEdge => double.Floor(double.Cbrt(Canvas.Map(static canvas => canvas.Width * canvas.Height).IfNone(PixelExtent.MaximumPixels)));

    public EffectLut BoundedBy(PixelExtent canvas) => this with { Canvas = canvas };

    public Gamut Gamut { get; init; } = Gamut.StandardRgb;
    public Transfer Transfer { get; init; } = new Transfer.Linear();
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public ColorEncoding Target => new(Gamut, Transfer);

    public LutSpace Space(Gamut working) => LutSpace.Of(working, LogCurve.Allocation(Low, Low + Span, float.Exp2(Low)));

    public IO<ColorTransform> Baked(EffectGraph graph, IRenderer renderer)
        => Space(graph.Start.Working).Baked(renderer, Size, graph.Colored, graph.Start.Working, Target);
}
