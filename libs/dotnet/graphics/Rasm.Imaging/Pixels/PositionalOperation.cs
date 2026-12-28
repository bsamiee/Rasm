using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Pixels;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>]
public sealed partial class ChannelSource {
    public static readonly ChannelSource InputRed = new(0);
    public static readonly ChannelSource InputGreen = new(1);
    public static readonly ChannelSource InputBlue = new(2);
    public static readonly ChannelSource InputAlpha = new(3);
    public static readonly ChannelSource SourceRed = new(4);
    public static readonly ChannelSource SourceGreen = new(5);
    public static readonly ChannelSource SourceBlue = new(6);
    public static readonly ChannelSource SourceAlpha = new(7);
}

public closed record PullField {
    public sealed record Illumination(Projection.Rectilinear Lens, float Reach) : PullField;
    public sealed record Coverage(DistanceField Field, float Band) : PullField;
}

[Description("How far a difference is enlarged: by the whole number that brings its quantile nearest to a target, within two limits")]
public sealed record DifferenceGain(float Low, float High) {
    public float Target { get; init; }

    [Description("Least quantile the target is divided by")]
    public float Floor { get; init; }

    public static DifferenceGain Fixed(float gain) => new(gain, gain);

    [Description("The gain a difference is drawn with")]
    public float Of(PictureDifference measured)
        => float.Clamp(float.Max(measured.Quantile, Floor) switch {
            > 0f and var reach => float.Round(Target / reach, MidpointRounding.ToEven),
            _ => Target > 0f ? High : Low,
        }, Low, High);
}

public sealed record DifferenceAlpha(float Base, float Limit, float Slope) {
    public static DifferenceAlpha Opaque { get; } = new(1f, 1f, 0f);
}

[Description("Stripes drawn over a picture where its field reaches a level")]
public sealed record OverlayHatch(SignalLight Color, float From, float Pitch, float Opacity) {
    [Description("Angle of the hatch normal, clockwise from the right of the image")]
    public Angle Normal { get; init; } = Angle.FromDegrees(45d);
    [Description("Filled share of each repeat")]
    public Fraction Duty { get; init; } = Fraction.Half;
    [Description("Offset as a share of one repeat")]
    public Fraction Phase { get; init; }
    [Description("Filter width in output pixels, with zero for a hard edge")]
    public float FilterWidth { get; init; }
}

public closed record PositionalOperation {
    [Description("What a measurement finds between two pictures, enlarged around a gray")]
    public sealed record Difference(Measurement.Difference From, DifferenceGain Gain) : PositionalOperation {
        public float Midpoint { get; init; } = 0.5f;
        public DifferenceAlpha Alpha { get; init; } = DifferenceAlpha.Opaque;
    }
    [Description("Levels of a field drawn over the picture: lines at even steps, stripes from one level up, and the picture held back below another")]
    public sealed record Overlay(Picture Field, SignalLight Line, Gamut Working) : PositionalOperation {
        [Description("What of the field is its level")] public imaging_measure Of { get; init; } = imaging_measure.light;
        [Description("Value at level 0, from where levels count in stops. None takes the measure itself as the level")] public Option<float> Reference { get; init; }
        [Description("Level of the first line")] public float Origin { get; init; }
        [Description("Levels from line to line, 0 for the first alone")] public float Spacing { get; init; }
        [Description("Pixels across the first line")] public float OriginWidth { get; init; } = 1f;
        [Description("Pixels across the others")] public float LineWidth { get; init; } = 1f;
        [Description("Ink of the lines above the first. None takes that of the first and of those below it")] public Option<SignalLight> Above { get; init; }
        public float LineOpacity { get; init; } = 1f;
        [Description("Level from which the picture stays as it is")] public float KeptFrom { get; init; } = float.PositiveInfinity;
        [Description("Color the picture keeps below that level")] public float Saturation { get; init; } = 1f;
        [Description("Light it keeps there")] public float Dim { get; init; } = 1f;
        public Option<OverlayHatch> Hatch { get; init; }
    }
    public sealed record Pull(SignalLight Color, PullField Field, float Highlights) : PositionalOperation;
    public sealed record Matte(Picture Table) : PositionalOperation {
        public static Fin<Picture> Of(Picture ids, Map<ushort, Vector3> colors)
            => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(Picture (size) => {
                Vector4[] entries = new Vector4[size.Width * size.Height];
                foreach ((ushort id, Vector3 color) in colors) entries[id] = new Vector4(color, 1f);
                return new Picture.Positional(ids, new Matte(Picture.Of(new PixelFrame(default, size, size, new PixelContent.Values(), entries))));
            });
    }
    public sealed record ChromaKey(SignalLight Screen, Gamut Working) : PositionalOperation {
        [Description("Turns of hue around the screen's that go in full")] public float Width { get; init; } = 0.22f;
        [Description("Turns of hue on each side over which the key fades")] public float Softness { get; init; } = 0.12f;
        [Description("Chroma below which a color stays and above which hue alone decides")] public LevelRange Chroma { get; init; } = new(0.005f, 0.2f);
        [Description("Share of the screen's color taken out of what it lit")] public float Spill { get; init; } = 0.5f;
        [Description("Turns of hue beyond the key that count as lit by the screen")] public float SpillWidth { get; init; } = 0.08f;
        [Description("Turns of hue on each side over which that fades beyond the key")] public float SpillSoftness { get; init; } = 0.12f;
    }
    public sealed record ThresholdMatte(Vector4 Foreground, Vector4 Background, float Threshold, float Softness, Gamut Working) : PositionalOperation;
    public sealed record ColorFill(Vector4 Color, BlendingMode Mode, BlendingSpace Space, uint Seed = 0u) : PositionalOperation;
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record PictureGrain(FilmStock Stock, UnitsNet.Length Pixel, Vector3 Amount, float Chroma, HashSeed Seed) : PositionalOperation {
        public Option<Picture> Scan { get; init; }
        public Point Origin { get; init; }
    }
    public sealed record PictureDamage(FilmStock Stock, FilmWear Wear, FilmFrame Frame, PixelExtent Extent, HashSeed Seed) : PositionalOperation {
        public Point Origin { get; init; }
    }
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record FlickerGain(Picture Stops) : PositionalOperation;
    public sealed record Channels(Picture Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    [Description("Color held with its alpha another way, whatever the picture says of it")]
    public sealed record Alpha(AlphaConvention Convention) : PositionalOperation;
    public sealed record EdgeSource(EdgeChannel Channel, Gamut Working) : PositionalOperation;
    public sealed record Reciprocal : PositionalOperation;
}
