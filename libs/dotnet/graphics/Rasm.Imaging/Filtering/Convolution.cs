using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Procedural;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Filtering;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ImageFilter {
    public sealed record Gaussian(double SigmaX, double SigmaY, WrapMode Border) : ImageFilter {
        public Gaussian(double sigma, WrapMode border) : this(sigma, sigma, border) { }
    }
    public sealed record Separable(ImmutableArray<double> Row, ImmutableArray<double> Column, WrapMode Border) : ImageFilter;
    public sealed record Correlation(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Box(int Width, int Height) : ImageFilter;
    public sealed record Integral(bool Squares) : ImageFilter;
    public sealed record Laplacian : ImageFilter;
    public sealed record Slopes(float Reach = 1f) : ImageFilter;
    public sealed record AdaptiveSharpen(float Amount, float Radius, float Onset, float Ceiling, Gamut Working) : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Crop(Rectangle Region) : ImageFilter;
    public sealed record Scale(PixelExtent Extent, Sampling Sampling) : ImageFilter;
    public sealed record Residual(PixelPass Reference, PixelPass Estimate) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record RowMinimum : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    public sealed record Bloom(int Levels, float Core = 1f, float Falloff = 0f) : ImageFilter {
        internal const int InitialOutlierSuppressionLevels = 1;

        public Vector3 Tint { get; init; } = Vector3.One;
        public float OutermostWeight { get; init; } = 1f;
        public int OutlierSuppressionLevels { get; init; } = InitialOutlierSuppressionLevels;
    }
    public sealed record Ghosts(PixelPass Wide, int Count, float First, float Last, float Modulation, float Shift) : ImageFilter;
    public sealed record BokehGather(
        Iris Iris, double Fringe, PixelPass Radius, double Smoothing, double Cap, Option<Vector4> ChannelScale = default,
        float CatEye = 0f, float Swirl = 0f, float Highlights = 0f, Option<PixelPass> Depth = default) : ImageFilter {
        public WrapMode Border { get; init; } = WrapMode.Clamp;
    }
    public sealed record Film(PixelPass Table, Tone.FilmFrame Frame, PixelExtent Extent) : ImageFilter {
        public bool Printed { get; init; }
        public float Enlargement { get; init; } = 1f;
        public Point Origin { get; init; }
        public Tone.FilmExposureSource Exposure { get; init; } = new Tone.FilmExposureSource.Scene();
        public ColorEncoding Output { get; init; } = ColorMetadata.LinearSrgb.Encoding;
    }
    public sealed record FilmDamage(Tone.FilmStock Stock, Tone.FilmWear Wear, Tone.FilmFrame Frame, PixelExtent Extent) : ImageFilter {
        public Point Origin { get; init; }
    }
    public sealed record FilmGate(Tone.FilmGate Gate, Tone.FilmWear Wear, Tone.FilmFrame Frame, PixelExtent Extent) : ImageFilter {
        public Point Origin { get; init; }
    }
    public sealed record LightLeak(Seq<Tone.FilmLeak> Leaks, Tone.FilmFrame Frame, PixelExtent Extent) : ImageFilter {
        public Point Origin { get; init; }
    }
    public sealed record LocalTone(Seq<float> Gains, Gamut Working) : ImageFilter {
        public LevelRange Range { get; init; } = new(-9f, 6f);
        public Vector2 Contrast { get; init; } = Vector2.One;
        public Vector2 Lift { get; init; }
        public Vector2 Detail { get; init; } = Vector2.One;
        public float Reach { get; init; } = 2f;
        public float Edge { get; init; } = 1f;
        public float Noise { get; init; } = 0.02f;
        public float Pivot { get; init; } = Tone.Metering.MiddleGray;
        [Description("Halvings of the picture whose averages decide the tone of an area, 0 for each pixel alone. Follows the size of the picture when empty")]
        public Option<int> Base { get; init; }
        public Option<ToneEqualization> Equalization { get; init; }
        public Option<HazeRemoval> Haze { get; init; }
    }
    public sealed record Extremum(double Radius, ExtremumShape Shape) : ImageFilter;
    public sealed record NoiseReduction(float Luminance, float Chroma, int Levels, Option<(float Shot, float Read)> Profile = default) : ImageFilter {
        public float SmoothShare { get; init; } = 0.25f;
        public float Clipping { get; init; } = float.PositiveInfinity;
    }
    public sealed record DefectRepair(DefectBounds Bounds, float Threshold, Gamut Working) : ImageFilter {
        public float Softness { get; init; } = 0.25f;
        public float Isolation { get; init; } = 6f;
        public float Reach { get; init; } = 20f;
        public float Dark { get; init; } = 1f;
        public float Bright { get; init; } = 1f;
        public double Growth { get; init; } = 2d;
        [Description("Without a donor of its own, a defect between two frames takes them")] public HoleFilling Filling { get; init; } = new();
    }
    public sealed record Repair(PixelPass Holes, HoleFilling Filling) : ImageFilter;
    public sealed record FringeRemoval(float Radius, float Contrast, float Amount, float Hue, float HueWidth, Gamut Working) : ImageFilter;
    public sealed record FlickerRemoval(PixelPass Levels, PixelPass Steady, float Amount, float Limit) : ImageFilter;
    public sealed record Foreground(PixelPass Matte, float Smoothness = 0.005f, float EdgeWeight = 0.1f, int Sweeps = 3) : ImageFilter;
    public sealed record KuwaharaSectors(
        VaryingNumber Radius, double Uniformity, float Sharpness, float Eccentricity, float Impasto, Option<KuwaharaFinish> Finish = default) : ImageFilter;
    public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;
    public sealed record Canny(float Low = 0.05f, float High = 0.1f, Option<float> Sigma = default, Option<int> HysteresisPasses = default, bool Perceptual = false) : ImageFilter {
        public const int MostHysteresisPasses = 20;
        public const float GreatestSigma = 16f;
    }
    public sealed record Lines(
        float Threshold, VaryingNumber Width, SignalLight Line, SignalLight Under, float Floor, float WidthByStrength = 0f,
        Option<PixelPass> Strength = default, Option<PixelPass> Underlay = default) : ImageFilter;
    public sealed record CoherentLines(float Width, float Threshold, float Softness, float Coherence, Vector4 Ink, Vector4 Paper, double Smoothing = 1.5d) : ImageFilter {
        [Description("Light below which the paper fills with ink, 0 for lines alone")][Range(0d, 65504d)] public float Fill { get; init; }
    }
    public sealed record EdgeMatte(PositionalOperation.ThresholdMatte Matte, [property: Description("Pixels each way over which the slope of light is measured")] float Reach = 1f) : ImageFilter;
    public sealed record Hatched(Seq<Hatch_layer> Layers, Vector4 Ink, Vector4 Paper, Gamut Working) : ImageFilter {
        [Description("Direction of the hand")] public Angle Hand { get; init; } = Angle.FromDegrees(45d);
        [Description("Share in which strokes turn along the form")][Range(0f, 1f)] public float Following { get; init; } = 1f;
        [Description("Pixels over which the form is averaged")] public double Smoothing { get; init; } = 1.5d;
        [Description("Normals, positions, drawn strokes or other pictures rows follow together, in place of the picture itself")] public Seq<(Structure_source Kind, PixelPass Picture)> Guides { get; init; }
        [Description("Share in which widths are set so that all layers lay as much ink as the picture is dark")][Range(0f, 1f)] public float Toning { get; init; }
        [Description("Relief that moves the rows, and the pixels they move for its full slope")] public Option<(Hatch_relief Kind, PixelPass Picture, float Bend)> Relief { get; init; }
        public uint Seed { get; init; }
    }
    public sealed record Stippled(int Dots, float LeastRadius, float GreatestRadius, Vector4 Ink, Vector4 Paper, Gamut Working) : ImageFilter {
        [Description("Moves of every dot toward the center of the darkness it stands for")][Range(0, 64)] public int Rounds { get; init; } = 12;
        [Range(0f, 1f)] public float Jitter { get; init; } = 0.7f;
        [Description("Share of the way each move goes")][Range(0f, 1f)] public float Relaxation { get; init; } = 0.85f;
        [Description("Exponent on darkness. Above 1 gathers dots in the shadows")][Range(0f, 16f)] public float Power { get; init; } = 1f;
        [Description("Share of the greatest dot under which dots fade out")][Range(0f, 1f)] public float Faint { get; init; } = 0.12f;
        public uint Seed { get; init; }
    }
    public sealed record Watercolor(PixelPass Paper) : ImageFilter {
        [Description("Region of each pixel as a whole number. Paint stays inside its region")] public Option<PixelPass> Regions { get; init; }
        [Description("Steps the water runs. What still floats then settles where it is")][Range(0, 512)] public int Steps { get; init; } = 96;
        [Description("Water laid with the paint, in depths of a usual wash")][Range(0f, 8f)] public float Water { get; init; } = 0.6f;
        [Description("Share by which the water varies from place to place, whose fronts leave backruns")][Range(0f, 1f)] public float Unevenness { get; init; } = 0.5f;
        [Description("Pixels between pools of the water")] public float Wavelength { get; init; } = 60f;
        [Description("Share of the pigment the paper takes at once")][Range(0f, 1f)] public float Staining { get; init; } = 0.6f;
        [Range(0f, 0.25f)] public float Flow { get; init; } = 0.22f;
        [Range(0f, 0.25f)] public float Spreading { get; init; } = 0.05f;
        [Description("Height of the paper, in depths of a usual wash")][Range(0f, 1f)] public float Relief { get; init; } = 0.07f;
        [Description("Water lost everywhere in one step")][Range(0f, 1f)] public float Drying { get; init; } = 0.004f;
        [Description("Water lost besides where a wash ends, which draws pigment to a dark edge")][Range(0f, 1f)] public float Rim { get; init; } = 0.08f;
        [Range(0f, 1f)] public float Settling { get; init; } = 0.012f;
        [Description("Share by which more settles in the valleys of the paper")][Range(0f, 1f)] public float Granulation { get; init; } = 1f;
        [Description("Change of density between neighbors, as a share of their density, at which a wash ends")][Range(0.01f, 16f)] public float Ending { get; init; } = 0.25f;
        [Description("Density under which the paper stays dry")][Range(0f, 1f)] public float Bare { get; init; } = 0.07f;
        public float PaperRepeat { get; init; } = 1f;
        public Angle PaperTurn { get; init; } = Angle.Zero;
        [Description("Linear reflectance of the unpainted paper")] public Vector3 PaperWhite { get; init; } = Vector3.One;
        [Description("Pigment scattering at unit absorption density")][Range(0f, 8f)] public float Scattering { get; init; }
        public uint Seed { get; init; }
    }
    public sealed record Outlines(PixelPass Depth, Seq<ContourLine> Strokes, SignalLight Paper) : ImageFilter;
    public sealed record Guided(PixelPass Guide, int Radius, float Tolerance, Gamut Working) : ImageFilter {
        [Description("Weight of a step in color beside a step in light, 0 for light alone")] public float Color { get; init; } = 1f;
        [Description("Light added before the guide is read in stops, 0 to read light as it is")] public float Black { get; init; }
        [Description("Averages the red channel alone")] public bool Scalar { get; init; }
        [Description("Pixels a side that share one average. Follows the radius when empty")] public Option<int> Downsample { get; init; }
        public Option<PixelPass> Weights { get; init; }
    }
}

public sealed record ToneEqualization(
    int Columns, int Rows,
    [property: Description("Stops around middle gray the histogram covers")] LevelRange Range,
    [property: Description("Greatest gain in contrast")] float Limit,
    [property: Description("Share of the equalized level taken")] float Amount);

public sealed record HazeRemoval(float Strength, Option<Vector3> Air = default) {
    public float MinimumTransmission { get; init; } = 0.1f;
    public float AirTolerance { get; init; } = 0.25f;
    [Description("Share of the light that comes from the air, where the picture alone does not have to tell")]
    public Option<PixelPass> Veil { get; init; }
    [Description("Halvings of the picture over which like light shares one haze, 0 to take a given veil as it is. Follows the size of the picture when empty")]
    public Option<int> VeilLevel { get; init; }
    public float VeilPower { get; init; } = 4f;
public sealed record HoleFilling {
    [Description("Up to two pictures a hole is filled from, each pixel taking the one it trusts more. The light around the hole where there is none")]
    public Seq<RepairDonor> Donors { get; init; }
    public RepairStage Stage { get; init; } = RepairStage.Density;
    [Description("Light below which grain no longer shrinks with the light")] public float Black { get; init; } = 0.002f;
    [Description("Nearest keeps grain whole. The others place a donor between pixels and soften its grain")] public Sampling Sampling { get; init; } = Sampling.Nearest;
}

public sealed record RepairDonor(PixelPass Picture, [property: Description("The same thing at another moment, in place of something else that looks alike")] bool Recorded) {
    [Description("Pixels right and down from a hole to what fills it")] public Vector2 Offset { get; init; }
    [Description("Vectors from each pixel to its place in the picture, how they read, and the seconds along them")]
    public Option<(PixelPass Vectors, motion_field Field, float Seconds)> Motion { get; init; }
}

[SmartEnum]
public sealed partial class RepairStage {
    [Description("Noise of the electronics, as strong in shadow as in light")] public static readonly RepairStage Light = new();
    [Description("Grain of counted light, even in the square root")] public static readonly RepairStage Photons = new();
    [Description("Grain of film and texture of a surface, which are shares of the light")] public static readonly RepairStage Density = new();
}

    public float Spread { get; init; } = 0.07f;
    public float Selectivity { get; init; } = 1f;
    public float Smoothness { get; init; } = 0.1f;
    public float Clipping { get; init; } = float.PositiveInfinity;
}

public closed record DefectBounds {
    [Description("Defects narrower than twice the radius, in one picture")]
    public sealed record Small(double Radius) : DefectBounds;

    [Description("Defects of one frame, against its neighbors moved onto it")]
    public sealed record Frames(PixelPass Previous, PixelPass Next) : DefectBounds;
}

[SmartEnum]
public sealed partial class ExtremumShape {
    public static readonly ExtremumShape Row = new();
    public static readonly ExtremumShape Column = new();
    public static readonly ExtremumShape Square = new();
    public static readonly ExtremumShape Octagon = new();
}

public closed record PointSpread {
    public sealed record Veiling(double DegreesPerPixel) : PointSpread;
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working, float SpectralSpread = 1f) : PointSpread;
    public sealed record Bokeh(Iris Iris, double Fringe, Vector4 Radii) : PointSpread;

    public Fin<PixelPass> Convolved(PixelPass light, PixelExtent frame, WrapMode border)
        => (this switch {
            Veiling or Diffraction => PixelExtent.Validated(2 * frame.Width - 1, 2 * frame.Height - 1),
            Bokeh bokeh => Gaussian.Taps(float.Abs(TensorPrimitives.MaxMagnitude([bokeh.Radii.X, bokeh.Radii.Y, bokeh.Radii.Z, bokeh.Radii.W])) * bokeh.Iris.Reach)
                .Bind(static side => PixelExtent.Validated(side, side)),
        }).Map(PixelPass (spread) => new PixelPass.Convolved(light, new PixelPass.Generated(spread, new ProceduralField.Spread(this)), border));
}

