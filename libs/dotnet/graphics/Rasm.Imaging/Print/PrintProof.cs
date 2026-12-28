using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Filters;
using Rasm.Imaging.Media;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Warping;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.Imaging.Print;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Printing : PictureGenerator {
    public sealed record Stage(PrintedSheet Sheet, PrintStage Wanted) : Printing;

    public sealed record Rows(PrintedSheet Sheet, int Field) : Printing;

    public sealed record Bits(PrintedSheet Sheet, PlateSetter Setter, Point First, Seq<Picture> Labels) : Printing;

    public sealed record Overprints(PrintProof Print) : Printing;

    public sealed record Captured(SheetSurface Sheet, Vector2 Size, SheetCapture Capture, uint Page) : Printing;

    [Description("Directions rows run along, averaged over so many pixels: those of strokes, then of a surface, then of a normal map, and of the picture where none of them leads. None crosses an outline")]
    public sealed record Form(Picture Picture, float Smoothing) : Printing {
        public Seq<LiquifyStroke> Strokes { get; init; }
        public Option<Picture> Positions { get; init; }
        public Option<Picture> Normals { get; init; }
        public Option<Picture> Outlines { get; init; }
    }
}

public sealed partial record PrintScreen {
    [Description("Distance from repeat to repeat of the figure this screen makes with another where both print. The eye finds none under two pitches. None where the rows of either are not straight, and where the figure has no end, as with a screen of the same ruling and angle")]
    public Option<UnitsNet.Length> Figure(PrintScreen other)
        => from first in Straight
           from second in other.Straight
           let repeat = ScreenTypes.imaging_screen_figure(first, second)
           where float.IsNormal(repeat)
           select UnitsNet.Length.FromMeters(repeat);

    [Description("Angle to a second screen like this one at which their figure repeats after this distance")]
    public Option<Angle> TurnFor(UnitsNet.Length figure)
        => Straight.Map(static screen => Seq(0u, 1u, 2u).Map(which => ScreenTypes.imaging_screen_wave_vector(screen, which).Length()).Min(float.PositiveInfinity))
            .Map(marks => Angle.FromRadians(ScreenTypes.imaging_screen_turn(marks * (float)UnitsNet.Length.FromInches(1m).Meters, (float)figure.Meters)));

    private Option<imaging_print_screen> Straight
        => this is { Layout: ScreenLayout.Rows, Ruling: > 0f } && Drops.Size == UnitsNet.Length.Zero ? Some(new imaging_print_screen {
            ruling = Ruling,
            angle = (float)Angle.Radians,
            run = Run,
            rise = Rise,
            lattice = new() { aspect = Lattice.Aspect, stagger = Lattice.Stagger },
            mark = new() { growth = Mark.Growth, crossing = Mark.Crossing },
        }) : None;
}

public sealed partial record PrintPlate {
    [Description("Name the plate and its file carry, that of its ink where left out")]
    public Option<string> Name { get; init; }
}

public sealed partial record PagePhotograph {
    [Description("Lens the page is seen through. The straight one shows what its focus and its sensor take in")]
    public PanoramaProjection Lens { get; init; } = new PanoramaProjection.Rectilinear();

    [Description("The lens as it draws a photograph of this many pixels")]
    public Fin<LensProjection> Projected(PixelExtent extent)
        => from window in ViewWindow.Centered((float)(Focus.SensorHeight / Focus.FocalLength) * extent.Width / extent.Height, extent)
           from seen in Lens.Of(new LensProjection.Rectilinear(extent, window))
           select seen;
}

public sealed partial record WholeSheet {
    [Description("The sheet with one more rip along a line, drawn from the edge it starts at")]
    public WholeSheet Ripped(PaperRip rip, params Seq<RipPoint> line)
        => this with { Rips = Rips.Add(rip with { First = (uint)Points.Count, Count = line.Count }), Points = Points + line };

