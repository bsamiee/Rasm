using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a camera sees at each pixel, from any renderer. Its lens keeps straight lines straight")]
public sealed record ViewSurface(Camera Camera, [property: Description("Meters to the surface each pixel sees, along the view")] Picture Points) {
    [Description("Points holds the place of each in the world in meters, its coverage in alpha, in place of its distance")]
    public bool Located { get; init; }

    [Description("Unit directions in the world. Without them each flat face gives its own")]
    public Option<Picture> Normals { get; init; }

    [Description("A texture of two whole numbers of 32 bits: the object, then its material with the cut that opened it in the top 4 bits. Neighbors with other numbers belong to another surface")]
    public Option<Picture> Identities { get; init; }

    [Description("Share of light each surface returns. Without it a picture of the surface gives it, by the light it was taken in")]
    public Option<Picture> Albedo { get; init; }

    [Description("Light on it in that picture as a share of the full light, 1 where nothing shades it. An old lamp drawn over a white scene gives it")]
    public Option<Picture> Light { get; init; }

    [Description("Share of the light from every side that other surfaces hide, in red. Without it a relit picture searches for them")]
    public Option<Picture> Hidden { get; init; }

    [Description("Unit direction that light from every side still arrives from on the whole, with its coverage in alpha")]
    public Option<Picture> Open { get; init; }

    [Description("Linear light that arrives from other surfaces, as a white one would show it")]
    public Option<Picture> Bounced { get; init; }

    [Description("Color at each point that multiplies that of the material, as the corners of a scanned mesh carry")]
    public Option<Picture> Tint { get; init; }

    [Description("Number at each point in red, as heat or strain")]
    public Option<Picture> Measure { get; init; }

    [Description("Place in the world that points and the camera are measured from, which lies beside the view")]
    public (double X, double Y, double Z) Origin { get; init; }

    [Description("Height of the view at what it looks at, which bounds how far a pattern grows. Without one the lens tells it")]
    public Option<UnitsNet.Length> Height { get; init; }

    // --- [PICTURE]

    [Description("Primaries of its pictures, in which stated colors are drawn")]
    public Gamut Working { get; init; } = Gamut.StandardRgb;

    [Description("Size of the whole picture and the place in it where this window of it starts")]
    public Option<(PixelExtent Extent, System.Drawing.Point Origin)> Window { get; init; }

    [Description("Width of the whole picture on paper. Without one a pixel is a point")]
    public Option<UnitsNet.Length> PrintWidth { get; init; }

    [Description("Camera of the frame before and the time since. With it sampled light is a mean over the frames, so that its grain stays on the surfaces as the camera moves")]
    public Option<(Camera Camera, NodaTime.Duration Interval)> Before { get; init; }

    [Description("Number of the frame, which draws other samples than the one before")]
    public uint Frame { get; init; }

    [Description("Tells apart what several drawings gather over the same frames")]
    public uint Stream { get; init; }

    internal Picture Positions => Located ? Points : new Picture.Positional(Points, new PositionalOperation.WorldPosition(Camera, Matrix4x4.Identity));

    internal Picture Distances => Located ? new ViewSurface(Camera, Points) { Located = true }.Read(new SurfaceReading.Distance()) : Points;

    // --- [DRAWING]

    [Description("Shade, light, color or ink over a linear picture of these surfaces. An occlusion or a shadow without a picture is the share of light it takes, in red with its coverage in green. "
        + "A table holds the colors tones pick from in place of their ramp, as a painted sphere")]
    public Picture Drawn(SurfaceWork work, Option<Picture> scene = default, Option<Picture> table = default)
        => work switch {
            DepthRelight relight => scene.Map(input => relight.Lit(input, this)).IfNone(() => Field(work)),
            SurfaceReading.Shade => (this with { Points = Distances, Located = false, Frame = 0u }).Field(work),
            TriplanarTexture { Picture.Content: PixelContent.Colors { Alpha: var alpha } } texture when alpha == AlphaConvention.Associated =>
                Drawn(texture with { Picture = new Picture.Positional(texture.Picture, new PositionalOperation.AlphaConversion(AlphaConvention.Straight)) }, scene),
            AmbientOcclusion or SunShadow when Before.IsSome => scene.Match(Some: input => input.Weighed(Gathered(work), start: 1f, red: -1f), None: () => Gathered(work)),
            AmbientOcclusion or SunShadow => Field(work, scene),
            SurfaceReading.Openness or SurfaceReading.Bounce => Gathered(work),
            SurfaceReading.Exposure => (this with { Points = Positions, Located = true, Frame = 0u }).Field(work),
            ModelLayers layers => (this with { Frame = 0u }).Field(layers with { Nearest = layers.Nearest || Some(Distances) }, scene),
            SurfaceBoard { Picture.Content: PixelContent.Colors { Alpha: var alpha } } board when alpha == AlphaConvention.Straight =>
                Drawn(board with { Picture = new Picture.Positional(board.Picture, new PositionalOperation.AlphaConversion(AlphaConvention.Associated)) }, scene),
            _ => (this with { Frame = 0u }).Field(work, scene, table),
        };

