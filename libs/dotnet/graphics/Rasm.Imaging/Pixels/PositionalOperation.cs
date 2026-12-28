using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Shading;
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
    public sealed record PhotonNoise(float Shot, float Read, Vector4 Mix, Gamut Working, HashSeed Seed, float Size, float Row, PointScatter Hot) : PositionalOperation {
        public Option<HotPixelResponse> Response { get; init; }
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record PictureGrain(FilmStock Stock, UnitsNet.Length Pixel, Vector3 Amount, float Chroma, HashSeed Seed) : PositionalOperation {
        public Option<PixelPass> Scan { get; init; }
        public Point Origin { get; init; }
    }
    public sealed record PictureDamage(FilmStock Stock, FilmWear Wear, FilmFrame Frame, PixelExtent Extent) : PositionalOperation {
        public Point Origin { get; init; }
    }
    public sealed record BrightPass(float Threshold, float Knee) : PositionalOperation;
    public sealed record FlickerGain(PixelPass Stops) : PositionalOperation;
    public sealed record Channels(PixelPass Source, ChannelSource Red, ChannelSource Green, ChannelSource Blue, ChannelSource Alpha) : PositionalOperation;
    public sealed record Opaque : PositionalOperation;
    public sealed record Unpremultiply : PositionalOperation;
    public sealed record Premultiply : PositionalOperation;
    public sealed record EdgeSource(Filtering.EdgeSource Source) : PositionalOperation;
    public sealed record BokehDepth(LensFocus Focus, Projection Lens, double Cap, VaryingNumber Scale) : PositionalOperation {
        [Description("Camera-space normal of the plane that is sharp, through the focus distance on the optical axis")]
        public Option<Vector3> FocusNormal { get; init; }
        [Description("Distances before and behind the focus that stay sharp")]
        public (UnitsNet.Length Before, UnitsNet.Length Behind) Zone { get; init; }
        [Description("Factors on the blur in front of the focus and behind it")]
        public Vector2 Strength { get; init; } = Vector2.One;
        [Description("One over the distance by which the sharp surface comes closer toward a corner")]
        public float Curvature { get; init; }

        public Lens_focus Optics {
            get {
                Lens_focus straight = Focus.Optics(Lens) with { curvature = Curvature };
                return FocusNormal.Fold(straight, static (held, normal) => held with {
                    tilt = new Vector2(CameraTypes.lens_tilt(held, normal.X, normal.Z), CameraTypes.lens_tilt(held, normal.Y, normal.Z)),
                });
            }
        }
    }
    public sealed record Reciprocal : PositionalOperation;
    public sealed record Halftone(Print_process Process, Vector2 Corner, int Rounds) : PositionalOperation;
}