    [Description("The same sheet cut to another size. Folds, rips and fasteners keep their place on it, and their radii, widths and heights stay as they are")]
    public WholeSheet Sized(UnitsNet.Length width, UnitsNet.Length height) {
        (double across, double down) = (width / Paper.SizeWidth, height / Paper.SizeHeight);
        return this with {
            Paper = Paper with {
                SizeWidth = width,
                SizeHeight = height,
                PlateMark = Paper.PlateMark with {
                    CenterAcross = Paper.PlateMark.CenterAcross * across,
                    CenterDown = Paper.PlateMark.CenterDown * down,
                    SizeWidth = Paper.PlateMark.SizeWidth * across,
                    SizeHeight = Paper.PlateMark.SizeHeight * down,
                },
                Burn = Paper.Burn with { CenterAcross = Paper.Burn.CenterAcross * across, CenterDown = Paper.Burn.CenterDown * down },
            },
            Folds = Folds.Map(fold => fold with { FromX = fold.FromX * across, FromY = fold.FromY * down, ToX = fold.ToX * across, ToY = fold.ToY * down }).Strict(),
            Curls = Curls.Map(curl => curl with {
                FromAcross = curl.FromAcross * across,
                FromDown = curl.FromDown * down,
                ToAcross = curl.ToAcross * across,
                ToDown = curl.ToDown * down,
            }).Strict(),
            Points = Points.Map(point => point with { PlaceAcross = point.PlaceAcross * across, PlaceDown = point.PlaceDown * down }).Strict(),
            Fasteners = Fasteners.Map(fastener => fastener with { CenterAcross = fastener.CenterAcross * across, CenterDown = fastener.CenterDown * down }).Strict(),
        };
    }
}

public sealed partial record PrintProof {
    private const float StepsToARow = 3f;
    private static readonly Seq<(int Run, int Rise)> s_turns = [(3, 0), (3, 1), (2, 2), (1, 3), (0, 3), (-1, 3), (-2, 2), (-3, 1)];

    // --- [PLATES]

    [Description("Plates in print order by the name their files carry, with a number after one that repeats")]
    public Seq<(string Name, PrintPlate Plate)> Named() {
        Seq<string> names = Plates.Map(static plate => plate.Name.IfNone(() => Item.Of(plate.Ink).Name)).Strict();
        return names.Map((name, index) => (names.Take(index).Count(earlier => string.Equals(earlier, name, StringComparison.Ordinal)) switch {
            0 => name,
            var repeats => string.Create(CultureInfo.InvariantCulture, $"{name} {repeats + 1}"),
        }, Plates[index])).Strict();
    }

    public PrintProof EachPlate(Func<PrintPlate, PrintPlate> change) => this with { Plates = Plates.Map(change).Strict() };

    [Description("A plate for each ink, on the screens and press units in place. An ink that already prints neutrals goes on doing so")]
    public PrintProof Inked(params Seq<PrintInk> inks)
        => Plates.IsEmpty ? this : this with {
            Plates = inks.Map((ink, index) => Plates[index % Plates.Count] with {
                Name = None,
                Ink = ink,
                Neutral = Plates.Find(plate => plate.Ink == ink).Map(static plate => plate.Neutral).IfNone(0f),
            }).Strict(),
        };

    [Description("Colors on white in place of the inks, first plate first")]
    public PrintProof Colored(Seq<Unicolour> colors)
        => this with {
            Plates = Plates.Map((plate, index) => colors.At(index).Map(color => plate with {
                Ink = plate.Ink with {
                    Printed = SampledSpectrum.WhiteBoard,
                    Sheet = SampledSpectrum.WhiteBoard,
                    Density = Dye(color),
                    Fluorescence = plate.Ink.Fluorescence with { Efficiency = 0f },
                    Metal = plate.Ink.Metal with { Cover = 0f },
                    Measured = InkMeasurementFlags.None,
                },
            }).IfNone(plate)).Strict(),
        };

    public PrintProof On(Unicolour paper) {
        Vector3 dye = Dye(paper);
        return this with {
            Process = Process with { Stock = Process.Stock with { Reflectance = SampledSpectrum.WhiteBoard, DyeRed = dye.X, DyeGreen = dye.Y, DyeBlue = dye.Z } },
        };
    }

