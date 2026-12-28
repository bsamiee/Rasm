using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Film;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PointSpread {
    public sealed record Diffraction(Iris Pupil, double Airy, Gamut Working, float SpectralSpread = 1f) : PointSpread {
        [Description("What stands in the opening beside the blades, each bending light its own way")]
        public LensGlass Glass { get; init; } = LensGlass.Default;
    }
    [Description("Light of a point out of focus, by the blur of red, green, blue and alpha in pixels")]
    public sealed record Bokeh(LensPupil Pupil, Vector4 Radii) : PointSpread {
        public LensGlass Glass { get; init; } = LensGlass.Default;

        [Description("Farthest of the four, with its side of the focus")]
        public float Widest => TensorPrimitives.MaxMagnitude([Radii.X, Radii.Y, Radii.Z, Radii.W]);
    }

    public Fin<Picture> Convolved(Picture light, PixelExtent frame, WrapMode border)
        => (this switch {
            Diffraction => 2 * int.Max(frame.ShortSide / 4, int.Min(frame.ShortSide, 128)) - 1,
            Bokeh bokeh => ImageFilter.TapsWithin(float.Abs(bokeh.Widest) * bokeh.Pupil.Reach),
        }).Bind(static side => PixelExtent.Validated(side, side))
            .Map(Picture (spread) => new Picture.Convolved(light, new Picture.Generated(spread, new ProceduralField.Spread(this)), border));
}

public closed record GlareCause {
    [Description("The eye, which scatters light over all it sees")]
    public sealed record Eye(double DegreesPerPixel) : GlareCause {
        [Description("Age of the eye, which veils more with the years")] public double Years { get; init; }
    }
    [Description("Halo out to a radius in pixels, whose light loses Falloff stops with each doubling of its radius")]
    public sealed record Halo(float Share, double Reach, float Falloff = 0f) : GlareCause {
        [Description("Pixels around a light over which its halo is even")] public double Core { get; init; } = 1d;
    }
}

