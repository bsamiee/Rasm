using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Depth;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Drafting : ProceduralField {
    public sealed record SurfaceMarks(ViewSurface View, Seq<SurfaceMark> Marks, MarkPaper Paper) : Drafting {
        [Description("Picture whose tone sets the ink, with what counts of its red, green and blue and the tones that take no ink and all of it")]
        public Option<(Picture Picture, Vector3 Weights, LevelRange Range)> Tone { get; init; }

        [Description("Power of the eye that spaces the tones between")]
        public float Gamma { get; init; } = 1f;
        public Vector4 Ground { get; init; }

        [Description("Color of a line along the edge of the marked surface, and its width in points of at least a pixel")]
        public Option<(Vector4 Color, float Width)> Outline { get; init; }

        [Description("Distance from the eye at which marks have faded")]
        public Option<UnitsNet.Length> Reach { get; init; }
        public uint Seed { get; init; }
    }

    [Description("Bands and lines of equal value over a picture of numbers, which may be coarser than the picture drawn")]
    public sealed record Bands(
        Picture Scalar, ChannelSource Channel, Isolines Contours, float LineWidth, float IndexWidth, RampTable Ramp, Vector4 Ink, Option<Picture> LabelMask = default) : Drafting {
        [Description("Light on each pixel in red, with the light that 0 and 1 of it stand for")]
        public Option<(Picture Picture, LevelRange Light)> Relief { get; init; }
    }
}

public sealed record Isolines(
    [property: Description("Level interval in meters for elevation or linear light for luminance, and in powers of ten between levels of a like ratio")][property: Range(0f,
        float.MaxValue, MinimumIsExclusive = true), Usual(0.05d, 5d)] float Interval = 0.1f,
    [property: Range(1, int.MaxValue)] int IndexEvery = 5,
    [property: Range(0f, 1f)] float BandFill = 0.5f) : IEffect<Isolines> {
    private static readonly Vector3 s_lamp = Vector3.Normalize(new(-1f, 1f, 1f));

    public static Isolines Default { get; } = new(Interval: 1f) {
        Range = new LevelRange(-10f, 10f),
        Ramp = Ramps.Sampled(static at => new Unicolour(ColourSpace.Rgb, 0.88d, 0.9d, 0.84d, 0.18d + 0.32d * (float)at), 0f, 1f),
        Ink = new Unicolour(ColourSpace.Rgb, 0.14d, 0.11d, 0.08d, 0.75d),
    };

    public static Seq<EffectLook<Isolines>> Looks { get; } = [
        new(nameof(Luminance), new Isolines { FollowsLight = true }),
        new(nameof(Elevation), Default),
        new("Shaded Elevation", Default with { Relief = 0.6f }),
    ];

    public ShortSideLength LineWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(1.6d));
    public ShortSideLength IndexWidth { get; init; } = ShortSideLength.Create(PixelExtent.Reference.Share(3.2d));
    [Description("Joins places of equal light in the picture, in place of equal height in the scene")] public bool FollowsLight { get; init; }
    [Description("Sets levels a like ratio apart in place of a like step, as stops of light. The range then starts above 0")] public bool Logarithmic { get; init; }
    public LevelRange Range { get; init; } = new(0f, 1f);
    public float Origin { get; init; }
    public ColorRamp Ramp { get; init; } = Ramps.Grayscale;
    public Unicolour Ink { get; init; } = Css.Black;

    [Description("Share by which light from the northwest shades the bands of a height")]
    [Range(0f, 1f)] public float Relief { get; init; }

    public EffectNeeds Needs => FollowsLight ? EffectNeeds.None : new() { Guides = [PlaneRole.Depth], OptionalGuides = Relief > 0f ? [PlaneRole.Normal] : [] };

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context)
        => from field in FollowsLight ? Luminance(input, context) : Elevation(context)
           from ramp in context.Ramp(Ramp)
           select Some(context.Layer(
               new Drafting.Bands(
                   field.Scalar, field.Channel, this,
                   (float)LineWidth.Pixels(context.Canvas), (float)IndexWidth.Pixels(context.Canvas),
                   ramp, context.Working.Linear(Ink)) { Relief = field.Relief },
               context.Encoded));

    private static Fin<(Picture Scalar, ChannelSource Channel, Option<(Picture Picture, LevelRange Light)> Relief)> Luminance(Picture input, EffectContext context)
        => (new Picture.Positional(
            new Picture.Point(context.Decoded(input), new ColorTransform.Affine(Gamut.Columns(rgb => new Vector3(Vector3.Dot(rgb, context.Working.Luminance))))),
            new PositionalOperation.Alpha(AlphaConvention.Straight)), ChannelSource.InputRed, Option<(Picture Picture, LevelRange Light)>.None);

    private Fin<(Picture Scalar, ChannelSource Channel, Option<(Picture Picture, LevelRange Light)> Relief)> Elevation(EffectContext context)
        => context.Surface.Map((Picture Scalar, ChannelSource Channel, Option<(Picture Picture, LevelRange Light)> Relief) (surface) => (surface.Positions, ChannelSource.InputBlue,
            Some((Picture: context.Field(new Shading.Measured(surface, new SurfaceReading.Lit([new EffectLamp.Distant(s_lamp, Vector3.One)]) { Ground = Vector3.UnitZ })), Light: new LevelRange(1f - Relief, 1f)))
                .Filter(_ => Relief > 0f)));
}