    public Picture Read(SurfaceReading reading) => Drawn(reading);

    [Description("One field alone, its samples gathered over the frames where the camera moves. Where it holds the color of the surfaces, that color stays sharp")]
    internal Picture Gathered(SurfaceWork work, Option<Picture> scene = default, Option<Picture> color = default)
        => Before.Fold(Field(work, scene), (layer, before) => new Picture.Reconstructed(layer, Camera.Lens.Extent, new ViewReconstruction.Accumulated(
            Distances, new CameraMotion(Camera, before.Camera), before.Interval) { Normal = Normals, DiffuseAlbedo = color }));

    internal Picture Field(SurfaceWork work, Option<Picture> scene = default, Option<Picture> table = default)
        => new Picture.Generated(Camera.Lens.Extent, new SurfacePicture(this with { Before = None }, work) { Scene = scene, Table = table });
}

[Description("What a view of surfaces can show. An effect among them draws the same over the picture of a chain")]
public readonly union SurfaceWork(
    AmbientOcclusion, SunShadow, SurfaceReflection, SurfaceRelief, SurfaceTones, TriplanarTexture, SurfaceLight, SurfaceBoard, ModelLayers, DepthRelight, SurfacePrint, SurfaceReading);

public sealed record SurfacePicture(ViewSurface View, SurfaceWork Work) : ProceduralField {
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Table { get; init; }

    [Description("Whether the picture holds numbers in place of colors")]
    internal bool Counts => Work is SurfaceReading or TriplanarTexture { Relief.IsSome: true } || (Scene.IsNone && Work is AmbientOcclusion or SunShadow);
}

