using System.Drawing;
using System.Globalization;
using System.Numerics;
using Rasm.Editing.Fields;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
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

    public sealed record Form(Picture Picture, float Smoothing) : Printing {
        public Seq<LiquifyStroke> Strokes { get; init; }
        public Option<Picture> Positions { get; init; }
        public Option<Picture> Normals { get; init; }
        public Option<Picture> Outlines { get; init; }
    }
}

public sealed partial record PrintScreen {
    public Option<UnitsNet.Length> Figure(PrintScreen other)
        => from first in Straight
           from second in other.Straight
           let repeat = ScreenTypes.imaging_screen_figure(first, second)
           where float.IsNormal(repeat)
           select UnitsNet.Length.FromMeters(repeat);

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
    public Option<string> Name { get; init; }
}

public sealed partial record PagePhotograph {
    public PanoramaProjection Lens { get; init; } = new PanoramaProjection.Rectilinear();

    public Fin<LensProjection> Projected(PixelExtent extent)
        => ViewWindow.Centered((float)(Focus.SensorHeight / Focus.FocalLength) * extent.Width / extent.Height, extent)
            .Bind(window => Lens.Of(new LensProjection.Rectilinear(extent, window)));
}

public sealed partial record WholeSheet {
    public WholeSheet Ripped(PaperRip rip, params Seq<RipPoint> line)
        => this with { Rips = Rips.Add(rip with { First = (uint)Points.Count, Count = line.Count }), Points = Points + line };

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
    // --- [PLATES]

    public Seq<(string Name, PrintPlate Plate)> Named() {
        Seq<string> names = Plates.Map(static plate => plate.Name.IfNone(() => Item.Of(plate.Ink).Name)).Strict();
        return names.Map((name, index) => (names.Take(index).Count(earlier => string.Equals(earlier, name, StringComparison.Ordinal)) switch {
            0 => name,
            var repeats => string.Create(CultureInfo.InvariantCulture, $"{name} {repeats + 1}"),
        }, Plates[index])).Strict();
    }

    public PrintProof EachPlate(Func<PrintPlate, PrintPlate> change) => this with { Plates = Plates.Map(change).Strict() };

    public PrintProof Inked(params Seq<PrintInk> inks)
        => Plates.IsEmpty ? this : this with {
            Plates = inks.Map((ink, index) => Plates[index % Plates.Count] with {
                Name = None,
                Ink = ink,
                Neutral = Plates.Find(plate => plate.Ink == ink).Map(static plate => plate.Neutral).IfNone(0f),
            }).Strict(),
        };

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

    public PrintProof AlongForm(int lead = 0, int stepsPerRow = 3) {
        int steps = int.Clamp(stepsPerRow, 1, 16);
        Seq<(int Run, int Rise, float Angle)> turns = toSeq(
            from rise in Enumerable.Range(0, steps + 1)
            from run in Enumerable.Range(-steps, 2 * steps + 1)
            where (rise > 0 || run > 0) && float.Round(float.Hypot(run, rise), MidpointRounding.ToEven) == steps
            let angle = float.Atan2(rise, run)
            orderby angle
            select (run, rise, angle)).Strict();
        HashMap<float, int> fields = toHashMap(AllScreens.Filter(Straight).Map(static screen => screen.Ruling).Distinct()
            .Map(static (ruling, index) => (ruling, int.Min(index, (int)imaging_screen_tile.fields - 1))));
        Angle leading = AllScreens.Skip(lead).Find(Straight).Map(static screen => screen.Angle).IfNone(Angle.Zero);
        return EachScreen(screen => Straight(screen) ? Followed(screen) : screen);

        static bool Straight(PrintScreen screen) => screen is { Layout: not ScreenLayout.Form, Ruling: > 0f } && screen.Drops.Size == UnitsNet.Length.Zero;

        PrintScreen Followed(PrintScreen screen) {
            float turned = (float)(screen.Angle - leading).Radians;
            (int run, int rise, _) = turns.MinBy(turn => float.Abs(float.Ieee754Remainder(turned - turn.Angle, float.Pi)));
            return screen with {
                Layout = ScreenLayout.Form,
                Field = fields[screen.Ruling],
                Angle = Angle.Zero,
                Run = run,
                Rise = rise,
                Ruling = screen.Ruling * float.Hypot(run, rise) / steps,
            };
        }
    }

    internal Seq<int> Fields => AllScreens.Filter(static screen => screen is { Layout: ScreenLayout.Form, Ruling: > 0f }).Map(static screen => screen.Field).Distinct().Strict();

    // --- [CHARTS]

    public Fin<Picture> Chart()
        => PixelExtent.Validated(1 << ((Plates.Count + 1) / 2), 1 << (Plates.Count / 2)).Map(Picture (extent) => new Picture.Generated(extent, new Printing.Overprints(this)));
}
