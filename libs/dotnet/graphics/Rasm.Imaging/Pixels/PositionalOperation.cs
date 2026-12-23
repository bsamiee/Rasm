using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Tone;
using Rasm.Skia.Editing.Values;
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

public closed record DifferenceGain {
    public sealed record Fixed(float Gain) : DifferenceGain;
    public sealed record Scaled(
        float Target, float Low, float High, float Quantile, float Floor = 0f,
        Option<ShortSideLength> Window = default, Option<PixelExtent> Analysis = default, Option<UnitRect> Interior = default) : DifferenceGain;
}

public sealed record DifferenceAlpha(float Base, float Limit, float Slope) {
    public static DifferenceAlpha Opaque { get; } = new(1f, 1f, 0f);
}

public sealed record HatchGeometry {
    public static HatchGeometry Default { get; } = new();
    [Description("Angle of the hatch normal, clockwise from the right of the image")]
    public Angle Normal { get; init; } = Angle.FromDegrees(45d);
    [Description("Filled share of each repeat")]
    public Fraction Duty { get; init; } = Fraction.Half;
    [Description("Offset as a share of one repeat")]
    public Fraction Phase { get; init; }
    [Description("Filter width in output pixels, with zero for a hard edge")]
    public float FilterWidth { get; init; }
}

public sealed record IsolationHatch(SignalLight Color, float Pitch, float Opacity) {
    public HatchGeometry Geometry { get; init; } = HatchGeometry.Default;
}

public sealed record HotPixelResponse(
    [property: Description("Relative frequencies of red, green, blue, and neutral defects")] Vector4 Weights,
    [property: Description("Share of response in the other channels of a colored defect")] Fraction Crosstalk,
    [property: Description("Share of the defect radius that fades")] Fraction Softness);

public closed record PositionalOperation {
    public sealed record Difference(PixelPass Reference, DifferenceGain Gain, float Midpoint = 0.5f, Option<DifferenceAlpha> Alpha = default) : PositionalOperation;
    public sealed record Contours(
        PixelPass Light, Gamut Working, SignalLight Above, SignalLight Below, SignalLight Burn, float Step, float Saturation, float Dim,
        float LineWidth, float ZeroWidth, float LineOpacity, float HatchPitch, float BurnOpacity, Option<float> BurnStops = default) : PositionalOperation {
        public float ReferenceLight { get; init; } = Metering.MiddleGray;
        public HatchGeometry Hatch { get; init; } = HatchGeometry.Default;
    }
    public sealed record Isolation(
        PixelPass Mask, Gamut Working, SignalLight Outline, float Saturation, float Dim,
        float LineWidth, float OutlineOpacity, Option<IsolationHatch> Hatch = default) : PositionalOperation {
        public Fraction Boundary { get; init; } = Fraction.Half;
    }
    public sealed record Pull(SignalLight Color, PullField Field, float Highlights) : PositionalOperation;
    public sealed record Matte(PixelPass Table) : PositionalOperation {
        public static Fin<PixelPass> Of(PixelPass ids, Map<ushort, Vector3> colors)
            => PixelExtent.Validated(1 << 8, colors.Max.Map(static last => last.Key >> 8).IfNone(0) + 1).Map(PixelPass (size) => {
                Vector4[] entries = new Vector4[size.Width * size.Height];
                foreach ((ushort id, Vector3 color) in colors) entries[id] = new Vector4(color, 1f);
                return new PixelPass.Positional(ids, new Matte(PixelPass.Of(new PixelFrame(default, size, size, new PixelContent.Values(), entries))));
            });
    }
    public sealed record WorldPosition(Camera Camera, Matrix4x4 Axes) : PositionalOperation;
    public sealed record PhotonNoise(float Shot, float Read, Vector4 Mix, Gamut Working, HashSeed Seed, float Size, float Row, PointScatter Hot) : PositionalOperation {
        public Option<HotPixelResponse> Response { get; init; }
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record Grain(
        Option<PixelPass> Draws, Vector3 Sizes, HashSeed Seed, Vector4 Mix, Gamut Working,
        (float Shadows, float Midtones, float Highlights) Weights, Vector2 Slopes, float Onset) : PositionalOperation {
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record DamageMarks(
        SpotMarks Specks, SpotMarks Dirt, SpotMarks Blotches, FilmMark Scratches, float ScratchCount,
        float ScratchWidth, float ScratchDrift, float Wander, float Run, float Opacity,
        FilmMark Hairs, float HairCount, float HairWidth, float HairLength, float HairCurl, float HairDrift, Octaves CurlOctaves, float Gate) : PositionalOperation {
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record FlickerGain(float Depth, float Position, Octaves Flutter, HashSeed Seed) : PositionalOperation;
    public sealed record VideoNoise(float Length, int Lines, float Luma, float Chroma, float Link, HashSeed Seed) : PositionalOperation;
    public sealed record Raster(int Lines, bool Interlaced, long Count, Vector2 Beam, PhosphorMask Mask, double Pitch, float Strength,
        double Depth, float Fade, float Sweep, Vector3 Misalignment) : PositionalOperation;
    public sealed record Snow(int Lines, double Length, float Amount, VaryingNumber Density, float Hum,
        double HumPhase, Vector3 Luma, HashSeed Seed, float Start = 0f) : PositionalOperation;
    public sealed record CrossColor(PixelPass Lowpass, TelevisionSystem Standard, int Lines, long Count, float Amount) : PositionalOperation;
    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    public sealed record Opaque : PositionalOperation;
    public sealed record Unpremultiply : PositionalOperation;
    public sealed record Premultiply : PositionalOperation;
    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(double FocusDistance, double Cap, VaryingNumber Scale) : PositionalOperation {
        public BokehDepth(LensFocus focus, Projection.Rectilinear lens, double cap, VaryingNumber scale)
            : this((double)focus.FocusDistance.Meters, cap, scale with {
                Value = (float)(scale.Value * ((double)focus.FocalLength.Meters / ((double)focus.FocusDistance.Meters - (double)focus.FocalLength.Meters)
                    * lens.Extent.ShortSide / (2d * float.Min(lens.Window.Size.X, lens.Window.Size.Y)) / focus.FNumber)),
            }) { }
    }
    public sealed record Reciprocal : PositionalOperation;
}
