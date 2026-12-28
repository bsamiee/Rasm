using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using System.Text.Json;
using MathNet.Numerics.Distributions;
using MathNet.Numerics.Random;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Film;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Imaging.Video;
using Rasm.Imaging.Volumes;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VaryingNumber(float Value, float Least = 0f, Option<Picture> Coverage = default) {
    public bool IsVarying => Coverage.IsSome && Value is not 0f && Least is not 1f;

    internal bool Whole => Value is 1f && !IsVarying;

    public float Magnitude => float.Abs(IsVarying ? float.MaxMagnitude(Value, Value * Least) : Value);
}

[SmartEnum<string>]
public sealed partial class GradientKind {
    public static readonly GradientKind Linear = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Linear)));
    public static readonly GradientKind Radial = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Radial)));
    public static readonly GradientKind Angular = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Angular)));
    public static readonly GradientKind Box = new(JsonNamingPolicy.KebabCaseLower.ConvertName(nameof(Box)));
}

public closed record ProceduralField {

    // --- [NOISE]

    public sealed record Normals(HashSeed Seed, Option<int> Lines) : ProceduralField;

    public sealed record Tiled(Picture Tile, Matrix3x2 Frame, Option<HashSeed> Seed) : ProceduralField;

    [Description("Patches of every size up to their reach, which share an area as soil, wear and thin cover do. Lengths count in short sides of the picture")]
    public sealed record Patches(
        [property: Description("Distance across the largest patches")] float Reach,
        [property: Description("Share of the area they cover")] float Share, HashSeed Seed) : ProceduralField {
        [Description("Distance across the smallest specks")] public float Finest { get; init; } = 0.0005f;
        [Description("Power of frequency by which their energy falls. 2 gives every size an equal part, more leaves smoother borders")] public float Exponent { get; init; } = 2f;
        [Description("0 for patches as dense at their border as inside, 1 for patches that begin at nothing")] public float Rise { get; init; } = 1f;
        [Description("Length of a patch over its width")] public float Stretch { get; init; } = 1f;
    }

    public sealed record NoiseMask(int Frames = 1, Noise_mask_domain_code Domain = Noise_mask_domain_code.uniform, uint Seed = 0u) : ProceduralField {
        public float Deviation { get; init; } = 1.9f;
        public float Persistence { get; init; } = 1.9f;
    }

    public sealed record Noise(NoiseSource Source, Matrix3x2 Frame, double Time, HashSeed Seed) : ProceduralField;

    public sealed record DensityLayer(
        NoiseSource Source, NoiseSource Bend, float Warp, double Time, Matrix3x2 Frame, HashSeed Seed, RampTable Colors, Option<RampTable> Glow, ColorEncoding Encoding,
        Option<VortexField> Vortex, Option<FieldEnvelope> Envelope, Option<float> Extinction, float Contrast, Vector2 Lighting, float Shadow,
        float Lit, float Risen, float Level, float Bank) : ProceduralField;

    // --- [GUIDES]

    [Description("Share of the light that comes from the air in front of each surface")]
    public sealed record DepthVeil(Picture Distances, float Density) : ProceduralField;

    public sealed record DepthMeters(Picture Distances, float Meters) : ProceduralField;

    public sealed record UnitNormals(Picture Sums) : ProceduralField;

    // --- [ATMOSPHERE]

    [Description("A sky from a camera in the world, or a scene seen through its air and before it. Linear Rec.709")]
    public sealed record SkyView(Sky Settings, CloudDrawing Drawing, Camera Camera, double Time, uint Stream) : ProceduralField {
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
        public Seq<Option<Picture>> Faces { get; init; }
        public Option<Picture> Galaxy { get; init; }
        public Seq<KernelVolume> Volumes { get; init; }
    }

    public sealed record Slice(Picture Table, int Index) : ProceduralField;

    public sealed record SkyProfile(Picture Input, float Band = 0.14f, Option<Picture> Matte = default) : ProceduralField;

    public sealed record SkyKey(Picture Input, Picture Profile, float ReachRetention = 0.8f, Option<Picture> Matte = default) : ProceduralField;

    public sealed record Peaks(
        Picture Input, Picture Finest, Picture Fine, Picture Coarse, Picture Coarsest, Picture Brightest, float Stops, float Within, Gamut Working) : ProceduralField;

    // --- [OPTICS]

    [Description("Light of one point of a picture, whose whole is as large as the frame")]
    public sealed record Spread(PointSpread Function, PixelExtent Frame) : ProceduralField;

    public sealed record STMap(Warp Warp, PixelExtent Source) : ProceduralField;

    // --- [ATMOSPHERE]

    public sealed record Fog(
        Camera Camera, Picture Depth, RampTable Colors, ColorEncoding Encoding, NoiseSource Source, float Width, float Variation, double Time,
        HashSeed Seed, Extinction Extinction, VaryingNumber Density, Option<float> Rise, Vector3 Sun, float Glow, float Forward, int Samples)
        : ProceduralField;

    public sealed record Starfield(
        Skies.Starfield Settings, PointPopulation Stars, RampTable StarColors, RampTable NebulaColors,
        Option<Picture> NebulaMask, Option<Picture> DustMask) : ProceduralField;

    // --- [LIGHTS]

    public sealed record ReferenceScene(ReferenceLighting Lighting, int Seed) : ProceduralField {
        public Seq<Highlight> Highlights {
            get {
                Xoshiro256StarStar random = new(Seed, threadSafe: false);
                return Lighting.Highlights + toSeq(Range(0, Lighting.Dapples)).Map(_ => new Highlight(
                    new Vector2((float)ContinuousUniform.Sample(random, -1d, 1d), (float)ContinuousUniform.Sample(random, -1d, 1d)),
                    (float)ContinuousUniform.Sample(random, 8d, 22d), (float)ContinuousUniform.Sample(random, 0.3d, 0.8d), Lighting.Tint)).Strict();
            }
        }
    }

    [Description("Light a lens and the air add to a picture, linear. Alpha holds the share of the picture its shafts hold back")]
    public sealed record Flare(FlareScene Settings, Seq<PlacedLamp> Lamps, Gamut Working) : ProceduralField {
        [Description("Camera that sees its lamps, unset where each stands at a pixel")] public Option<Camera> Camera { get; init; }
        [Description("Linear picture a lamp is measured in")] public Option<Picture> Scene { get; init; }
        [Description("Light that casts shafts and shows in the glass, as ImageFilter.BrightPass gives it")] public Option<Picture> Source { get; init; }
        [Description("Meters to each surface, which hides a lamp behind it")] public Option<Picture> Depth { get; init; }
        [Description("Picture hung in the opening of the lens")] public Option<Picture> Opening { get; init; }
        [Description("Light to add to")] public Option<Picture> Before { get; init; }
        [Description("Time that moves the rays of a star")] public float Seconds { get; init; }
        [Description("Draw of the samples along its shafts")] public HashSeed Draw { get; init; }
    }

    // --- [PARTICLES]

    public sealed record FilmTable(FilmProcess Process, Gamut Working) : ProceduralField;

    public sealed record ScatterSites(uint Seed, Relaxation Relaxation) : ProceduralField;

    [Description("Elements scattered over nothing, each a soft disc or a shape, sharp or spread by a lens, still or swayed by wind. Linear light in the primaries of its colors")]
    public sealed record PopulationLayer(PointPopulation Points, RampTable Colors) : ProceduralField {
        [Description("Middle of the field in short sides from that of the picture, up")] public Vector2 Center { get; init; }
        [Description("Turn of the field about that middle")] public Angle Turn { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Shape of an element with its radius in its own units. None draws discs")] public Option<(DistanceField Field, float Radius)> Outline { get; init; }
        [Description("Feather, outline and rough edge, with the width over which an edge blends")] public Option<(ShapeStyle Style, float Band)> Style { get; init; }
        [Description("Color of the outline, straight")] public Vector4 Ink { get; init; }
        public Option<PopulationLens> Lens { get; init; }
        [Description("Short sides an eddy carries an element at most, the size of the eddies, and the turns they have taken")] public (float Strength, float Eddy, float Turns) Wind { get; init; }
        [Description("Share of a disc's radius over which its rim fades")] public float Softness { get; init; }
        [Description("Thickness over width, the least an element narrows to when edge-on")] public float Thinness { get; init; }
        [Description("0 covers what is behind, 1 adds light to it")] public float Additivity { get; init; }
        [Description("Elements of a level a pixel holds before it takes their mean, 0 for never")] public float Crowding { get; init; }
    }

    // --- [PATTERNS]

    public sealed record RampGradient(RampTable Colors, ColorEncoding Encoding, GradientKind Kind, Matrix3x2 Frame, Vector2 Extent) : ProceduralField;

    public sealed record Stripes(RampTable Colors, ColorEncoding Encoding, WaveProfile Profile, Matrix3x2 Frame, Angle Bend,
        float Wavelength, float Start, float Duty, float Radial) : ProceduralField;

    public sealed record CornerColors(Unicolour TopLeft, Unicolour TopRight, Unicolour BottomRight, Unicolour BottomLeft, float Ease, ColorEncoding Encoding) : ProceduralField;

    public sealed record ColorFieldLayer(Picture Points, float Falloff, float Grain, float Hue, HashSeed Seed) : ProceduralField;

    public sealed record Grid(Patterns.Grid Settings, Matrix3x2 Frame, float Band, HashSeed Seed, ColorEncoding Encoding) : ProceduralField;

    // --- [SHAPES]

    public sealed record Distance(DistanceField Field, Matrix3x2 Frame) : ProceduralField;

    public sealed record Focus(DistanceField Region, Matrix3x2 Frame, float Feather, int Power, float Cap) : ProceduralField;

    public sealed record ShapeLayer(ShapeStyle Style, Picture Distances, Matrix3x2 Frame, float Band, HashSeed Seed, ColorEncoding Encoding) : ProceduralField;

    [Description("A scene seen through the volumes around it. Linear Rec.709")]
    public sealed record Volumes(VolumeScene Settings, Camera Camera, double Time, uint Stream) : ProceduralField {
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
        public Seq<VolumeGrid> Grids { get; init; }
    }

    [Description("A flame in colors from its coolest to its hottest, before nothing")]
    public sealed record PaintedFlame(
        Volume Burning, RampTable Colors, ColorEncoding Encoding, [property: Description("Takes a pixel to meters from the root, up along the second axis")] Matrix3x2 Frame, double Time, uint Stream)
        : ProceduralField {
        [Description("Slices through its depth")] public int Slices { get; init; } = 8;
    }

    [Description("What a storm lets fall between a camera and the scene. Linear Rec.709")]
    public sealed record Weather(Skies.Weather Settings, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : ProceduralField {
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, metal_environment Environment)> Surroundings { get; init; }
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there. Rain then falls alike on both sides of a border")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light of that larger picture at any size. Without it drops show this part alone")] public Option<Picture> Whole { get; init; }
    }

    [Description("A scene with water in it. Linear Rec.709")]
    public sealed record Sea(Skies.Sea Settings, Picture Scene, Camera Camera) : ProceduralField {
        public Option<Picture> Depth { get; init; }
        [Description("The waves, their foam and what else rides on them")] public Option<SeaRelief> Relief { get; init; }
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, metal_environment Environment)> Surroundings { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light of that larger picture at any size. Without it the water mirrors this part alone")] public Option<Picture> Whole { get; init; }
        public Option<Picture> WholeDepth { get; init; }
    }

    [Description("A picture seen through a wet pane, whose drops a renderer keeps from frame to frame")]
    public sealed record WetPane(Skies.WetPane Settings, Picture Scene, [property: Description("Seconds since the storm began")] double Time, NodaTime.Duration Step) : ProceduralField {
        [Description("Larger picture this one is a part of, with the place of its first pixel there. The pane covers all of it")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Scene behind the whole pane at any size, for a part of a larger picture. Without it drops show that part alone")] public Option<Picture> Whole { get; init; }
        [Description("Water on the pane, drawn as it is in place of the drops of a storm: height in millimeters, slope to the right and down, and micrometers of fog")] public Option<Picture> Form { get; init; }
    }

    [Description("A scene wetted, flooded or snowed under by a storm. Linear Rec.709")]
    public sealed record GroundWeather(Skies.GroundWeather Settings, Picture Scene, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : ProceduralField {
        public Option<Picture> Depth { get; init; }
        [Description("Share of the weather each place takes, in red")] public Option<Picture> Cover { get; init; }
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, metal_environment Environment)> Surroundings { get; init; }
    }

    [Description("A bolt through places before a camera, over the scene where one is given. Linear Rec.709")]
    public sealed record Bolt(Lightning Settings, Camera Camera, Seq<Vector3> Places) : ProceduralField {
        [Description("Seconds since this flash began")] public double Elapsed { get; init; }
        public HashSeed Seed { get; init; }
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
    }

    // --- [VIDEO]

    public sealed record DamagedSignal(Picture Codes, PointScatter Blocks, float Aspect, ShortSideLength Band, ShortSideLength Strip, WrapMode Wrap, Vector3 Luminance) : ProceduralField {
        public Option<float> Divided { get; init; }
        public Vector2 Shift { get; init; }
        public Vector2 Freeze { get; init; }
        public Vector2 Heading { get; init; } = Vector2.UnitX;
        public Vector2 Split { get; init; }
        public Vector3 Lean { get; init; }
        public Vector3 Follow { get; init; } = Vector3.One;
        public float Snap { get; init; }
        public float Tear { get; init; }
        public float Drift { get; init; }
        public float Torn { get; init; }
        public float Ragged { get; init; }
        public float Evenness { get; init; }
        public float Joint { get; init; }
        public float Jitter { get; init; }
        public float Smear { get; init; }
        public float Luma { get; init; }
        public float Chroma { get; init; }
        public float Stops { get; init; }
        public float Wraps { get; init; }
        public float Fall { get; init; }
        public float Grain { get; init; }
        public Option<(Picture Vectors, motion_field Field, float Seconds)> Motion { get; init; }
        public Vector2 Speeds { get; init; }
    }
}
