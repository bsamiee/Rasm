using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Reconstruction;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewSurface(Camera Camera, Picture Points) {
    public bool Located { get; init; }

    public Option<Picture> Normals { get; init; }

    public Option<Picture> Identities { get; init; }

    public Option<Picture> Albedo { get; init; }

    public Option<Picture> Light { get; init; }

    public Option<Picture> Hidden { get; init; }

    public Option<Picture> Open { get; init; }

    public Option<Picture> Bounced { get; init; }

    public Option<Picture> Tint { get; init; }

    public Option<Picture> Measure { get; init; }

    public (double X, double Y, double Z) Origin { get; init; }

    public Option<UnitsNet.Length> Height { get; init; }

    // --- [PICTURE]

    public Gamut Working { get; init; } = Gamut.StandardRgb;

    public Option<(PixelExtent Extent, System.Drawing.Point Origin)> Window { get; init; }

    public Option<UnitsNet.Length> PrintWidth { get; init; }

    public Option<(Camera Camera, NodaTime.Duration Interval)> Before { get; init; }

    public uint Frame { get; init; }

    public uint Stream { get; init; }

    internal Picture Positions => Located ? Points : new Picture.Positional(Points, new PositionalOperation.WorldPosition(Camera, Matrix4x4.Identity));

    internal Picture Distances => Located ? new ViewSurface(Camera, Points) { Located = true }.Read(new SurfaceReading.Distance()) : Points;

    // --- [DRAWING]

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

    internal Picture Gathered(SurfaceWork work, Option<Picture> scene = default, Option<Picture> color = default)
        => Before.Fold(Field(work, scene), (layer, before) => new Picture.Reconstructed(layer, Camera.Lens.Extent, new ViewReconstruction.Accumulated(
            Distances, new CameraMotion(Camera, before.Camera), before.Interval) { Normal = Normals, DiffuseAlbedo = color }));

    internal Picture Field(SurfaceWork work, Option<Picture> scene = default, Option<Picture> table = default)
        => new Picture.Generated(Camera.Lens.Extent, new SurfacePicture(this with { Before = None }, work) { Scene = scene, Table = table });
}

public readonly union SurfaceWork(
    AmbientOcclusion, SunShadow, SurfaceReflection, SurfaceRelief, SurfaceTones, TriplanarTexture, SurfaceLight, SurfaceBoard, ModelLayers, DepthRelight, SurfacePrint, SurfaceReading);

public sealed record SurfacePicture(ViewSurface View, SurfaceWork Work) : PictureGenerator {
    public Option<Picture> Scene { get; init; }
    public Option<Picture> Table { get; init; }

    internal bool Counts => Work is SurfaceReading or TriplanarTexture { Relief.IsSome: true } || (Scene.IsNone && Work is AmbientOcclusion or SunShadow);
}

public closed record SurfaceReading {
    public sealed record Slope(Vector3 Up) : SurfaceReading {
        public bool Mirrored { get; init; }
    }

    public sealed record Heading(Vector3 Up, Vector3 North) : SurfaceReading;

    public sealed record Height(Vector3 Up, Vector3 From) : SurfaceReading;

    public sealed record Distance : SurfaceReading;

    public sealed record Hidden(Picture Scene, UnitsNet.Length Tolerance) : SurfaceReading;

    public sealed record Bend(UnitsNet.Length Reach) : SurfaceReading;

    public sealed record Lit(Seq<EffectLamp> Lamps) : SurfaceReading {
        public Option<Vector3> Ground { get; init; }

        public float Ambient { get; init; }

        [Range(0f, 1f)] public float Aspect { get; init; } = 1f;
    }

    public sealed record Openness(AmbientOcclusion Search) : SurfaceReading;

    public sealed record Bounce(Picture Light, AmbientOcclusion Search) : SurfaceReading;

    public sealed record Shade(Picture Scene, DepthRelight Compared) : SurfaceReading;

    public sealed record Fitted(
        UnitsNet.Length Reach,
        [property: Range(1, 256)] int Samples = 32) : SurfaceReading;

    public sealed record Exposure(Terrain Ground) : SurfaceReading {
        public Seq<(Vector3 Toward, float Light)> Suns { get; init; }
        public ExposureShare Share { get; init; }

        public Vector3 Up { get; init; } = Vector3.UnitZ;

        [Range(0d, double.Pi / 2d)] public UnitsNet.Angle Radius { get; init; } = UnitsNet.Angle.FromDegrees(0.2666m);

        [Range(0f, 1f)] public float Falloff { get; init; }

        [Range(1, 4096)][Usual(8d, 256d)] public int Rays { get; init; } = 64;

        [Range(0f, 0.995f)] public float Contrast { get; init; }

        [Range(0d, double.PositiveInfinity)][Usual(0d, 0.05d)] public UnitsNet.Length Lift { get; init; } = UnitsNet.Length.FromCentimeters(1);

        [Range(0d, double.PositiveInfinity)] public UnitsNet.Length Reach { get; init; } = UnitsNet.Length.FromKilometers(1);
    }
}

public enum ExposureShare {
    Received,
    Arrived,
    Shaded,
}

public sealed record ScenePlane(
    (double X, double Y, double Z) Origin, Vector3 Across, Vector3 Up) {
    public static ScenePlane Level { get; } = new((0d, 0d, 0d), Vector3.UnitX, Vector3.UnitY);

    public static ScenePlane Facing((double X, double Y, double Z) origin, Vector3 normal) {
        Vector3 across = Vector3.Cross(float.Abs(normal.Z) < 0.9f * normal.Length() ? Vector3.UnitZ : Vector3.UnitX, normal);
        return new(origin, across, Vector3.Cross(normal, across));
    }

    public (Vector3 Across, Vector3 Up) Axes {
        get {
            Vector3 across = Vector3.Normalize(Across);
            return (across, Vector3.Normalize(Up - Vector3.Dot(Up, across) * across));
        }
    }
}
