using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Drawing;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.Editing.Properties;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Film;
using Rasm.Imaging.Media;
using Rasm.Imaging.Painting;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Print;
using Rasm.Imaging.Relief;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Warping;
using UnitsNet;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PointSpread {
    [Description("Star a point in focus becomes as its light bends around the opening and all that stands in it")]
    public sealed record Diffraction(Cameras.Diffraction Star, Gamut Working) : PointSpread {
        [Description("Picture hung in the opening, by which light passes")] public Option<Picture> Opening { get; init; }
    }
    [Description("Light of a point out of focus, by the blur of red, green, blue and alpha in pixels")]
    public sealed record Bokeh(LensPupil Pupil, Vector4 Radii) : PointSpread {
        public LensGlass Glass { get; init; } = LensGlass.Default;

        [Description("Farthest of the four, with its side of the focus")]
        public float Widest => TensorPrimitives.MaxMagnitude([Radii.X, Radii.Y, Radii.Z, Radii.W]);
    }

    [Description("Most pixels between a point and where its light lands, across and down")]
    public Fin<int> Reach(PixelExtent frame)
        => this switch {
            Diffraction => int.Max(frame.ShortSide / 4, int.Min(frame.ShortSide, 128)) - 1,
            Bokeh bokeh => ImageFilter.TapsWithin(float.Abs(bokeh.Widest) * bokeh.Pupil.Reach).Map(static taps => taps / 2),
        };

    [Description("Where the light of one pixel lands. The frame is the whole picture, also where a part of it is drawn")]
    public Fin<Picture> Drawn(PixelExtent frame)
        => Reach(frame).Bind(static pixels => PixelExtent.Validated(2 * pixels + 1, 2 * pixels + 1)).Map(Picture (spread) => new Picture.Generated(spread, new ProceduralField.Spread(this, frame)));

    public Fin<Picture> Convolved(Picture light, PixelExtent frame, WrapMode border) => Drawn(frame).Map(Picture (spread) => new Picture.Convolved(light, spread, border));
}

[Description("Way a picture moved while it was exposed, in pixels, and the turn about its middle beside it, clockwise in radians")]
public sealed record ShakenBlur(Vector2 Way, float Turn = 0f);

[Description("Blur of a lens sharp in the middle and soft in the corners, by its deviation there in pixels. It grows with the square of the distance from the middle")]
public sealed record CornerBlur(float Deviation);

[Description("Blurs of the areas of a picture, side by side as the areas lie in it. Between their middles one passes into the next")]
public sealed record BlurSheet(Picture Spreads, int Columns, int Rows);

[Description("Blur of a picture: where the light of one pixel landed, no more than 255 pixels a side as PointSpread draws it, or how a blur alike or unlike all over came about")]
public readonly union Blur(Picture, ShakenBlur, CornerBlur, BlurSheet);