[Description("Plane a pattern lies on, across × up toward its viewer")]
public sealed record MarkSheet([property: Description("Place in the world its patterns start at, however far that lies from the view")] (double X, double Y, double Z) Origin, Vector3 Across, Vector3 Up) {
    public static MarkSheet Level { get; } = new((0d, 0d, 0d), Vector3.UnitX, Vector3.UnitY);
}

[Description("What marks lie on, and how large a unit of their pattern is")]
public closed record MarkPaper {
    [Description("Surfaces of a model, each under the plane of the sheet it faces most, as the floors and walls of a building")]
    public sealed record Model(MarkSheet Sheet) : MarkPaper {
        [Description("Power by which one plane gives way to the next on a turning surface, with zero changing at once")]
        public float Sharpness { get; init; }

        [Description("Plane of each cut, in the order the identities of the surface count them. The faces it opened are marked on it")]
        public Seq<MarkSheet> Cuts { get; init; }
    }

    [Description("The sheet alone, seen straight on through every surface")]
    public sealed record Plane(MarkSheet Sheet) : MarkPaper;

    [Description("The sheet itself, without an end, behind the surfaces in front of it")]
    public sealed record Ground(MarkSheet Sheet) : MarkPaper;

    [Description("The picture, whose marks stay in place as the model turns")]
    public sealed record Screen : MarkPaper;

    [Description("Length of a unit of the pattern in meters, or in points on the screen")]
    public float Unit { get; init; } = 1f;

    [Description("Points across a pixel, so a finer picture draws the same marks")]
    public float Pixel { get; init; } = 1f;

    [Description("Points below which a unit grows by its next step, with zero keeping one size")]
    public float Least { get; init; }

    [Range(2, int.MaxValue)] public int Growth { get; init; } = 2;

    [Description("Most steps a unit grows by, with none growing as far as the view asks")]
    public Option<uint> Steps { get; init; }

    [Description("Least share of the wider step across a pixel the narrower one counts for, so marks stay apart at a glancing angle")]
    [Range(0f, 1f)] public float Aspect { get; init; } = 0.2f;

    [Description("Units of the pattern over which an edge of a mark fades")]
    public float Softness { get; init; }

    [Description("Place in the world that positions and the camera are measured from, which lies beside the view")]
    public (double X, double Y, double Z) Scene { get; init; }

    [Description("Height of the view at what it looks at, which bounds how far a pattern grows. Without one the lens tells it")]
    public Option<UnitsNet.Length> Visible { get; init; }

    public static Model Spaced(float points) => new(MarkSheet.Level) { Unit = 1e-6f, Least = points };
}

[Description("Parallel lines, dashes, dots or strokes, with lengths in units of their pattern and widths as shares of their spacing")]
public sealed record HatchLines(UnitsNet.Angle Angle, [property: Range(0f, 1.414214f)] float Width) {
    public Vector2 Origin { get; init; }
    public float Spacing { get; init; } = 1f;

    [Description("Way along the line by which each next one begins later")]
    public float Shift { get; init; }

    [Description("Width in points at every distance, with zero taking the share of the spacing")]
    public float Pen { get; init; }

    [Range(0f, 0.5f)] public float Wander { get; init; }
    public float Wave { get; init; } = 2f;

    [Description("Lengths that repeat along each line, drawn above zero, left open below zero and a round dot at zero")]
    public Seq<float> Dashes { get; init; }

    [Description("Longest loose stroke in spacings, with zero drawing lines without ends")]
    [Range(0f, 256f)] public float Length { get; init; }

    [Range(0f, 1f)] public float Onset { get; init; }
    [Range(0f, 2f)] public float Full { get; init; } = 1f;
    [Description("Darkness below which strokes shorten too, so lines break into dashes and dots in the light")][Range(0f, 1f)] public float Breaking { get; init; }
    [Range(0f, 1f)] public float Jitter { get; init; }
    [Range(0f, 1f)] public float Shortening { get; init; }
    [Range(0f, 1f)] public float Thinning { get; init; }

    [Description("Share of the spacing in which a whole row of strokes lies away from its place")][Range(0f, 1f)] public float Unevenness { get; init; }
    [Description("Farthest a stroke turns away from its row to either side")] public UnitsNet.Angle Leaning { get; init; } = UnitsNet.Angle.Zero;
    [Description("Share of its width a stroke has where it begins and where it ends")] public Vector2 Pressure { get; init; }
    [Description("Share of its length over which a stroke gains its full width, and over which it loses it")] public Vector2 Taper { get; init; }
}

[Description("Lines in one ink, on every surface or on those of one material and one cutting plane")]
public sealed record SurfaceMark(HatchLines Lines, Vector4 Ink) {
    [Description("Number of a material, which the identities of the surface state")]
    public Option<uint> Material { get; init; }

    [Description("Cutting plane counted from one, with zero for surfaces no plane opened")]
    public Option<uint> Cut { get; init; }
}