public sealed record CanvasWeave(
    Angle Rotation = default,
    [property: Description("Spacing of weft yarns relative to warp yarns")] float PitchRatio = 1f,
    [property: Range(0d, 1d)] float RaisedYarn = 0.35f,
    [property: Range(0d, 1d)] float RecessedYarn = 0.1225f,
    [property: Description("Variation in the thickness of a yarn")][property: Range(0d, 1d)] float Slub = 0.25f,
    [property: Description("Fine surface irregularity between yarns")][property: Range(0d, 1d)] float Tooth = 0.18f,
    int Seed = 0) {
    internal bool IsValid(float pitch)
        => float.IsFinite((float)Rotation.Radians) && pitch * PitchRatio is > 0f and < float.PositiveInfinity
            && RaisedYarn is >= 0f and <= 1f && RecessedYarn is >= 0f and <= 1f && Slub is >= 0f and <= 1f && Tooth is >= 0f and <= 1f;
}

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class KuwaharaFinish {
    public float Hold { get; }
    public LevelRange Band { get; }
    public float Relief { get; }
    public float Pitch { get; }
    public CanvasWeave Weave { get; }

    [MethodShape]
    public static Fin<KuwaharaFinish> Validated(float hold, LevelRange band, float relief, float pitch, CanvasWeave weave)
        => Fault.Unless(
                hold is >= 0f and <= 1f && band.Low >= 0f && band.High >= band.Low && float.IsFinite(band.High)
                    && relief is >= 0f and < float.PositiveInfinity && pitch is >= 0f and < float.PositiveInfinity
                    && (relief is 0f || (pitch > 0f && weave.IsValid(pitch))),
                ImagingReason.Range, (hold, band, relief, pitch, weave))
            .Map(_ => new KuwaharaFinish(hold, band, relief, pitch, weave));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Gaussian {
    public static Fin<int> Taps(double radius) => Fault.Unless(radius >= 0d && radius <= (System.Array.MaxLength - 1) / 2, ImagingReason.Range, radius).Map(_ => 2 * (int)double.Ceiling(radius) + 1);

    public static Fin<PixelPass> Blurred(PixelPass input, double sigmaX, double sigmaY, WrapMode border)
        => from across in Taps(4d * sigmaX)
           from down in Taps(4d * sigmaY)
           select (across, down) is (1, 1) ? input : new PixelPass.Filtered(input, new ImageFilter.Gaussian(sigmaX, sigmaY, border));

    public static Fin<ImmutableArray<double>> Kernel(double sigma, double norm = 1d)
        => (Taps(4d * sigma), Fault.Unless(norm > 0d, ImagingReason.Range, norm)).Apply((taps, _) => {
            double[] weights = taps is 1 ? [1d] : Window.Gauss(taps, 2d * sigma / (taps - 1));
            double magnitude = norm switch {
                1d => TensorPrimitives.Sum(weights),
                2d => TensorPrimitives.Norm(weights),
                _ => MathNet.Numerics.LinearAlgebra.Vector<double>.Build.Dense(weights).Norm(norm),
            };
            TensorPrimitives.Divide(weights, magnitude, weights);
            return ImmutableCollectionsMarshal.AsImmutableArray(weights);
        }).As();
}

public static class Glare {
    public static PixelPass Bright(PixelPass input, float threshold, float knee, Seq<Mask> from) {
        PixelPass light = new PixelPass.Positional(input, new PositionalOperation.BrightPass(threshold, knee));
        return from.IsEmpty ? light : BlendingMode.Normal.Composite(light, light.Opaque, 1f, from, AlphaComposition.DestIn);
    }

    public static PixelPass Dirt(PixelPass light, PixelPass texture, float gain)
        => BlendingMode.Multiply.Composite(
            light.Opaque, new PixelPass.Point(texture.Opaque, new ColorTransform.Affine(Matrix4x4.CreateScale(gain) with { Translation = Vector3.One })), 1f, []);
}

public static class Kuwahara {
    public static Fin<int> SectorWidth(VaryingNumber radius, float eccentricity) {
        double stretch = 1d + eccentricity;
        return stretch is > 0d and < double.PositiveInfinity
            ? Gaussian.Taps(radius.Magnitude * double.Max(stretch, 1d / stretch))
            : Fault.Of(ImagingReason.Range, eccentricity);
    }

    public static Fin<PixelPass> Sectors(
        PixelPass input, VaryingNumber radius, double uniformity, float sharpness, float eccentricity, float impasto, Option<KuwaharaFinish> finish = default)
        => from span in SectorWidth(radius, eccentricity)
           from valid in Fault.Unless(uniformity is >= 0d and < double.PositiveInfinity && float.IsFinite(sharpness) && impasto is >= 0f and <= 4f,
               ImagingReason.Range, (uniformity, sharpness, impasto))
           select span is 1 && impasto is 0f && finish.ForAll(static paper => paper.Relief is 0f)
               ? input
               : input.Recolored(new PixelPass.Filtered(input.Straight, new ImageFilter.KuwaharaSectors(radius, uniformity, sharpness, eccentricity, impasto, finish)));
}