public closed record ImageFilter {
    public sealed record Gaussian(double SigmaX, double SigmaY, WrapMode Border) : ImageFilter {
        public Gaussian(double sigma, WrapMode border) : this(sigma, sigma, border) { }
    }
    [Description("Weighs the neighbors of each pixel by taps held row by row. The pixel itself stands on column Width / 2 and row Height / 2")]
    public sealed record Correlation(int Width, int Height, ImmutableArray<float> Weights, WrapMode Border) : ImageFilter;
    public sealed record AdaptiveSharpen(float Amount, float Radius, float Onset, float Ceiling, Gamut Working) : ImageFilter;
    public sealed record Dilate(int Width, int Height, ImmutableArray<float> Probe) : ImageFilter;
    public sealed record Crop(Rectangle Region) : ImageFilter;
    [Description("The picture at another size, averaged as light. An axis with fewer pixels than the picture has takes the first filter, one with more the second")]
    public sealed record Scale(PixelExtent Extent, Resampling Shrinking, Resampling Growing) : ImageFilter {
        public Scale(PixelExtent extent, Resampling filter) : this(extent, filter, filter) { }

        [Description("Part of the picture the whole result shows. All of it when empty")] public Option<Rectangle> Region { get; init; }
        [Description("Size of the whole result and the first pixel of this part in it, which holds the same pixels there")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("What lies beyond the sides of that part")] public (WrapMode Across, WrapMode Down) Border { get; init; } = (WrapMode.Clamp, WrapMode.Clamp);
        [Description("Averages the four lanes apart, as light that covers nothing needs. Pictures of numbers always are")] public bool Apart { get; init; }
    }
    public sealed record Residual(Picture Reference, Picture Estimate) : ImageFilter;
    [Description("Places of the picture that maps read, as shares of it downward and past its edges, for a chain that goes on from them")]
    public sealed record Traced(Warp Warp) : ImageFilter;
    public sealed record Transpose : ImageFilter;
    public sealed record CumulativeSum(int Axis, bool Exclusive) : ImageFilter;
    public sealed record NormalScores : ImageFilter;
    [Description("A picture whose light leaves where it was headed and spreads, as the air and the causes of a glare scatter it. Radian is the pixels for each radian in its middle")]
    public sealed record Glare(GlareScene Scene, double Radian, Gamut Working) : ImageFilter {
        [Description("Share of its light each place may spread")] public Option<Picture> From { get; init; }
        [Description("Meters to each surface, which the air reads")] public Option<Picture> Distance { get; init; }
        [Description("Dirt on the front of the lens")] public Option<Picture> Soil { get; init; }
        [Description("Size of the whole picture and the first pixel of this part in it")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light from afar, which this filter gathers over a halved copy of the whole picture. A part adds what is near to it")] public Option<Picture> Far { get; init; }
        [Description("Times the whole picture was halved to that copy")] public int Halvings { get; init; }
        [Description("Gives the light from afar of such a copy in place of the picture")] public bool Gathers { get; init; }
    }
    [Description("Light above a threshold, eased in over a knee. Alpha holds its brightness")]
    public sealed record BrightPass(float Threshold, float Knee) : ImageFilter {
        [Description("Stops by which clipped white was brighter than the picture holds")] public float Highlights { get; init; }
        [Description("Share of its light each place may give")] public Option<Picture> From { get; init; }
    }
    [Description("Light as a lens out of focus spreads it. Radius is the blur in pixels where nothing else states one, and the widest any place takes")]
    public sealed record Defocused(LensPupil Pupil, double Radius) : ImageFilter {
        [Description("Meters to what each place shows, in red, which the lens turns into a blur")]
        public Option<Picture> Depth { get; init; }
        [Description("Focus of the lens and the view it looks through")]
        public Option<(LensFocus Focus, LensProjection View)> Lens { get; init; }
        [Description("Smallest f-number of the lens, at which its opening and its glass are stated and from which they follow that of the focus. 0 where they are stated at the one it has")]
        public float Widest { get; init; }
        [Description("Shape and turn of its blades from stop to stop, where they were measured")] public IrisClosing Closing { get; init; } = new() { Stops = [] };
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
        [Description("Picture hung in the opening, by which light passes")] public Option<Picture> Opening { get; init; }
        [Description("Stops by which clipped white was brighter than the picture holds")] public float Highlights { get; init; }
        [Description("Most pixels from the middle of a blur to its rim")] public float Detail { get; init; } = 8f;
        [Description("The same for a light so bright that its blur shows by itself")] public float HighlightDetail { get; init; } = 32f;
        public WrapMode Border { get; init; } = WrapMode.Clamp;
        [Description("Size of the whole picture and the first pixel of this part in it. The radius and the view of the lens are those of the whole")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Light that spreads wide on either side of the focus and the blur of it, as this filter gives them of the whole picture. A part then reads what is near to it alone")]
        public HashMap<(bool Front, bool Radius), Picture> Far { get; init; }
        [Description("Times the whole picture was halved to that light")] public int Halvings { get; init; }
        [Description("Gives one of those pictures in place of the blurred one")] public Option<(bool Front, bool Radius)> Gives { get; init; }

        [Description("Every picture of far light it reads")]
        internal Seq<(bool Front, bool Radius)> Spreading {
            get {
                bool stated = Depth.IsSome || Radii.IsSome;
                bool before = stated ? Radii.IsSome || Strength.X > 0f : Radius < 0d;
                bool behind = stated || Share.IsSome || !before;
                return Seq((Front: true, Blurs: before), (Front: false, Blurs: behind)).Filter(static side => side.Blurs)
                    .Bind(static side => Seq((side.Front, Radius: false), (side.Front, Radius: true))).Strict();
            }
        }
    }
    [Description("Light smeared along a path through each place, in pixels from its middle to its end: one way everywhere, away from a center, around it, or along a picture of motion")]
    public sealed record Smeared(Vector2 Travel, Gamut Working) : ImageFilter {
        [Description("Place the zoom and the spin leave still, as a share of the picture")] public Vector2 Center { get; init; } = new(0.5f);
        [Description("Pixels the path adds away from the center at the rim, toward it below 0")] public float Zoom { get; init; }
        [Description("Pixels the path adds around the center at the rim")] public float Spin { get; init; }
        [Description("Power of the distance from the center by which zoom and spin grow, 1 for a turning or approaching picture")] public float Order { get; init; } = 1f;
        [Description("Shape of the rim through the corners, 1 a circle and 0 an ellipse with the sides of the picture")] public float Roundness { get; init; } = 1f;
        [Description("Exposure along the path, and in seconds over the picture of motion")] public Shutter Shutter { get; init; } = Shutter.Instant;
        [Description("Motion the light follows around its curves, and how its vectors read")] public Option<(Picture Vectors, shading_motion_field Field)> Motion { get; init; }
        [Description("Most pixels the motion carries light over the whole exposure")] public float Reach { get; init; } = float.PositiveInfinity;
        [Description("Share of the path at each place, from 0 to 1 in red")] public Option<Picture> Share { get; init; }
        [Description("Standard deviation of the light along the path as a share of its half, 16 for an even one")] public float Softness { get; init; } = 16f;
        [Description("Share of the light that parts into its wavelengths along the path")] public float Dispersion { get; init; }
        [Description("Share of its own light by which a place weighs less, which keeps a single bright pixel from flickering and dims it")] public float Steadiness { get; init; }
        [Description("What lies beyond the picture. Left out of the mean where unset")] public Option<WrapMode> Border { get; init; }
    }
    [Description("Moves that strokes of a brush lay over a picture, in short sides right and down. The picture itself tells its size alone")]
    public sealed record Brushwork(Seq<LiquifyStroke> Strokes) : ImageFilter {
        [Description("Whole picture the strokes were laid on, where this is a part of it")] public Option<PixelExtent> Canvas { get; init; }
    }
    [Description("A picture photographed on film, and shown")]
    public sealed record Photographed(FilmPhotograph Film, FilmRun Run, Gamut Working) : ImageFilter {
        [Description("What the film is exposed to")] public FilmLight Light { get; init; } = new FilmLight.Color();
        [Description("Stops of red, green and blue printer light added to each place of the print, and stops of contrast in alpha, as FilmPhotograph.Dodging states them")] public Option<Picture> Dodging { get; init; }
        [Description("What a caller holds already, each in place of all that leads to it")] public HashMap<FilmRole, Picture> Held { get; init; }
        [Description("What to give")] public FilmRole Wanted { get; init; } = FilmRole.Picture;
        [Description("Whether exposure, dodging, negative and print lie straight in their frame, as in a scan. Else they lie as the gate that shows the film holds this frame, and one given back makes the picture of the whole run")]
        public bool Straight { get; init; }
    }
    [Description("A finished picture as worn film shows it")]
    public sealed record Worn(WornFilm Film, FilmRun Run, Gamut Working) : ImageFilter;
    [Description("A picture as the film that sticks and burns at a time of its shot. Light passes it, 1 where no film is left, with the share of film in alpha. Photographed burns the dyes of a strip it holds")]
    public sealed record Burned(FilmBurn Burn, FilmRun Run) : ImageFilter {
        [Description("Heat of the whole frame, as FilmRole.Heat describes it. Worked out from the picture without it, which is then all of the frame")] public Option<Picture> Heat { get; init; }
        [Description("Gives that heat in place of the light")] public bool Heats { get; init; }
    }
    public sealed record Captured(SensorCapture Camera, HashSeed Frame, Gamut Working) : ImageFilter {
        [Description("Size of the whole picture and the first pixel of this part in it")]
        public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
        [Description("Infrared light on the sensor, in red")]
        public Option<Picture> Infrared { get; init; }
        [Description("Part of the light a flickering lamp gives")]
        public Option<Picture> Lamp { get; init; }
        [Description("Mean light of each column of the whole picture, which a smear lays over it, as this filter gives it of a small copy")]
        public Option<Picture> Columns { get; init; }
        public SensorResult Result { get; init; } = SensorResult.Picture;

        internal bool Measures => Result == SensorResult.Raw || Result == SensorResult.Columns;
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
        [Description("The picture this one is a part of: its size and the first pixel of the part in it, with a copy of it at any size, which tells how its tiles are equalized and what light its air has")]
        public Option<(PixelExtent Extent, Point Origin, Picture Overview, PixelExtent Size)> Whole { get; init; }

        [Description("Whether equalization or estimation of atmospheric light requires reading the whole picture before drawing a region")]
        public bool SurveysWholePicture => Equalization.IsSome || Haze.Exists(static haze => haze.Air.IsNone);

        [Description("The same tone where an effect draws a part of a picture")]
        internal Fin<LocalTone> In(Picture input, EffectContext context)
            => context.Window.Match(
                Some: held => SurveysWholePicture ? context.Entire(input).Map(whole => this with { Whole = Some((held.Extent, held.Origin, whole.Input, whole.Context.Extent)) })
                    : this with { Whole = Some((held.Extent, held.Origin, input, context.Extent)) },
                None: () => Fin.Succ(this));
    }
    public sealed record Extremum(double Radius, ExtremumShape Shape) : ImageFilter;
    [Description("Quiets grain of so many sizes, each twice as coarse as the one before. What stands out of the noise stays")]
    public sealed record NoiseReduction(float Luminance, float Chroma, int Levels) : ImageFilter {
        [Description("Noise known beforehand, as Measurement.Noise finds it. Measured in the picture where nothing is known")] public Option<NoiseProfile> Profile { get; init; }
        [Description("Share of the picture smooth enough to show noise alone")] public float SmoothShare { get; init; } = 0.25f;
        [Description("Light at which a channel stops recording")] public float Clipping { get; init; } = float.PositiveInfinity;
        [Description("Times both strengths at each place, in red. 0 leaves a place as it is")] public Option<Picture> Strength { get; init; }
    }
    [Description("Marks dust, scratches and dirt as the holes of a repair: dark ones in red, bright ones in green and either in alpha")]
    public sealed record Defects([property: Description("Stops a defect stands beyond its bounds before it counts")] float Threshold, Gamut Working) : ImageFilter {
        [Description("The frames before and after, which bound the picture in place of its own surroundings, each with the vectors that lead to it from this one and their trust. A frame without them lies as this one does")]
        public Option<((Picture Picture, Option<Picture> Motion) Before, (Picture Picture, Option<Picture> Motion) After)> Frames { get; init; }
        [Description("Pixels from the middle to the rim of the widest spot found in a picture alone")] public float Spots { get; init; } = 4f;
        [Description("Stops over which a mark comes in")] public float Softness { get; init; } = 0.25f;
        [Description("Times the texture around it a defect has to stand out, where 0 takes every spot")] public float Isolation { get; init; } = 6f;
        [Description("Pixels around a defect whose texture it is compared with")] public float Reach { get; init; } = 20f;
        [Description("Share in which dark defects are marked")] public float Dark { get; init; } = 1f;
        [Description("Share in which bright defects are marked")] public float Bright { get; init; } = 1f;
        [Description("Pixels by which each mark is widened")] public float Growth { get; init; } = 2f;
        [Description("Share of each place kept out of the search, in red. No mark grows into it")] public Option<Picture> Kept { get; init; }
    }
    [Description("Fills holes: from other pictures, from patches of the picture itself, or from the light around each where neither reaches. Holes hold the share of each pixel to replace, in alpha")]
    public sealed record Repair(Picture Holes) : ImageFilter {
        [Description("Pictures a hole is filled from, each pixel taking the one it trusts more. Two without patches, one beside them")] public Seq<RepairDonor> Donors { get; init; }
        [Description("Looks for what fits in the picture itself")] public Option<PatchSearch> Patches { get; init; }
        [Description("Where the grain of the picture arose, so grain from a darker place arrives as strong as it has to be")] public RepairStage Stage { get; init; } = RepairStage.Density;
        [Description("Light below which grain no longer shrinks with the light")] public float Black { get; init; } = 0.002f;
        [Description("Nearest keeps grain whole. The others place a donor between pixels and soften its grain")] public Sampling Sampling { get; init; } = Sampling.Nearest;
        [Description("Pixels across the widest hole, which decides how coarse a search starts and how far the light around a hole counts. All of the picture decides without it")] public Option<float> Widest { get; init; }
        [Description("Place of this picture in the whole one, so a part of it is filled as the whole is")] public Point Origin { get; init; }
        [Description("Strength of the grain laid where only the light around fills a hole, 1 as strong as that of the picture")] public float Grain { get; init; }
        [Description("Noise of the picture that grain is drawn by. Measured in all of it when unset")] public Option<NoiseProfile> Noise { get; init; }
        public RepairResult Result { get; init; } = RepairResult.Picture;

        internal bool Measures => Result != RepairResult.Picture;
    }
    [Description("Undoes a blur")]
    public sealed record Deblurred(Blur Blur) : ImageFilter {
        public const int MostTaps = 255;
        [Description("Pixels of the widest deviation a blur of the corners is undone for")] public const int MostDeviation = 21;
        [Description("Power of the noise against that of the picture. Detail the blur passed more weakly than this stays blurred")] public float Noise { get; init; } = 0.003f;
        [Description("Times the noise counts more in the finest detail")] public float Smoothness { get; init; } = 10f;
        [Description("Times the range of light around it by which a pixel may pass that range. 0 leaves no ringing and keeps points of light dim")] public float Overshoot { get; init; } = 0.5f;
        [Description("Light at which a channel stopped recording")] public float Clipping { get; init; } = float.PositiveInfinity;
        [Description("Rounds in which clipped light is found from what it spread over its surroundings")] public int Rounds { get; init; } = 4;
        public WrapMode Border { get; init; } = WrapMode.Clamp;
        [Description("Share of the lost detail that comes back at each place, in red. All of it when unset")] public Option<Picture> Strength { get; init; }
        [Description("Size of the whole picture and the first pixel of this part in it, for a blur that differs by place")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record FringeRemoval(float Radius, float Contrast, float Amount, float Hue, float HueWidth, Gamut Working) : ImageFilter;
    public sealed record FlickerRemoval(Picture Levels, Picture Steady, float Amount, float Limit) : ImageFilter;
    [Description("Parts a picture into a subject and what lies behind it, from a matte of any size")]
    public sealed record Foreground(Picture Matte, Masks.Foreground Edge) : ImageFilter {
        public ForegroundPart Part { get; init; } = ForegroundPart.Cutout;
        [Description("Premultiplied picture of any size that takes the place of what lay behind, for the composed part")] public Option<Picture> Scene { get; init; }
        [Description("The premultiplied subject once it is lit again, with the colors of what lay behind it. The picture gives both where none are stated")]
        public Option<(Picture Cutout, Picture Backdrop)> Lit { get; init; }
    }
    [Description("Calm patches along the form of the picture, as a broad dry brush leaves them")]
    public sealed record Flattened(Kuwahara Brush) : ImageFilter {
        [Description("Where the brush is as wide as stated, in red. Elsewhere it takes its least share")] public Option<Picture> Radii { get; init; }
        [Description("Region of each pixel as a whole number. A brush reads its own alone")] public Option<Picture> Regions { get; init; }
        [Description("Directions the brush lies along. Those of the picture itself without them")] public Option<Picture> Form { get; init; }
    }
    public sealed record EdgeResponse(EdgeOperator Operator) : ImageFilter;
    public sealed record Canny(float Low = 0.05f, float High = 0.1f, Option<float> Sigma = default, Option<int> HysteresisPasses = default, bool Perceptual = false) : ImageFilter {
        public const int MostHysteresisPasses = 20;
        public const float GreatestSigma = 16f;
    }
    public sealed record CoherentLines(float Width, float Threshold, float Softness, float Coherence, Vector4 Ink, Vector4 Paper, Gamut Working, double Smoothing = 1.5d) : ImageFilter {
        [Description("Light below which the paper fills with ink, 0 for lines alone")][Range(0d, 65504d)] public float Fill { get; init; }
        [Description("Directions the lines join along, as Printing.Form measures them. Those of the picture itself without them")] public Option<Picture> Form { get; init; }
    }
    public sealed record EdgeMatte(PositionalOperation.ThresholdMatte Matte, [property: Description("Pixels each way over which the slope of light is measured")] float Reach = 1f) : ImageFilter;
    public sealed record Hatched(Seq<HatchLayer> Layers, Vector4 Ink, Vector4 Paper, Gamut Working) : ImageFilter {
        [Description("Direction of the hand")] public Angle Hand { get; init; } = Angle.FromDegrees(45d);
        [Description("Share in which strokes turn along the form")][Range(0f, 1f)] public float Following { get; init; } = 1f;
        [Description("What the rows follow, stop at and move with")] public FormLead Lead { get; init; } = new();
        [Description("Pixels over which the form of the picture is averaged")] public double Smoothing { get; init; } = 1.5d;
        [Description("Share in which widths are set so that all layers together leave as much ink as the picture is dark")][Range(0f, 1f)] public float Toning { get; init; }
        [Description("Relief that moves the rows, and the pixels they move for its full slope")] public Option<(HatchRelief Kind, Picture Picture, float Bend)> Relief { get; init; }
        [Description("Least step of lightness or color taken for an outline where none is supplied, 0 to find none")][Range(0f, 1f)] public float Contrast { get; init; }
        [Description("Form the rows of each layer follow in place of the shared one, then its share of the tone in red and of its widths in green")]
        public Seq<(Option<Picture> Form, Option<Picture> Area)> Grounds { get; init; }
        [Description("Share of its distance a row can stray as it moves with the picture before it is laid again")][Range(0f, 1f)] public float Slack { get; init; } = 0.5f;
        public uint Seed { get; init; }
    }
    public sealed record Stippled(Stipple Dots, Gamut Working) : ImageFilter {
        [Description("What dots are drawn out along and move with")] public FormLead Lead { get; init; } = new();
        [Description("Shape of a dot in red over its square, drawn to the right, in place of a disc")] public Option<Picture> Stamp { get; init; }
        [Description("Places to begin from, as this filter gives them")] public Option<Picture> Start { get; init; }
        [Description("Gives a texel for each dot in place of the drawing: its place in pixels right and down, below 0 where there is none, and the pixels of full darkness it stands for")]
        public bool Places { get; init; }
    }
    [Description("Paint on a sheet. The picture and the painting are linear light of Rec.709")]
    public sealed record Painted(PaintedSheet Work) : ImageFilter {
        [Description("Height of the bare sheet in meters, in place of its tooth")] public Option<Picture> Relief { get; init; }
        [Description("Region of each pixel as a whole number. Paint stays inside its region")] public Option<Picture> Regions { get; init; }
        [Description("What strokes turn along, stop at and move with")] public FormLead Lead { get; init; } = new();
        [Description("Air over the wet sheet, in meters per second to the right and down")] public Option<Picture> Air { get; init; }
        [Description("Drawn strokes a step names by number: the pigment, water, load and coverage each leaves, then where and how the brush touches")]
        public Seq<(Picture Deposit, Option<Picture> Contact)> Strokes { get; init; }
        [Description("Gives the height of the paint in meters, its slope to the right and down and its roughness, in place of the painting")] public bool Surface { get; init; }
    }
    [Description("A picture behind a pane of glass that spans the canvas. Origin is where the filtered part of it starts")]
    public sealed record Glazed(Warping.Glass Pane, PixelExtent Canvas, Point Origin, Gamut Working) : ImageFilter;
    [Description("Measures the relief a picture holds, such as its normals, its open sky or the way water runs off it")]
    public sealed record ReliefMap(ReliefGrid Grid, ReliefMeasure Measure) : ImageFilter {
        public ReliefSource Source { get; init; } = new ReliefSource.Heights();
        [Description("Mesh the picture lies on. Sky, curvature and the way downhill then count in meters of its surface, each chart by its own texels, normals stand in its frame, and heights found from them keep each chart apart")]
        public Option<ReliefMesh> Mesh { get; init; }
    }
    [Description("A texture painted on a mesh, carried past the borders of its charts, so a smaller copy, a filter or a far view meets no gap there. Where the surface goes on in another chart its texels come from that one, turned as the surface is")]
    public sealed record Padded(ReliefMesh Mesh, [property: Description("Texels past a chart that are filled")][property: Range(0, 32768), Usual(2, 32)] int Reach = 16) : ImageFilter {
        [Description("Plane the texture holds. Normals and motion turn with the surface, and identifiers are taken whole. None for colors and numbers")] public Option<PlaneRole> Role { get; init; }
        [Description("The same texture on the tile the surface goes on in, the positions there, and where its corner lies in texels of this one. A model over more tiles takes one padding for each, with a reach of 0 after the first")]
        public Option<(Picture Painted, Picture Positions, Vector2 Corner)> Tile { get; init; }
    }
    [Description("Lines along the marks of other pictures, the first over the others. They lie on a paper or on a picture in linear light, as large as the filtered one")]
    public sealed record Outlines(params Seq<ContourLine> Lines) : ImageFilter {
        [Description("Meters to what each place shows, in red. It tells the nearer side of an edge from the farther one, and tapers and widths in the scene need it")] public Option<Picture> Depth { get; init; }
        [Description("Lens the depth is seen through. Without one it is seen in perspective, and no width can count in the scene")] public Option<LensProjection> Lens { get; init; }
        [Description("Light under the lines where no picture lies there")] public Vector4 Paper { get; init; }
        [Description("Picture under the lines")] public Option<Picture> Under { get; init; }
        [Description("Share of that picture that stays")][Range(0d, 1d)] public float Kept { get; init; } = 1f;
        [Description("Size of the whole picture and the first pixel of this part in it. The lens is that of the whole")] public Option<(PixelExtent Extent, Point Origin)> Window { get; init; }
    }
    public sealed record Guided(Picture Guide, int Radius, float Tolerance, Gamut Working) : ImageFilter {
        [Description("Weight of a step in color beside a step in light, 0 for light alone")] public float Color { get; init; } = 1f;
        [Description("Light added before the guide is read in stops, 0 to read light as it is")] public float Black { get; init; }
        [Description("Averages the red channel alone")] public bool Scalar { get; init; }
        [Description("Pixels a side that share one average. Follows the radius when empty")] public Option<int> Downsample { get; init; }
        public Option<Picture> Weights { get; init; }
    }

    [Description("Taps on both sides of a pixel and on it that a radius reaches")]
    internal static Fin<int> TapsWithin(double radius)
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

[Description("Noise of a camera, a film or a scan at one setting. Measured once, it serves every picture with the same noise and every part of one drawn in windows")]
public sealed record NoiseProfile(
    [property: Description("Variance added for each unit of light, from counting photons")][property: Range(0f, float.MaxValue, MinimumIsExclusive = true)] float Shot,
    [property: Description("Variance without light, from the electronics")][property: Range(0f, float.MaxValue)] float Read) {
    [Description("Power left at each size of grain, the finest first. Coarser grain than these stays. Measured in the picture when empty")]
    public Seq<NoisePower> Sizes { get; init; }

    [Description("Sizes of grain looked for where nobody states them")]
    internal const int Usual = 5;

    [Description("Noise of a picture of any size, found in squares spread over it. None where it shows no smooth place")]
    internal static IO<Option<NoiseProfile>> Found(PixelReader picture, IRenderer renderer, int sizes = Usual, float clipping = float.PositiveInfinity)
        => picture.Sampled(side: 1 << 10, most: 4).Bind(squares => renderer.Measured(Picture.Of(squares).Read(new Measurement.Noise(sizes) { ClippingLevel = clipping }).ToOption()));

    [Description("Noise alike at so many sizes, in place of one still to be measured")]
    internal static NoiseProfile Even(int sizes) => new(1f, 0f) { Sizes = toSeq(Enumerable.Repeat(new NoisePower(1f, 1f), sizes)).Strict() };
}

[Description("Power of noise at one size of grain, against that of noise alike at every size")]
public sealed record NoisePower([property: Range(0f, float.MaxValue)] float Light, [property: Range(0f, float.MaxValue)] float Color);

public sealed record RepairDonor(Picture Picture, [property: Description("The same thing at another moment, in place of something else that looks alike")] bool Recorded) {
    [Description("Pixels right and down from a hole to what fills it")] public Vector2 Offset { get; init; }
    [Description("Vectors from each pixel to its place in the picture, how they read, and the seconds along them")]
    public Option<(Picture Vectors, shading_motion_field Field, float Seconds)> Motion { get; init; }
}

[Description("Patches a hole is filled with, looked for from coarse to fine by how well their surroundings fit")]
public sealed record PatchSearch([property: Description("Pixels a patch may lie away")] float Reach) {
    [Description("Direction of the courses patches are taken from, as of brick, clockwise from the right")] public Angle Course { get; init; } = Angle.Zero;
    [Description("Pixels a patch may lie beside its own course. As far as it may lie away when empty")] public Option<float> Aside { get; init; }
    [Description("Pixels from the middle of a patch to its side, from 1 to 4")] public int Radius { get; init; } = 3;
    [Description("Say of a pixel already filled beside a recorded one where patches are compared")] public float Faith { get; init; } = 0.2f;
    [Description("Mismatch above that of the best patch, as a share of it, at which another keeps 1 / e of its say")] public float Spread { get; init; } = 0.5f;
    [Description("Rounds of search at each size, from 1 to 8")] public int Rounds { get; init; } = 3;
    [Description("Where patches may be taken from, above one half in red. Everywhere when empty")] public Option<Picture> Within { get; init; }
    [Description("Patches found before, as RepairResult.Places gives them, in place of a new search. A person moves one by its vector")] public Option<Picture> Places { get; init; }
    public uint Seed { get; init; }
}

[SmartEnum<string>]
public sealed partial class RepairStage {
    [Description("Noise of the electronics, as strong in shadow as in light")] public static readonly RepairStage Light = new("light");
    [Description("Grain of counted light, even in the square root")] public static readonly RepairStage Photons = new("photons");
    [Description("Grain of film and texture of a surface, which are shares of the light")] public static readonly RepairStage Density = new("density");
}

[SmartEnum]
public sealed partial class SensorResult {
    [Description("The finished picture")] public static readonly SensorResult Picture = new();
    [Description("Share of full scale each sensel reads, below 0 where noise falls under black")] public static readonly SensorResult Raw = new();
    [Description("Linear light at the rows of the raw picture")] public static readonly SensorResult Developed = new();
    [Description("Mean light of each column, which a smear lays over the picture")] public static readonly SensorResult Columns = new();
}

[SmartEnum]
public sealed partial class RepairResult {
    [Description("The picture with its holes filled")] public static readonly RepairResult Picture = new();
    [Description("Shares of each pixel that are its own, recorded at another moment, copied from another place, and left to the light around it")] public static readonly RepairResult Evidence = new();
    [Description("Pixels right and down from each pixel to the patch found for it, with 1 in the third lane where there is one")] public static readonly RepairResult Places = new();
}

[SmartEnum]
public sealed partial class ForegroundPart {
    [Description("The subject under its matte, over nothing")] public static readonly ForegroundPart Cutout = new();
    [Description("Colors of the subject everywhere, without what lay behind it")] public static readonly ForegroundPart Subject = new();
    [Description("Colors of what lay behind the subject")] public static readonly ForegroundPart Backdrop = new();
    [Description("Share of each pixel the subject covers, down to single hairs")] public static readonly ForegroundPart Coverage = new();
    [Description("The subject before another scene, whose light its edge takes in place of the old one's")] public static readonly ForegroundPart Composed = new();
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
