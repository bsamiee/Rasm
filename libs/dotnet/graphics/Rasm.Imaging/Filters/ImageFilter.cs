using System.ComponentModel;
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
    [Description("Star a point in focus becomes as its light bends around the opening and all that stands in it")]
    public sealed record Diffraction(Cameras.Diffraction Star, Gamut Working) : PointSpread {
        [Description("Picture hung in the opening, by which light passes")] public Option<Picture> Opening { get; init; }
    }
    [Description("Light of a point out of focus, by the blur of red, green, blue and alpha in pixels")]
    public sealed record Bokeh(LensPupil Pupil, Vector4 Radii) : PointSpread {
        public LensGlass Glass { get; init; } = LensGlass.Default;

        [Description("Farthest of the four, with its side of the focus")]
        public float Widest => TensorPrimitives.MaxMagnitude([Radii.X, Radii.Y, Radii.Z, Radii.W]);
    }

    [Description("Most pixels between a point and where its light lands, across and down")]
    public Fin<int> Reach(PixelExtent frame)
        => this switch {
            Diffraction => int.Max(frame.ShortSide / 4, int.Min(frame.ShortSide, 128)) - 1,
            Bokeh bokeh => ImageFilter.TapsWithin(float.Abs(bokeh.Widest) * bokeh.Pupil.Reach).Map(static taps => taps / 2),
        };

    [Description("Where the light of one pixel lands. The frame is the whole picture, also where a part of it is drawn")]
    public Fin<Picture> Drawn(PixelExtent frame)
        => Reach(frame).Bind(static pixels => PixelExtent.Validated(2 * pixels + 1, 2 * pixels + 1)).Map(Picture (spread) => new Picture.Generated(spread, new PointSpreadPicture(this, frame)));

    public Fin<Picture> Convolved(Picture light, PixelExtent frame, WrapMode border) => Drawn(frame).Map(Picture (spread) => new Picture.Convolved(light, spread, border));
}

[Description("Light of one point of a picture, whose whole is as large as the frame")]
public sealed record PointSpreadPicture(PointSpread Function, PixelExtent Frame) : PictureGenerator;

public closed record ImageFilter {
    public sealed record Gaussian(double SigmaX, double SigmaY, WrapMode Border) : ImageFilter {
        public Gaussian(double sigma, WrapMode border) : this(sigma, sigma, border) { }
    }
    [Description("Weighs the neighbors of each pixel by taps held row by row. The pixel itself stands on column Width / 2 and row Height / 2")]
    public sealed record Correlation(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Crop(Rectangle Region) : ImageFilter;
    [Description("The picture at another size, averaged as light. An axis with fewer pixels than the picture has takes the first filter, one with more the second")]
    public sealed record Scale(PixelExtent Extent, Resampling Shrinking, Resampling Growing) : ImageFilter {
        public Scale(PixelExtent extent, Resampling filter) : this(extent, filter, filter) { }

        [Description("Part of the picture the whole result shows. All of it when empty")] public Option<Rectangle> Region { get; init; }
        [Description("Size of the whole result and the first pixel of this part in it, which holds the same pixels there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("What lies beyond the sides of that part")] public (WrapMode Across, WrapMode Down) Border { get; init; } = (WrapMode.Clamp, WrapMode.Clamp);
        [Description("Averages the four lanes apart, as light that covers nothing needs. Pictures of numbers always are")] public bool Apart { get; init; }
    }
    public sealed record Residual(Picture Reference, Picture Estimate) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    public sealed record Extremum(double Radius, ExtremumShape Shape) : ImageFilter;
    public sealed record Guided(Picture Guide, int Radius, float Tolerance, Gamut Working) : ImageFilter {
        [Description("Weight of a step in color beside a step in light, 0 for light alone")] public float Color { get; init; } = 1f;
        [Description("Light added before the guide is read in stops, 0 to read light as it is")] public float Black { get; init; }
        [Description("Averages the red channel alone")] public bool Scalar { get; init; }
        [Description("Pixels a side that share one average. Follows the radius when empty")] public Option<int> Downsample { get; init; }
        public Option<Picture> Weights { get; init; }
    }
    [Description("Taps on both sides of a pixel and on it that a radius reaches")]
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

    [Description("Reference for edges. Uses this picture when empty.")]
    public Option<string> Guide { get; init; }

    public ShortSideLength Radius { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(16d));

    [Description("Pixels a side that share one average. Follows the radius when empty")]
    public Option<int> Downsample { get; init; }
    [Range(float.Epsilon, 1f)] public float EdgeTolerance { get; init; } = 0.04f;
    [Description("Weight of a step in color beside a step in light. At 0 two colors of equal light run together")]
    [Range(0f, 4f)] public float Color { get; init; } = 1f;

    public EffectNeeds Needs => new() { Images = Guide.ToSeq() };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => Radius.Pixels(context.Canvas) switch {
            < 0.5d => Option<EffectResult>.None,
            var pixels =>
                from imported in Guide.Traverse(context.Image).As()
                let guide = imported.Map(frame => Picture.Of(frame, context.Encoding)).IfNone(input)
                let radius = int.CreateSaturating(double.Round(pixels, MidpointRounding.AwayFromZero))
                select Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.Guided(guide, radius, EdgeTolerance, context.Working) { Downsample = Downsample, Color = Color })),
        };
}
