using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Editing.Values;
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

namespace Rasm.Imaging.Patterns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record VaryingNumber(float Value, float Least = 0f, Option<Picture> Coverage = default) {
    public bool IsVarying => Coverage.IsSome && Value is not 0f && Least is not 1f;

    [Description("Part of a larger picture that coverage lies over, as shares of it. All of it when unset")]
    public Option<UnitRect> Area { get; init; }

    internal bool Whole => Value is 1f && !IsVarying;

    [Description("The same number where the picture it varies with shows a part of a larger one, in which it is read")]
    internal VaryingNumber Within(PixelExtent whole, Rectangle part) {
        return this with { Area = new UnitRect(Shares(part.Location), Shares(part.Location + part.Size)) };

        UnitPoint Shares(Point at) => UnitPoint.Clamped(new Vector2(at.X, at.Y) / whole.Point(Vector2.One));
    }

    [Description("It at each place, between the share it keeps where the picture is 0 and the whole of it where the picture is 1. None where it is the same everywhere")]
    public Option<Field> Followed => Coverage.Filter(_ => IsVarying).Map(picture => Field.Of(Some(picture), area: Area).X.Through((0f, Value * Least), (1f, Value)));

    [Description("Share of that magnitude at each place, from 0 to 1. None where it is the same everywhere")]
    internal Option<Picture> Shares
        => Coverage.Filter(_ => IsVarying).Map(Picture (coverage) => new Picture.Point(coverage.Opaque, new ColorTransform.Range(Some((0f, Least * Value / Magnitude)), Some((1f, Value / Magnitude)))));

    [Description("Farthest it goes from 0")]
    public float Magnitude => float.Abs(IsVarying ? float.MaxMagnitude(Value, Value * Least) : Value);
}

