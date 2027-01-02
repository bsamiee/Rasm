using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PointSpread {
    public sealed record Diffraction(Cameras.Diffraction Star, Gamut Working) : PointSpread {
        public Option<Picture> Opening { get; init; }
    }

    public sealed record Bokeh(LensPupil Pupil, Vector4 Radii) : PointSpread {
        public LensGlass Glass { get; init; } = LensGlass.Default;

        public float Widest => TensorPrimitives.MaxMagnitude([Radii.X, Radii.Y, Radii.Z, Radii.W]);
    }

    public Fin<int> Reach(PixelExtent frame)
        => this switch {
            Diffraction => int.Max(frame.ShortSide / 4, int.Min(frame.ShortSide, 128)) - 1,
            Bokeh bokeh => ImageFilter.TapsWithin(float.Abs(bokeh.Widest) * bokeh.Pupil.Reach).Map(static taps => taps / 2),
        };

    public Fin<Picture> Drawn(PixelExtent frame)
        => Reach(frame).Bind(static pixels => PixelExtent.Validated(2 * pixels + 1, 2 * pixels + 1)).Map(Picture (spread) => new Picture.Generated(spread, new PointSpreadPicture(this, frame)));

    public Fin<Picture> Convolved(Picture light, PixelExtent frame, WrapMode border) => Drawn(frame).Map(Picture (spread) => new Picture.Convolved(light, spread, border));
}

public sealed record PointSpreadPicture(PointSpread Function, PixelExtent Frame) : PictureGenerator;

public closed record ImageFilter {
    public sealed record Gaussian(double SigmaX, double SigmaY, WrapMode Border) : ImageFilter {
        public Gaussian(double sigma, WrapMode border) : this(sigma, sigma, border) { }
    }

    public sealed record Correlation(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Crop(Rectangle Region) : ImageFilter;

    public sealed record Scale(PixelExtent Extent, Resampling Shrinking, Resampling Growing) : ImageFilter {
        public Scale(PixelExtent extent, Resampling filter) : this(extent, filter, filter) { }

        public Option<Rectangle> Region { get; init; }
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        public (WrapMode Across, WrapMode Down) Border { get; init; } = (WrapMode.Clamp, WrapMode.Clamp);
        public bool Apart { get; init; }
    }

    public sealed record Residual(Picture Reference, Picture Estimate) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    public sealed record Extremum(double Radius, ExtremumShape Shape) : ImageFilter;

    public sealed record Guided(Picture Guide, int Radius, float Tolerance, Gamut Working) : ImageFilter {
        public float Color { get; init; } = 1f;
        public float Black { get; init; }
        public bool Scalar { get; init; }
        public Option<int> Downsample { get; init; }
        public Option<Picture> Weights { get; init; }
    }

    internal static Fin<int> TapsWithin(double radius)
        => Fault.Unless(radius >= 0d && radius <= (System.Array.MaxLength - 1) / 2, ImagingReason.Range, radius).Map(_ => 2 * (int)double.Ceiling(radius) + 1);
}

[SmartEnum]
public sealed partial class ExtremumShape {
    public static readonly ExtremumShape Row = new();
    public static readonly ExtremumShape Column = new();
    public static readonly ExtremumShape Square = new();
    public static readonly ExtremumShape Octagon = new();
}

public sealed record GuidedFilter : IEffect<GuidedFilter>, IDomains<GuidedFilter> {
    public static GuidedFilter Default { get; } = new();
    public static Seq<DomainRule<GuidedFilter>> Domains { get; } = [DomainRule.Of(static (GuidedFilter state) => state.Guide, static _ => EffectFiles.Picture)];

    public Option<string> Guide { get; init; }
    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));
    public Option<int> Downsample { get; init; }

    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;

    [Range(0f, 4f)] public float Color { get; init; } = 1f;

    public EffectNeeds Needs => new() { Images = Guide.ToSeq() };

    public Option<EffectReach> Reach(EffectContext context)
        => Filter(context, new Picture.Frame()) is { Radius: > 0 } filter ? context.Reach(filter) : new EffectReach(0);

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Filter(context, input) is { Radius: > 0 } filter
            ? Guide.Traverse(context.Fitted).As().Map(guide => Some<EffectResult>(new Picture.Filtered(input, filter with { Guide = guide.IfNone(input) })))
            : Option<EffectResult>.None;

    private ImageFilter.Guided Filter(EffectContext context, Picture guide)
        => new(guide, int.CreateSaturating(double.Round(Radius.Pixels(context.Canvas), MidpointRounding.AwayFromZero)), EdgeTolerance, context.Working) {
            Downsample = Downsample, Color = Color,
        };
}