    [Description("Inks laid without a fault of the press on a sheet without tooth, as a clean halftone")]
    public PrintProof Faultless()
        => EachPlate(static plate => plate with {
            Ink = plate.Ink with { Refusal = 0f },
            Press = plate.Press with {
                Raggedness = UnitsNet.Length.Zero,
                Rim = UnitsNet.Length.Zero,
                RimGain = 0f,
                GapLoss = 0f,
                Rounding = UnitsNet.Length.Zero,
                Bite = UnitsNet.Length.Zero,
                Starvation = 0f,
                LeanRight = 0f,
                LeanDown = 0f,
                Dryness = 0f,
                Wear = UnitsNet.Length.Zero,
                Misregistration = UnitsNet.Length.Zero,
                Skew = Angle.Zero,
                SlurRight = UnitsNet.Length.Zero,
                SlurDown = UnitsNet.Length.Zero,
                Ghost = 0f,
                Feed = new(),
                Mottle = new(),
                Streaks = new(),
                Chatter = new(),
                Wash = new(),
                Splatter = new(),
            },
            OffsetRight = UnitsNet.Length.Zero,
            OffsetDown = UnitsNet.Length.Zero,
            Turn = Angle.Zero,
            Stretch = 0f,
        }) with {
            Process = Process with {
                Stock = Process.Stock with {
                    Tooth = Process.Stock.Tooth with { Height = UnitsNet.Length.Zero, Mark = UnitsNet.Length.Zero },
                    Grade = Process.Stock.Grade with { Formation = 0f },
                    Flecks = Process.Stock.Flecks with { Scattered = new() },
                },
            },
        };

    private static Vector3 Dye(Unicolour color)
        => -Vector3.Log(Vector3.Clamp(Gamut.StandardRgb.Linear(color).AsVector3(), new Vector3(1e-3f), Vector3.One)) / float.Log(10f);

    // --- [FORM]

    private Seq<PrintScreen> AllScreens => Plates.Map(static plate => plate.Screen) + Screens;

    internal PrintProof EachScreen(Func<PrintScreen, PrintScreen> change)
        => EachPlate(plate => plate with { Screen = change(plate.Screen) }) with { Screens = Screens.Map(change).Strict() };

    [Description("Rows of every screen along the form of what is drawn. Plates of one ruling share their rows and so begin and end them together. The leading plate runs along the form, and each other plate keeps its angle to it as nearly as whole steps of those rows allow, so the rosette holds where they bend")]
    public PrintProof AlongForm(int lead = 0) {
        HashMap<float, int> fields = toHashMap(AllScreens.Filter(Straight).Map(static screen => screen.Ruling).Distinct()
            .Map(static (ruling, index) => (ruling, int.Min(index, (int)imaging_screen_tile.fields - 1))));
        Angle leading = AllScreens.Skip(lead).Find(Straight).Map(static screen => screen.Angle).IfNone(Angle.Zero);
        return EachScreen(screen => Straight(screen) ? Followed(screen) : screen);

        static bool Straight(PrintScreen screen) => screen is { Layout: not ScreenLayout.Form, Ruling: > 0f } && screen.Drops.Size == UnitsNet.Length.Zero;

        PrintScreen Followed(PrintScreen screen) {
            float turned = (float)(screen.Angle - leading).Radians;
            (int run, int rise) = s_turns.MinBy(turn => float.Abs(float.Ieee754Remainder(turned - float.Atan2(turn.Rise, turn.Run), float.Pi)));
            return screen with {
                Layout = ScreenLayout.Form,
                Field = fields[screen.Ruling],
                Angle = Angle.Zero,
                Run = run,
                Rise = rise,
                Ruling = screen.Ruling * float.Hypot(run, rise) / StepsToARow,
            };
        }
    }

    [Description("Fields of rows the screens follow, none where every screen stands straight")]
    internal Seq<int> Fields => AllScreens.Filter(static screen => screen is { Layout: ScreenLayout.Form, Ruling: > 0f }).Map(static screen => screen.Field).Distinct().Strict();

    // --- [CHARTS]

    [Description("Color of every combination of solids. The bits of a pixel's number, row by row, say which plates print")]
    public Fin<Picture> Chart()
        => PixelExtent.Validated(1 << ((Plates.Count + 1) / 2), 1 << (Plates.Count / 2)).Map(Picture (extent) => new Picture.Generated(extent, new Printing.Overprints(this)));
}