[Description("A number read from each pixel of a surface, in red with its coverage in green")]
public closed record SurfaceReading {
    [Description("Radians between the surface and a direction, as the slope of a roof against up")]
    public sealed record Slope(Vector3 Up) : SurfaceReading {
        [Description("Takes the view the surface mirrors in its place, whose even bands show how smooth it runs")]
        public bool Mirrored { get; init; }
    }

    [Description("Radians the surface turns about up from north, by the right hand. Missing where it lies flat")]
    public sealed record Heading(Vector3 Up, Vector3 North) : SurfaceReading;

    [Description("Meters along up from a point")]
    public sealed record Height(Vector3 Up, Vector3 From) : SurfaceReading;

    [Description("Meters from the eye along the view")]
    public sealed record Distance : SurfaceReading;

    [Description("Meters a surface lies behind the points of a scene. Missing where it is seen")]
    public sealed record Hidden([property: Description("Distances or places of the scene, whichever the surface itself is given by")] Picture Scene, UnitsNet.Length Tolerance) : SurfaceReading;

    [Description("Bend of the strongest direction in one over meters, above 0 where the surface stands out")]
    public sealed record Bend([property: Description("Distance over which it bends, so a wide one passes over fine relief")] UnitsNet.Length Reach) : SurfaceReading;

    [Description("Light from lamps in the units of their radiance, or over what flat ground receives")]
    public sealed record Lit(Seq<EffectLamp> Lamps) : SurfaceReading {
        [Description("Direction the flat ground faces whose light counts as 1")]
        public Option<Vector3> Ground { get; init; }

        [Description("Light that reaches every side alike")]
        public float Ambient { get; init; }

        [Description("Weight a lamp keeps on a slope that runs across it. 1 lights every slope alike")]
        [Range(0f, 1f)] public float Aspect { get; init; } = 1f;
    }

    [Description("Unit direction light still arrives from on the whole, with its coverage in alpha")]
    public sealed record Openness(AmbientOcclusion Search) : SurfaceReading;

    [Description("Linear light that arrives from other surfaces in view, for the color of each surface to multiply, with its coverage in alpha")]
    public sealed record Bounce([property: Description("Linear light the surfaces send")] Picture Light, AmbientOcclusion Search) : SurfaceReading;

    [Description("Light already on the surfaces in a picture of them, as a share of the full light, by the comparisons of a relit picture. Two paints of one hue read as light and shade")]
    public sealed record Shade([property: Description("Linear picture of the surfaces")] Picture Scene, DepthRelight Compared) : SurfaceReading;

    [Description("Unit direction of the surface, fitted to the points around each pixel where it states none, as for a scan")]
    public sealed record Fitted(
        [property: Description("Distance the fit spans, with the gaps and the noise of a scan. It rounds a corner by as much")] UnitsNet.Length Reach,
        [property: Range(1, 256)] int Samples = 32) : SurfaceReading;

    [Description("Light of suns or of the sky that a terrain lets through to each point, whether the view shows the terrain or what stands on it")]
    public sealed record Exposure(Terrain Ground) : SurfaceReading {
        [Description("Direction toward each sun, with the hours it stands there or the energy it sends in them. Without any the sky sends the light")]
        public Seq<(Vector3 Toward, float Light)> Suns { get; init; }
        public ExposureShare Share { get; init; }

        [Description("Direction away from the ground, below which neither sun nor sky sends light")]
        public Vector3 Up { get; init; } = Vector3.UnitZ;

        [Description("Half the angle a sun fills")]
        [Range(0d, double.Pi / 2d)] public UnitsNet.Angle Radius { get; init; } = UnitsNet.Angle.FromDegrees(0.2666m);

        [Description("Share by which light weakens as the surface turns from the sun. 0 counts hours, 1 the energy that lands")]
        [Range(0f, 1f)] public float Falloff { get; init; }

        [Description("Directions the sky is seen in")]
        [Range(1, 4096), Usual(8d, 256d)] public int Rays { get; init; } = 64;

        [Description("Brightening of the sky from the horizon to the zenith, over their mean")]
        [Range(0f, 0.995f)] public float Contrast { get; init; }

        [Description("Height above its surface a ray starts at")]
        [Range(0d, double.PositiveInfinity), Usual(0d, 0.05d)] public UnitsNet.Length Lift { get; init; } = UnitsNet.Length.FromCentimeters(1);

        [Description("Distance after which nothing hides light")]
        [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromKilometers(1);
    }
}

[Description("What an exposure reads from the light that was sent")]
public enum ExposureShare {
    [Description("Light that arrived, in the hours or the energy the suns state")] Received,
    [Description("Light that arrived over the light sent, from 0 to 1")] Arrived,
    [Description("Share of the light sent that something took away")] Shaded,
}

[Description("A plane in the world that faces along across × up")]
public sealed record ScenePlane(
    [property: Description("Place in the world its patterns start at, however far that lies from the view")] (double X, double Y, double Z) Origin, Vector3 Across, Vector3 Up) {
    public static ScenePlane Level { get; } = new((0d, 0d, 0d), Vector3.UnitX, Vector3.UnitY);

    [Description("The plane through a place that faces a direction, its right level where the plane stands")]
    public static ScenePlane Facing((double X, double Y, double Z) origin, Vector3 normal) {
        Vector3 across = Vector3.Cross(float.Abs(normal.Z) < 0.9f * normal.Length() ? Vector3.UnitZ : Vector3.UnitX, normal);
        return new(origin, across, Vector3.Cross(normal, across));
    }

    [Description("Unit directions to the right and up, square to each other")]
    public (Vector3 Across, Vector3 Up) Axes {
        get {
            Vector3 across = Vector3.Normalize(Across);
            return (across, Vector3.Normalize(Up - Vector3.Dot(Up, across) * across));
        }
    }
}
