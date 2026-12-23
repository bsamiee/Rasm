using System.ComponentModel;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using Rasm.Skia.Editing.Values;

namespace Rasm.Imaging.Effects.Warping;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CornerPin([property: Description("Pulls these points out to the frame's corners")] bool Inverse = false) : IEffect<CornerPin> {
    private static readonly (UnitPoint TopLeft, UnitPoint TopRight, UnitPoint BottomRight, UnitPoint BottomLeft) s_frame = (
        UnitPoint.Start, new(Fraction.MaxValue, Fraction.MinValue), new(Fraction.MaxValue, Fraction.MaxValue), new(Fraction.MinValue, Fraction.MaxValue));

    public UnitPoint TopLeft { get; init; } = s_frame.TopLeft;
    public UnitPoint TopRight { get; init; } = s_frame.TopRight;
    public UnitPoint BottomRight { get; init; } = s_frame.BottomRight;
    public UnitPoint BottomLeft { get; init; } = s_frame.BottomLeft;
    public Resampling Resampling { get; init; } = Resampling.Default;

    public static CornerPin Default { get; } = new(Inverse: true) {
        TopLeft = new(Fraction.Clamped(0.055f), Fraction.MinValue),
        TopRight = new(Fraction.Clamped(0.945f), Fraction.MinValue),
    };

    public Fin<Option<EffectResult>> Pass(PixelPass input, EffectContext context)
        => from quad in FrameQuad.Validated(
               context.Extent.Point(TopLeft.Vector), context.Extent.Point(TopRight.Vector), context.Extent.Point(BottomRight.Vector), context.Extent.Point(BottomLeft.Vector))
           let pinned = ((TopLeft, TopRight, BottomRight, BottomLeft) == s_frame, Inverse) switch {
               (true, _) => Option<CoordinateMap.Planar>.None,
               (false, false) => Some(CoordinateMap.Planar.Pinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
               (false, true) => Some(CoordinateMap.Planar.Unpinned(quad, context.Extent, Resampling.Sampling, Resampling.Edges)),
           }
           select pinned.Map(EffectResult (map) => new EffectResult.Movement(map));
}