public closed record ProceduralField {

    // --- [NOISE]

    public sealed record NoiseMask(int Frames = 1, NoiseMaskDomain Domain = NoiseMaskDomain.Uniform, uint Seed = 0u) : ProceduralField {
        public float Deviation { get; init; } = 1.9f;
        public float Persistence { get; init; } = 1.9f;
    }

    [Description("Matter a noise forms, with its colors worked out and the place of a sun behind it in its own lengths")]
    public sealed record DensityLayer(
        NoiseTexture Settings, double Time, Matrix3x2 Frame, HashSeed Seed, RampTable Colors, Option<RampTable> Glow, ColorEncoding Encoding, Option<Vector2> Sun) : ProceduralField {
        [Description("Pixels from one place that is drawn to the next, counted from the first. What lies between is laid back smooth")] public int Step { get; init; } = 1;
    }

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
        [Description("Share of the electrons of an aurora over its current, in red")] public Option<Picture> Electrons { get; init; }
        [Description("Share of their energy there, in red")] public Option<Picture> Energy { get; init; }
        public Seq<VolumeGrid> CloudGrids { get; init; }
    }

    [Description("Share of the light of the strongest sun or moon of a sky that its clouds let through to each surface, and to open water or ground at a height")]
    public sealed record Sunlight(SkyView Above, UnitsNet.Length Level) : ProceduralField;

    public sealed record Slice(Picture Table, int Index) : ProceduralField;

    public sealed record SkyProfile(Picture Input, float Band = 0.14f, Option<Picture> Matte = default) : ProceduralField;

    public sealed record SkyKey(Picture Input, Picture Profile, float ReachRetention = 0.8f, Option<Picture> Matte = default) : ProceduralField;

    [Description("Where the light of a picture stands above its surroundings. The size is the radius of the largest peak in pixels")]
    public sealed record Peaks(Picture Input, float Size, float Stops, float Within, Gamut Working) : ProceduralField;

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

    [Description("What a surface shows of a setup, that faces the camera in the middle of the picture and turns away to a quarter turn at its edges")]
    public sealed record ReferencePicture(LightingSetup Lighting) : ProceduralField;

    [Description("Light a lens and the air add to a picture, linear. Alpha holds the share of the picture its shafts hold back")]
    public sealed record Flare(FlareScene Settings, Seq<PlacedLamp> Lamps, Gamut Working) : ProceduralField {
        [Description("Camera that sees its lamps, unset where each stands at a pixel. In a part of a picture it sees that part")] public Option<Camera> Camera { get; init; }
        [Description("View of the whole picture, in which the axis of the lens lies")] public Option<LensProjection> View { get; init; }
        [Description("Size of the whole picture and the first pixel of this part in it")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Times the whole picture was halved to its scene, coverage and depth")] public int Halvings { get; init; }
        [Description("All of the picture, linear, in which lamps are measured and whose bright light casts shafts and shows in the glass")] public Option<Picture> Scene { get; init; }
        [Description("Share of its light each place of the scene may give")] public Option<Picture> From { get; init; }
        [Description("Meters to each surface, which hides a lamp behind it")] public Option<Picture> Depth { get; init; }
        [Description("Picture hung in the opening of the lens")] public Option<Picture> Opening { get; init; }
        [Description("Time that moves the rays of a star")] public float Seconds { get; init; }
        [Description("Draw of the samples along its shafts")] public HashSeed Draw { get; init; }
    }

    // --- [PARTICLES]

    public sealed record FilmTable(FilmProcess Process, Gamut Working) : ProceduralField;

    public sealed record ScatterSites(uint Seed, Relaxation Relaxation) : ProceduralField;

    [Description("Elements scattered over nothing, each a soft disc or a shape, sharp or spread by a lens, still or swayed by wind. Linear light in the primaries of its colors")]
    public sealed record PopulationLayer(PointPopulation Points, RampTable Colors) : ProceduralField {
        [Description("Middle of the field in short sides from that of the picture, up")] public Vector2 Center { get; init; }
        [Description("Turn of the field about that middle")] public UnitsNet.Angle Turn { get; init; }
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

    [Description("Colors that run together from points, each by its place as a share of the picture and its light beside its alpha. Linear Rec.709")]
    public sealed record ColorFieldLayer(Seq<(Vector2 At, Vector4 Light)> Points, float Falloff, float Grain, HashSeed Seed) : ProceduralField {
        [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }

    [Description("A scene seen through the volumes around it. Linear Rec.709")]
    public sealed record Volumes(VolumeScene Settings, Camera Camera, double Time, uint Stream) : ProceduralField {
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
        public Seq<VolumeGrid> Grids { get; init; }
        [Description("Light each mask lets pass, in the order of the masks. None for a dark card")] public Seq<Option<Picture>> Masks { get; init; }
        [Description("Rows of effect_sprite whose light falls on the matter around them, from the boxes of VolumeForm.Sprites, and how many of them hold one. Placed by the same camera")] public Option<(KernelRows Rows, Option<KernelRows> Count)> Embers { get; init; }
        [Description("Meters to the first thing a lamp sees every way, with the camera that stands there and the place of the lamp among the others")] public Seq<(int Lamp, Camera Camera, Picture Depth)> Shades { get; init; }
    }

    [Description("A flame in colors from its coolest to its hottest, before nothing")]
    public sealed record PaintedFlame(
        Volume Burning, RampTable Colors, ColorEncoding Encoding, [property: Description("Takes a pixel to meters from the root, up along the second axis")] Matrix3x2 Frame, double Time, uint Stream)
        : ProceduralField {
        [Description("Slices through its depth")] public int Slices { get; init; } = 8;
    }

    [Description("What a storm lets fall between a camera and the scene. Linear Rec.709")]
    public sealed record Weather(Skies.Weather Settings, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : ProceduralField {
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there. Rain then falls alike on both sides of a border")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light of that larger picture at any size. Without it drops show this part alone")] public Option<Picture> Whole { get; init; }
        [Description("Meters to the first thing that stands in the way of the fall, with the camera that looks along it")] public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
    }

    [Description("A picture in the light its own bright parts shed. Linear Rec.709")]
    public sealed record IndirectLight(Filters.IndirectLight Settings, Picture Scene) : ProceduralField {
        [Description("Share of its light each pixel sheds, in red")] public Option<Picture> Sources { get; init; }
        [Description("Share of light each pixel holds back, in red")] public Option<Picture> Walls { get; init; }
        [Description("Unit normals of what the light falls on, to the right, down and out of the picture")] public Option<Picture> Normals { get; init; }
    }

    [Description("A picture under a net of light. Linear Rec.709")]
    public sealed record LightNet(Skies.LightNet Settings, Picture Scene, double Time) : ProceduralField {
        [Description("Size of the whole picture this one is a part of, and the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }

    [Description("A scene with water in it. Linear Rec.709")]
    public sealed record Sea(Skies.Sea Settings, Picture Scene, Camera Camera) : ProceduralField {
        public Option<Picture> Depth { get; init; }
        [Description("Share of the light of its sun and moon that reaches each pixel, in red")] public Option<Picture> SunlightShare { get; init; }
        [Description("The waves, their foam and what else rides on them")] public Option<SeaRelief> Relief { get; init; }
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light of that larger picture at any size. Without it the water mirrors this part alone")] public Option<Picture> Whole { get; init; }
        public Option<Picture> WholeDepth { get; init; }
    }

    [Description("A scene wetted, flooded or snowed under by a storm. Linear Rec.709")]
    public sealed record GroundWeather(Skies.GroundWeather Settings, Picture Scene, Camera Camera, [property: Description("Seconds since the storm began")] double Time) : ProceduralField {
        public Option<Picture> Depth { get; init; }
        [Description("Share of the weather each place takes, in red")] public Option<Picture> Cover { get; init; }
        [Description("Share of the light of its sun that reaches each pixel, in red")] public Option<Picture> SunlightShare { get; init; }
        [Description("Larger picture this one is a part of, with the place of its first pixel there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light of that larger picture at any size. Without it wet ground mirrors this part alone")] public Option<Picture> Whole { get; init; }
        [Description("Meters to the first thing that stands in the way of the fall, with the camera that looks along it")] public Option<(Camera Camera, Picture Depth)> Shelter { get; init; }
        public Option<Picture> WholeDepth { get; init; }
        [Description("Light around the scene past the edges of the picture")] public Option<(KernelVolume Radiance, shading_light_environment Environment)> Surroundings { get; init; }
    }

    [Description("A bolt through places before a camera, over the scene where one is given. Linear Rec.709")]
    public sealed record Bolt(Lightning Settings, Camera Camera, Seq<Vector3> Places) : ProceduralField {
        [Description("Seconds since this flash began")] public double Elapsed { get; init; }
        public HashSeed Seed { get; init; }
        public Option<Picture> Scene { get; init; }
        public Option<Picture> Depth { get; init; }
    }

    // --- [VIDEO]

    [Description("Code values of a picture damaged by the settings of a glitch, its blocks where their scatter lies at this moment")]
    public sealed record DamagedSignal(Glitch Settings, Picture Codes, PointScatter Blocks) : ProceduralField {
        [Description("Motion that carries blocks and strips along, with the seconds of its clip that pass in a second")]
        public Option<(Picture Vectors, shading_motion_field Field, float Pace)> Motion { get; init; }

        [Description("Gives the way from each pixel to the one it takes, in pixels right and down with 1 in the third lane, in place of the damaged picture")]
        public bool Moves { get; init; }
    }
}
