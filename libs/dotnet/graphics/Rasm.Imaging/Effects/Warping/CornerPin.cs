using System.ComponentModel;
using System.Numerics;
using Rasm.Imaging.Effects.Parameters;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.UI.Editing.Values;

namespace Rasm.Imaging.Effects.Warping;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CornerPin([property: Description("Pulls these points out to the frame's corners")] bool Inverse = false) : IEffect<CornerPin> {
    public UnitPoint TopLeft { get; init; } = UnitPoint.Start;
    public UnitPoint TopRight { get; init; } = new(Fraction.MaxValue, Fraction.MinValue);
    public UnitPoint BottomRight { get; init; } = new(Fraction.MaxValue, Fraction.MaxValue);
    public UnitPoint BottomLeft { get; init; } = new(Fraction.MinValue, Fraction.MaxValue);
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CornerPin Default { get; } = new();

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context)
        => from quad in FrameQuad.Validated(
               context.Extent.Point(TopLeft.Vector), context.Extent.Point(TopRight.Vector), context.Extent.Point(BottomRight.Vector), context.Extent.Point(BottomLeft.Vector))
           let pinned = ((TopLeft, TopRight, BottomRight, BottomLeft) == (Default.TopLeft, Default.TopRight, Default.BottomRight, Default.BottomLeft), Inverse) switch {
               (true, _) => Option<CoordinateMap.Planar>.None,
               (false, false) => Some(CoordinateMap.Planar.Pinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
               (false, true) => Some(new CoordinateMap.Planar(
                   Matrix4x4.CreateScale(1f / context.Extent.Width, 1f / context.Extent.Height, 1f) * quad.Homography, Resampling.Sampling, Resampling.Edges)),
           }
           select pinned.Map(input.Through);
}