public closed record ImageFilter {
    public sealed record Gaussian(double SigmaX, double SigmaY, WrapMode Border) : ImageFilter {
        public Gaussian(double sigma, WrapMode border) : this(sigma, sigma, border) { }

        public static Fin<ImmutableArray<double>> Weights(double sigma, double norm = 1d)
            => (TapsWithin(4d * sigma), Fault.Unless(norm > 0d, ImagingReason.Range, norm)).Apply((taps, _) => {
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
    public sealed record Separable(ImmutableArray<double> Row, ImmutableArray<double> Column, WrapMode Border) : ImageFilter;
    public sealed record Correlation(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record Box(int Width, int Height) : ImageFilter;
    public sealed record Integral(bool Squares) : ImageFilter;
    public sealed record AdaptiveSharpen(float Amount, float Radius, float Onset, float Ceiling, Gamut Working) : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Crop(Rectangle Region) : ImageFilter;
    public sealed record Scale(PixelExtent Extent, Sampling Sampling) : ImageFilter;
    public sealed record Residual(Picture Reference, Picture Estimate) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    [Description("Light that leaves where it was headed and spreads around it, as its cause scatters it")]
    public sealed record Glare(GlareCause Cause) : ImageFilter {
        [Description("Factor on the light that arrives")] public Vector3 Tint { get; init; } = Vector3.One;
        [Description("Halvings of the picture that hold back single bright texels, whose light is then lost")] public int Restraint { get; init; }
    }
    public sealed record Ghosts(Picture Wide, int Count, float First, float Last, float Modulation, float Shift) : ImageFilter;
    [Description("Light as a lens out of focus spreads it. Radius is the blur in pixels where nothing else states one, and the widest any place takes")]
    public sealed record Defocused(LensPupil Pupil, double Radius) : ImageFilter {
        [Description("Meters to what each place shows, in red, which the lens turns into a blur")]
        public Option<Picture> Depth { get; init; }
        [Description("Focus of the lens and the view it looks through")]
        public Option<(LensFocus Focus, Projection View)> Lens { get; init; }
        [Description("Blur of each place in pixels, in red and below 0 in front of the focus, measured elsewhere")]
        public Option<Picture> Radii { get; init; }
        [Description("Share of the blur at each place, from 0 to 1 in red")]
        public Option<Picture> Share { get; init; }
        [Description("Picture this filter made of what the scene hides. The alpha of the scene is then the share of a pixel it holds")]
        public Option<Picture> Behind { get; init; }
        [Description("Distances before and behind the focus that stay sharp")]
        public (UnitsNet.Length Before, UnitsNet.Length Behind) Zone { get; init; }
        [Description("Factors on the blur in front of the focus and behind it")]
        public Vector2 Strength { get; init; } = Vector2.One;
        public Vector4 ChannelScale { get; init; } = Vector4.One;
        public LensGlass Glass { get; init; } = LensGlass.Default;
        [Description("Stops by which clipped white was brighter than the picture holds")] public float Highlights { get; init; }
        [Description("Most pixels from the middle of a blur to its rim")] public float Detail { get; init; } = 8f;
        [Description("The same for a light so bright that its blur shows by itself")] public float HighlightDetail { get; init; } = 32f;
        public WrapMode Border { get; init; } = WrapMode.Clamp;
    }
    public sealed record Film(Picture Table, FilmFrame Frame, PixelExtent Extent, HashSeed Seed) : ImageFilter {
        public bool Printed { get; init; }
        public float Enlargement { get; init; } = 1f;
        public Point Origin { get; init; }
        public FilmExposureSource Exposure { get; init; } = new FilmExposureSource.Scene();
        public ColorEncoding Output { get; init; } = ColorEncoding.LinearSrgb;
    }
    public sealed record FilmGate(Imaging.Film.FilmGate Gate, FilmFrame Frame, PixelExtent Extent, HashSeed Seed) : ImageFilter {
        public Point Origin { get; init; }
    }
    [Description("A picture as the film that sticks and burns at a time of its shot. Light passes it, 1 where no film is left, with the share of film in alpha")]
    public sealed record Burned(FilmBurn Burn, NodaTime.Duration Time, HashSeed Strip) : ImageFilter;
    public sealed record Captured(SensorCapture Camera, HashSeed Frame, Gamut Working) : ImageFilter {
        [Description("Size of the whole picture and the first pixel of this part in it")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Infrared light on the sensor, in red")]
        public Option<Picture> Infrared { get; init; }
        [Description("Part of the light a flickering lamp gives")]
        public Option<Picture> Lamp { get; init; }
    }
    public sealed record LocalTone(
        [property: Description("Gains on detail by its width as a share of the short side, narrowest first. A width between two takes a gain between theirs, one past the ends the nearest")]
        Seq<(float Width, float Gain)> Gains, Gamut Working) : ImageFilter {
        public LevelRange Range { get; init; } = new(-9f, 6f);
        public Vector2 Contrast { get; init; } = Vector2.One;
        public Vector2 Lift { get; init; }
        public Vector2 Detail { get; init; } = Vector2.One;
        public float Reach { get; init; } = 2f;
        public float Edge { get; init; } = 1f;
        public float Noise { get; init; } = 0.02f;
        public float Pivot { get; init; } = Color.Metering.MiddleGray;
        [Description("Width of the area that shares one tone, as a share of the short side, 0 for each pixel alone")]
        public float Area { get; init; } = 1f / 8f;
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
    public sealed record Repair(Picture Holes, HoleFilling Filling) : ImageFilter;
    public sealed record FringeRemoval(float Radius, float Contrast, float Amount, float Hue, float HueWidth, Gamut Working) : ImageFilter;
    public sealed record FlickerRemoval(Picture Levels, Picture Steady, float Amount, float Limit) : ImageFilter;
    public sealed record Foreground(Picture Matte, float Smoothness = 0.005f, float EdgeWeight = 0.1f, int Sweeps = 3) : ImageFilter {
        public ForegroundPart Part { get; init; } = ForegroundPart.Cutout;
    }
    public sealed record KuwaharaSectors(
        VaryingNumber Radius, double Uniformity, float Sharpness, float Eccentricity, float Impasto, Option<KuwaharaFinish> Finish = default) : ImageFilter {
        [Description("Taps across the longest sector, one where nothing blurs")]
        public Fin<int> Taps {
            get {
                double stretch = 1d + Eccentricity;
                return stretch is > 0d and < double.PositiveInfinity
                    ? TapsWithin(Radius.Magnitude * double.Max(stretch, 1d / stretch))
                    : Fault.Of(ImagingReason.Range, Eccentricity);
            }
        }
    }
    public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;
    public sealed record Canny(float Low = 0.05f, float High = 0.1f, Option<float> Sigma = default, Option<int> HysteresisPasses = default, bool Perceptual = false) : ImageFilter {
        public const int MostHysteresisPasses = 20;
        public const float GreatestSigma = 16f;
    }
    public sealed record Lines(
        float Threshold, VaryingNumber Width, SignalLight Line, SignalLight Under, float Floor, float WidthByStrength = 0f,
        Option<Picture> Strength = default, Option<Picture> Underlay = default) : ImageFilter;
    public sealed record CoherentLines(float Width, float Threshold, float Softness, float Coherence, Vector4 Ink, Vector4 Paper, Gamut Working, double Smoothing = 1.5d) : ImageFilter {
        [Description("Light below which the paper fills with ink, 0 for lines alone")][Range(0d, 65504d)] public float Fill { get; init; }
    }
    public sealed record EdgeMatte(PositionalOperation.ThresholdMatte Matte, [property: Description("Pixels each way over which the slope of light is measured")] float Reach = 1f) : ImageFilter;
    public sealed record Hatched(Seq<Hatch_layer> Layers, Vector4 Ink, Vector4 Paper, Gamut Working) : ImageFilter {
        [Description("Direction of the hand")] public Angle Hand { get; init; } = Angle.FromDegrees(45d);
        [Description("Share in which strokes turn along the form")][Range(0f, 1f)] public float Following { get; init; } = 1f;
        [Description("Directions the rows follow, as Printing.Form measures them from strokes, surfaces, normals and pictures. Those of the picture itself without them")] public Option<Picture> Form { get; init; }
        [Description("Pixels over which the form of the picture is averaged")] public double Smoothing { get; init; } = 1.5d;
        [Description("Share in which widths are set so that all layers together leave as much ink as the picture is dark")][Range(0f, 1f)] public float Toning { get; init; }
        [Description("Relief that moves the rows, and the pixels they move for its full slope")] public Option<(Hatch_relief Kind, Picture Picture, float Bend)> Relief { get; init; }
        [Description("Near side of every outline in red and its far side in green, both on a drawn line. No row passes")] public Option<Picture> Outlines { get; init; }
        [Description("Form the rows of each of the first eleven layers follow in place of the shared one, then its share of the tone in red and of its widths in green")]
        public Seq<(Option<Picture> Form, Option<Picture> Area)> Grounds { get; init; }
        [Description("Vectors that carry the rows of the frame before, how they read, and the seconds since that frame. Without them every frame is laid anew")]
        public Option<(Picture Vectors, motion_field Field, float Seconds)> Motion { get; init; }
        [Description("Share of its distance a row can stray as it moves with the picture before it is laid again")][Range(0f, 1f)] public float Slack { get; init; } = 0.5f;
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
    public sealed record Watercolor(Picture Paper) : ImageFilter {
        [Description("Region of each pixel as a whole number. Paint stays inside its region")] public Option<Picture> Regions { get; init; }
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
    [Description("Measures the relief a picture holds, such as its normals, its open sky or the way water runs off it")]
    public sealed record ReliefMap(ReliefGrid Grid, ReliefMeasure Measure) : ImageFilter {
        public ReliefSource Source { get; init; } = new ReliefSource.Heights();
        public Option<ReliefMesh> Mesh { get; init; }
    }
    public sealed record Outlines(Picture Depth, Seq<ContourLine> Strokes, SignalLight Paper) : ImageFilter;
    public sealed record Guided(Picture Guide, int Radius, float Tolerance, Gamut Working) : ImageFilter {
        [Description("Weight of a step in color beside a step in light, 0 for light alone")] public float Color { get; init; } = 1f;
        [Description("Light added before the guide is read in stops, 0 to read light as it is")] public float Black { get; init; }
        [Description("Averages the red channel alone")] public bool Scalar { get; init; }
        [Description("Pixels a side that share one average. Follows the radius when empty")] public Option<int> Downsample { get; init; }
        public Option<Picture> Weights { get; init; }
    }

    [Description("Taps on both sides of a pixel and on it that a radius reaches")]
    public static Fin<int> TapsWithin(double radius)
        => Fault.Unless(radius >= 0d && radius <= (System.Array.MaxLength - 1) / 2, ImagingReason.Range, radius).Map(_ => 2 * (int)double.Ceiling(radius) + 1);
}

public sealed record HazeRemoval(float Strength, Option<Vector3> Air = default) {
    public float MinimumTransmission { get; init; } = 0.1f;
    public float AirTolerance { get; init; } = 0.25f;
    [Description("Share of the light that comes from the air, where the picture alone does not have to tell")]
    public Option<Picture> Veil { get; init; }
    [Description("Width over which like light shares one haze, as a share of the short side, 0 to take a veil as it is. A given veil is taken as it is when empty")]
    public Option<float> VeilWidth { get; init; }
    public float VeilPower { get; init; } = 4f;
    public float Spread { get; init; } = 0.07f;
    public float Selectivity { get; init; } = 1f;
    public float Smoothness { get; init; } = 0.1f;
    public float Clipping { get; init; } = float.PositiveInfinity;
}

public sealed record HoleFilling {
    [Description("Up to two pictures a hole is filled from, each pixel taking the one it trusts more. The light around the hole where there is none")]
    public Seq<RepairDonor> Donors { get; init; }
    public RepairStage Stage { get; init; } = RepairStage.Density;
    [Description("Light below which grain no longer shrinks with the light")] public float Black { get; init; } = 0.002f;
    [Description("Nearest keeps grain whole. The others place a donor between pixels and soften its grain")] public Sampling Sampling { get; init; } = Sampling.Nearest;
}

public sealed record RepairDonor(Picture Picture, [property: Description("The same thing at another moment, in place of something else that looks alike")] bool Recorded) {
    [Description("Pixels right and down from a hole to what fills it")] public Vector2 Offset { get; init; }
    [Description("Vectors from each pixel to its place in the picture, how they read, and the seconds along them")]
    public Option<(Picture Vectors, motion_field Field, float Seconds)> Motion { get; init; }
}

[SmartEnum]
public sealed partial class RepairStage {
    [Description("Noise of the electronics, as strong in shadow as in light")] public static readonly RepairStage Light = new();
    [Description("Grain of counted light, even in the square root")] public static readonly RepairStage Photons = new();
    [Description("Grain of film and texture of a surface, which are shares of the light")] public static readonly RepairStage Density = new();
}

public closed record DefectBounds {
    [Description("Defects narrower than twice the radius, in one picture")]
    public sealed record Small(double Radius) : DefectBounds;

    [Description("Defects of one frame, against its neighbors moved onto it")]
    public sealed record Frames(Picture Previous, Picture Next) : DefectBounds;
}

[SmartEnum]
public sealed partial class ForegroundPart {
    [Description("The subject under its matte, over nothing")] public static readonly ForegroundPart Cutout = new();
    [Description("Colors of the subject everywhere, without what lay behind it")] public static readonly ForegroundPart Subject = new();
    [Description("Colors of what lay behind the subject")] public static readonly ForegroundPart Backdrop = new();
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
