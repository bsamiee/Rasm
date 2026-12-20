using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Presentation;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Input;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Media;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Plotting;
using Rasm.Presentation.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [COMPOSITION] ---------------------------------------------------------------------

[SmartEnum<int>]
internal sealed partial class WaveformSignal {
    public static readonly WaveformSignal Red = new(0);
    public static readonly WaveformSignal Green = new(1);
    public static readonly WaveformSignal Blue = new(2);
    public static readonly WaveformSignal Luma = new(3);
    public static readonly WaveformSignal Rgb = new(4);
}

internal static class ToneScope {
    private static readonly Key s_picture = new Key.Named(nameof(LevelsReading.PictureHistogram));
    private static readonly Key s_source = new Key.Named(nameof(LevelsReading.Luma));
    private static readonly Key s_field = new Key.Named(nameof(LevelsReading.ScopePlot));
    private static readonly Notation s_stops = new Notation.Number(0) { Signed = true };
    private static readonly Notation s_probeStops = new Notation.Number(3) { Signed = true };
    private static readonly Notation s_count = new Notation.Number(0);
    private static readonly StyleRole s_plot = new();
    private static readonly StyleRole s_density = new(StyleRole.Series);
    private static readonly StyleRole s_channel = new(StyleRole.Series);
    private static readonly StyleRole s_signal = new(StyleRole.Series);
    private static readonly StyleRole s_sourceLine = new(StyleRole.Series);
    private static readonly StyleRole s_reference = new(StyleRole.Grid);
    private static readonly StyleRole s_white = new(StyleRole.Grid);
    private static readonly StyleRole s_probe = new(StyleRole.Crosshair);
    private static readonly StyleRole s_target = new();
    private static readonly StyleRole s_targetGamut = new();
    private static readonly Seq<WaveformSignal> s_channels = [WaveformSignal.Red, WaveformSignal.Green, WaveformSignal.Blue];
    private static readonly ColorValue s_red = ChannelInk("#EF8E83", "#A32D21");
    private static readonly ColorValue s_green = ChannelInk("#A4D092", "#39652C");
    private static readonly ColorValue s_blue = ChannelInk("#89B8EF", "#24588E");
    private static readonly Seq<(ScopeKind Kind, WaveformSignal Signal)> s_modes = [
        (ScopeKind.Histogram, WaveformSignal.Luma),
        (ScopeKind.Histogram, WaveformSignal.Rgb),
        (ScopeKind.Waveform, WaveformSignal.Luma),
        .. s_channels.Map(static signal => (ScopeKind.Waveform, signal)),
        (ScopeKind.Vectorscope, WaveformSignal.Luma),
        (ScopeKind.Chromaticity, WaveformSignal.Luma),
    ];
    private static readonly Func<Observer, Seq<Figure>> s_locus = memoUnsafe(static (Observer observer) => observer.ColorMatching
        .Map(static rows => Seq<Figure>(new Figure.Path(toSeq(rows).Choose(static row => {
            Vector3 xyz = row.Matching;
            float total = xyz.X + xyz.Y + xyz.Z;
            return total > 0f ? Some(new Vector2(xyz.X / total, xyz.Y / total)) : None;
        }).Strict()) { Closed = true })).IfFail([]));
    private static readonly StyleSheet s_styles = new([
        (s_plot, ViewStyle.Unpainted with {
            Clip = Rasm.Presentation.Styling.Clipping.Content,
            Within = [
                (StyleRole.Grid, Line(0.16f, 0.75f)),
                (StyleRole.GridFine, Line(0.08f, 0.65f)),
                (StyleRole.Tick, ViewStyle.Unpainted with {
                    Text = DarkroomInterface.Inked(Fraction.Create(0.78f)),
                    Lengths = [(StyleLength.Spacing, new Metric.Controls(0.85f)), (StyleLength.Gap, Gap.Inner)],
                }),
            ],
        }),
        (s_density, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.52f)))) }),
        (s_channel, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Data())), Lengths = [(StyleLength.Stroke, new Metric.Stems(1.5f))] }),
        (s_signal, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Data())) }),
        (s_sourceLine, Line(0.81f, 1f)),
        (s_reference, Line(0.44f, 0.85f)),
        (s_white, Line(0.38f, 0.85f) with {
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.38f))) {
                Cap = SKStrokeCap.Butt, Patterns = [Seq<PathEffect>(PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail())],
            }),
        }),
        (s_probe, Line(0.68f, 1f)),
        (s_target, ViewStyle.Unpainted with { Text = DarkroomInterface.Inked(Fraction.Create(0.78f)) }),
        (s_targetGamut, Line(0.29f, 1f)),
    ]);

    private static ViewStyle Line(float opacity, float width) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Clamped(opacity))) { Cap = SKStrokeCap.Butt }),
        Lengths = [(StyleLength.Stroke, new Metric.Stems(width))],
    };

    internal static Seq<Row<DarkroomState>> Rows(DarkroomState room, SKSize size)
        => [
            Row.Choose<DarkroomState, (ScopeKind Kind, WaveformSignal Signal)>(DarkroomWords.Write(LocalText.Culture, "Strip.Scope"), static _ => s_modes,
                static (state, mode) => state with { View = state.View with { Scope = mode.Kind, Waveform = mode.Signal, ScopeColumn = None } }) with {
                Icon = DarkroomPanes.IconFor("Levels"),
                Name = None,
                Help = Title(LocalText.Culture, (room.View.Scope, room.View.Waveform)),
                Face = static (_, mode) => new Item<(ScopeKind, WaveformSignal)>(Title(LocalText.Culture, mode)),
            },
            room.Picture.Levels.Match<Row<DarkroomState>>(
                Some: levels => new Field<DarkroomState, float>(LightPoint.Light) {
                    Name = None,
                    Arrangement = new Arrangement.Frames(),
                    Control = new FieldForm<float>.Drawn(exposure => Expanded(room, levels, exposure, size)),
                },
                None: () => Row.Show<DarkroomState>(Title(LocalText.Culture, (room.View.Scope, room.View.Waveform)),
                    _ => Status(room.Picture, LocalText.Culture) with { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(size.Width), DarkroomInterface.Fixed(size.Height)) })),
            Row.Change(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static (DarkroomState state) => state.Tooled(None)),
        ];

    internal static Seq<View> Clipping(PictureReading picture, CultureInfo culture, bool compact = false)
        => picture.LevelsPending ? [Status(picture, culture)]
            : picture.Levels.Bind(static levels => levels.Clipping).Map(clipped =>
                compact ? Seq<View>(Clipped("Levels.Highlights", clipped.Highlights, culture))
                    : Seq<View>(Clipped("Levels.Shadows", clipped.Shadows, culture), Clipped("Levels.Highlights", clipped.Highlights, culture))).IfNone([]);

    private static View.Text Clipped(string key, Fraction share, CultureInfo culture) {
        double percent = 100d * (float)share;
        return new View.Text(DarkroomWords.Write(culture, key, ("percent", percent is > 0d and < 0.1d
            ? DarkroomWords.Write(culture, "Levels.LessThan", ("limit", 0.1d))
            : double.Round(percent, 1, MidpointRounding.AwayFromZero).ToString("0.#", culture)))) {
            Role = TypeRole.Note, MaxLines = 1,
            Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, "Levels.ClippingHint")) },
        };
    }

    internal static Scale ExposureScale(Domain<float> domain)
        => (domain is Domain<float>.Measured measured ? measured.Scale : PicturePart.LightStops) with {
            Notation = PicturePart.Stops with { Decimals = 2 },
            Step = 0.01d,
        };

    internal static Chart Histogram(LevelsReading levels, Bound<float> exposure, bool compact, Option<IO<Unit>> activated = default,
        bool rgb = false) {
        CultureInfo culture = exposure.Format.Culture;
        AxisRange stops = compact ? ScopeKind.Stops : ScopeKind.HistogramStops;
        int bins = int.CreateChecked(stops.Span * ScopeKind.BinsPerStop);
        const float HalfBin = 0.5f / ScopeKind.BinsPerStop;
        AxisRange centers = AxisRange.Validated(stops.From + HalfBin, stops.To - HalfBin).ThrowIfFail();
        (Samples picture, Samples reference) = levels.Luma(compact);
        Seq<(int Index, string Name, Samples Counts, Option<ColorValue> Color)> channels = rgb
            ? s_channels.Choose(signal => levels.PictureHistogram.At(signal.Key).Map(counts => (
                signal.Key, DarkroomWords.Write(culture, SignalName(signal)), counts, Some(SignalInk(signal))))).Strict()
            : [];
        float peak = rgb ? channels.Map(static channel => Peak(channel.Counts.Reach)).DefaultIfEmpty(1f).Max()
            : Peak(picture.Reach.Joined(reference.Reach));
        AxisRange heights = AxisRange.Validated(0f, peak).ThrowIfFail();
        PlotPlane.Cartesian plane = new(new Axis.Linear(stops) { Notation = s_stops },
            new Axis.Linear(heights) { Exponent = Factor.Clamped(0.5f), Notation = s_count });
        Scale light = ExposureScale(exposure.Domain);
        Figure density = compact
            ? new Figure.Bars(centers, picture) { MinimumPixels = Factor.Clamped(1.4f) }
            : new Figure.Curve(centers, picture) { Fill = new Floor.Baseline(0f), Interpolation = Interpolation.Monotone };
        Seq<Series> series = rgb ? channels.Map(channel => new Series(new Key.Ordinal((uint)channel.Index), channel.Name, new Figure.Curve(centers, channel.Counts) {
            Interpolation = Interpolation.Monotone,
        }) { Role = s_channel, Color = channel.Color }) : [
            new Series(s_picture, DarkroomWords.Write(culture, "Levels.Current"), density) { Role = s_density },
            new Series(s_source, DarkroomWords.Write(culture, "Levels.Formation"), new Figure.Curve(centers, reference) {
                Interpolation = Interpolation.Monotone,
            }) { Role = s_sourceLine },
        ];
        return new Chart(series) {
            Plane = plane,
            Guides = Some(Seq(new Guide(PhysicalAxis.Horizontal) {
                Ticks = toSeq(Range(int.CreateChecked(stops.Low), int.CreateChecked(stops.Span) + 1))
                    .Map(stop => (Value: (float)stop, Major: stop % (compact ? ScopeKind.ContourInterval : 2 * ScopeKind.ContourInterval) is 0)),
                Format = Some<Func<float, string>>(at => exposure.Format.Write(s_stops, at)),
            })),
            Annotations = [
                Pin(plane, Grid(PhysicalAxis.Horizontal, 0f, s_reference)),
                Pin(plane, Grid(PhysicalAxis.Horizontal, LevelsReading.DisplayWhite, s_white)),
            ],
            PlotStyle = new(s_plot) { Rules = s_styles },
            ShowLegend = false,
            Probe = Some<Func<PlotPlane, Nearest, View>>((frame, nearest) =>
                (nearest.Position || series.Choose(line => nearest.Data.Find(line.Key).Map(static sample => sample.Value)).Head)
                .Map(at => int.Clamp(int.CreateSaturating((at.X - stops.Low) * ScopeKind.BinsPerStop), 0, bins - 1))
                .Map(bin => Readout(frame, new Vector2(centers.Low + (float)bin / ScopeKind.BinsPerStop, 0f), Reading(bin), horizontal: false))
                .IfNone(static () => new View.Layers())),
            Interaction = new Part.Drag<float>(exposure with { Domain = new Domain<float>.Measured(light) }, new Grips<float>(
                _ => [new Grip(Key.Slot.Handle, new Vector2(0f, heights.Mid))],
                (value, moved, _) => (moved.Head.Map(grip => (float)light.Nearest(value + grip.At.X).At).IfNone(value), [])) {
                Placed = static (value, _, _) => Some((value, Key.Slot.Handle)),
                Incremented = Some<Func<float, Key, int, Gear, Option<float>>>((value, _, steps, gear) => Some((float)light.Nudged(value, steps, gear))),
                Assigned = Some<Func<float, Key, double, Option<float>>>((_, _, value) => Some((float)light.Nearest(value).At)),
            }) {
                Activated = activated.Map<Func<SKRect, IO<Unit>>>(run => _ => run),
                Ground = CursorShape.Resizing(PhysicalAxis.Horizontal),
                Face = (_, _) => new View.Layers {
                    Spoken = Accessible.Derived with {
                        Role = AccessRole.Slider,
                        Value = exposure.Value.Map<AccessValue>(value => new AccessValue.Ranged(value, light.Low.At, light.High.At) {
                            Description = exposure.Format.Write(light.Notation, value),
                        }),
                    }
                },
            },
        };

        View Reading(int bin) => new View.Flex(PhysicalAxis.Vertical, [
            Note(BinName(bin)),
            .. (rgb ? channels.Choose(channel => Label(channel.Name, bin, Some(channel.Index))) :
                Seq(Label(DarkroomWords.Write(culture, "Levels.Look"), bin),
                    Label(DarkroomWords.Write(culture, "Levels.Source"), bin, formed: true)).Somes()).Map(Note),
        ]) { Style = new(StyleRole.Readout), Gap = Gap.Inner };

        string BinName(int bin) => (bin, compact) switch {
            (0, _) => Describe("Levels.BelowStop", stops.Low + 2f * HalfBin),
            (_, false) when bin == bins - 1 => Describe("Levels.AtOrAboveStop", stops.High - 2f * HalfBin),
            _ => Describe("Levels.HistogramReading", centers.Low + (float)bin / ScopeKind.BinsPerStop),
        };

        string Describe(string key, float stop) => DarkroomWords.Write(culture, key, ("stop", exposure.Format.Write(s_probeStops, stop)));

        Option<string> Label(string signal, int bin, Option<int> channel = default, bool formed = false)
            => levels.Count(bin, channel, formed)
                .Map(count => DarkroomWords.Write(culture, "Levels.Count", ("signal", signal), ("count", exposure.Format.Write(s_count, count))));

        static View Note(string text) => new View.Text(text) { Role = TypeRole.Note, MaxLines = 1 };
    }

    internal static Fin<Figure.Field> Density(int columns, int rows, ReadOnlyMemory<float> values) {
        Samples counts = new(values);
        return Figure.Field.Validated(columns, rows, counts)
            .Map(field => field with {
                Intensity = new Axis.Linear(AxisRange.Validated(0f, Peak(counts.Reach)).ThrowIfFail()) {
                    Exponent = Factor.Clamped(0.3f), Notation = s_count,
                }
            });
    }

    private static View.Flex Expanded(DarkroomState room, LevelsReading levels, Bound<float> exposure, SKSize size) {
        ScopeKind scope = room.View.Scope;
        CultureInfo culture = exposure.Format.Culture;
        bool rgb = room.View.Waveform == WaveformSignal.Rgb;
        View chart = scope == ScopeKind.Histogram ? Histogram(levels, exposure, compact: false, rgb: rgb) with {
            Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, rgb ? "Levels.RgbHint" : "Levels.HistogramHint")) },
        }
            : levels.ScopePlot.Filter(held => held.Kind == scope).Bind(held => held.Fields
                .At(held.Specification is Scope.Waveform ? room.View.Waveform.Key : 0)
                .Map<View>(plot => FieldChart(room, held.Specification, plot, exposure.Format)))
                .IfNone(() => Status(room.Picture, culture));
        Seq<View> info = [new View.Text(Title(culture, (scope, room.View.Waveform))) {
            Role = TypeRole.Note, MaxLines = 1,
        }.Stretched(PhysicalAxis.Horizontal), .. Clipping(room.Picture, culture)];
        View captions = new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, info) { Align = UnitPoint.Center, Gap = Gap.Inset },
            new View.Flex(PhysicalAxis.Vertical, info) { Gap = Gap.Inner }) { Along = PhysicalAxis.Horizontal };
        return new View.Flex(PhysicalAxis.Vertical,
            chart with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(size.Height)) }, captions) {
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(size.Width), Sizing.Content),
            Gap = Gap.Inner,
        };
    }

    internal static View Status(PictureReading picture, CultureInfo culture)
        => Status(culture, picture.Frame.IsNone ? "Levels.NoPicture" : picture.LevelsPending ? "Levels.Waiting" : "Levels.Unavailable");

    internal static View Status(CultureInfo culture, string key)
        => new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.Write(culture, key)) {
            Role = TypeRole.Note, MaxLines = 2,
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
        }) { Align = UnitPoint.Center };

    private static Chart FieldChart(DarkroomState room, Scope scope, Figure.Field plot, QuantityFormat format) {
        Notation signed = new Notation.Number { Signed = true };
        Notation chroma = new Notation.Number();
        WaveformSignal signal = room.View.Waveform;
        (PlotPlane.Cartesian Plane, string X, string Y) read = scope switch {
            Scope.Waveform => (new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Unit) { Notation = Scale.Percent.Notation },
                new Axis.Linear(AxisRange.Unit) { Notation = Scale.Percent.Notation }), "Levels.Position", SignalName(signal)),
            Scope.Vectorscope vector => (
                new PlotPlane.Cartesian(new Axis.Linear(Symmetric(vector.Reach)) { Notation = signed }, new Axis.Linear(Symmetric(vector.Reach)) { Notation = signed }),
                "Levels.Cb", "Levels.Cr"),
            Scope.Chromaticity xy => (
                new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Unit) { Notation = chroma }, new Axis.Linear(AxisRange.Unit) { Notation = chroma }),
                "Levels.CieX", "Levels.CieY"),
            Scope.Histogram => (PlotPlane.Cartesian.Unit, "Levels.Histogram", "Levels.Signal"),
        };
        string Words(string key) => DarkroomWords.Write(format.Culture, key);
        PlotPlane.Cartesian axes = scope is Scope.Waveform ? read.Plane : read.Plane with { FrameAspect = Factor.Unit };
        Seq<Pinned> reference = scope switch {
            Scope.Vectorscope vector => Targets(vector, axes),
            Scope.Chromaticity xy => Primaries(xy.Signal.Gamut).Map(shape => Pin(axes, shape)),
            Scope.Histogram or Scope.Waveform => [],
        };
        ColorValue ink = scope is Scope.Waveform ? SignalInk(signal) : DarkroomInterface.Inked(Fraction.Create(0.74f));
        return new Chart(new Series(s_field, Words(read.X) + " / " + Words(read.Y), plot) { Role = s_signal, Color = ink }) {
            Plane = axes,
            Guides = Some(Seq(new Guide(PhysicalAxis.Horizontal) { Title = Words(read.X) }, new Guide(PhysicalAxis.Vertical) { Title = Words(read.Y) })),
            Annotations = reference,
            PlotStyle = new(s_plot) { Rules = s_styles },
            ShowLegend = false,
            Pointed = Conversions.Present<Func<Option<Nearest>, IO<Unit>>>(scope is Scope.Waveform, nearest =>
                DarkroomState.Write(room.Document, view => view.Scope == ScopeKind.Waveform && view.Held<PictureTool.Stops>().IsSome
                    ? view with { ScopeColumn = nearest.Bind(point => point.Data.Find(s_field)).Map(static sample => Fraction.Clamped(sample.Value.X)) }
                    : view)),
            Probe = Some<Func<PlotPlane, Nearest, View>>((plane, nearest) =>
                (from sample in nearest.Data.Find(s_field)
                 from count in plot.Cell(sample.Index)
                 select Readout(plane, sample.Value, new View.Text(DarkroomWords.Write(format.Culture, "Levels.Cell",
                     ("coordinates", plane.Spoken(sample.Value, format)), ("count", format.Write(s_count, count)))) {
                     Role = TypeRole.Note, Style = new(StyleRole.Readout),
                 }, horizontal: true))
                    .IfNone(static () => new View.Layers())),
        };
    }

    private static Seq<Pinned> Targets(Scope.Vectorscope scope, PlotPlane.Cartesian plane) {
        const float ReferenceSignal = 0.75f;
        Seq<(Vector2 At, string Label)> points = Seq(
            (Vector3.UnitX, "R"), (Vector3.One - Vector3.UnitZ, "Ye"), (Vector3.UnitY, "G"), (Vector3.One - Vector3.UnitX, "Cy"),
            (Vector3.UnitZ, "B"), (Vector3.One - Vector3.UnitY, "Mg")).Map(target => {
                Vector4 encoded = Vector4.Transform(new Vector4(ReferenceSignal * target.Item1, 1f), scope.ToYpbpr);
                return (new Vector2(encoded.Y, encoded.Z), target.Item2);
            }).Strict();
        return [
            Pin(plane, Grid(PhysicalAxis.Horizontal, 0f, s_reference)),
            Pin(plane, Grid(PhysicalAxis.Vertical, 0f, s_reference)),
            Pin(plane, new View.Mark(new Figure.Path(points.Map(static target => target.At)) { Closed = true }) { Style = new(s_targetGamut), Inspect = false }),
            Pin(plane, new Figure.Points(points.Map(static target => target.At).Add(Vector2.Zero))),
            .. points.Map(static target => new Pinned(target.At, new View.Text(target.Label) { Role = TypeRole.Note, Style = new(s_target) }) {
                Align = target.At.X >= 0f ? UnitPoint.BottomTrailing : UnitPoint.BottomLeading,
            }),
        ];
    }

    private static Seq<Figure> Primaries(Gamut gamut) {
        RgbConfiguration rgb = gamut.Configuration.Rgb;
        static Vector2 At(Chromaticity xy) => new((float)xy.X, (float)xy.Y);
        return [
            .. s_locus(gamut.Configuration.Xyz.Observer),
            new Figure.Path([At(rgb.ChromaticityR), At(rgb.ChromaticityG), At(rgb.ChromaticityB)]) { Closed = true },
            new Figure.Points([At(rgb.WhitePoint.Chromaticity)]),
        ];
    }

    private static View Readout(PlotPlane plane, Vector2 at, View value, bool horizontal) {
        Axis x = plane.Dimension(PhysicalAxis.Horizontal).IfNone(PlotPlane.Cartesian.Unit.X);
        Axis y = plane.Dimension(PhysicalAxis.Vertical).IfNone(PlotPlane.Cartesian.Unit.Y);
        bool trailing = x.Fraction(at.X) < 0.5f;
        Vector2 corner = new(x.Value(trailing ? 0.98f : 0.02f), y.Value(0.94f));
        return new View.Plotted(plane, [
            Pin(plane, Grid(PhysicalAxis.Horizontal, at.X, s_probe)),
            .. horizontal ? Seq(Pin(plane, Grid(PhysicalAxis.Vertical, at.Y, s_probe))) : [],
            new Pinned(corner, value) {
                Align = trailing ? UnitPoint.TopTrailing : UnitPoint.Start,
            },
        ]) { Style = new(None) { Rules = s_styles } }.Grown();
    }

    private static Pinned Pin(PlotPlane plane, Figure shape)
        => new(plane.Center, new View.Mark(shape) { Style = new(s_reference), Inspect = false });

    private static Pinned Pin(PlotPlane plane, View.Mark mark) => new(plane.Center, mark);

    private static View.Mark Grid(PhysicalAxis axis, float at, StyleRole role)
        => new(new Figure.Grid(axis) { Ticks = Some(Seq((Value: at, Major: true))) }) { Style = new(role), Inspect = false };

    private static float Peak(Reach reach) => reach.Range.Map(static range => range.High).Filter(static high => high > 0f).IfNone(1f);

    private static AxisRange Symmetric(float span) => AxisRange.Validated(-span, span).ThrowIfFail();

    private static string Title(CultureInfo culture, (ScopeKind Kind, WaveformSignal Signal) mode) => mode.Kind.Map(
        histogram: DarkroomWords.Write(culture, mode.Signal == WaveformSignal.Rgb ? "Levels.RgbHistogram" : "Levels.Histogram"),
        waveform: DarkroomWords.Write(culture, "Levels.WaveformSignal", ("scope", DarkroomWords.Write(culture, "Levels.Waveform")),
            ("signal", DarkroomWords.Write(culture, SignalName(mode.Signal)))),
        vectorscope: DarkroomWords.Write(culture, "Levels.Vectorscope"),
        chromaticity: DarkroomWords.Write(culture, "Levels.Chromaticity"));

    private static string SignalName(WaveformSignal signal) => signal.Map(
        red: "Levels.Red", green: "Levels.Green", blue: "Levels.Blue", luma: "Levels.Signal", rgb: "Levels.Rgb");

    private static ColorValue SignalInk(WaveformSignal signal) => signal.Map<ColorValue>(
        red: s_red, green: s_green, blue: s_blue,
        luma: DarkroomInterface.Inked(Fraction.Create(0.74f)), rgb: DarkroomInterface.Inked(Fraction.Create(0.74f)));

    private static ColorValue.Contrasting ChannelInk(string onDark, string onLight)
        => new ColorValue.Contrasting(new ColorValue.Ground(), [new ColorValue.Fixed(new Unicolour(onDark)), new ColorValue.Fixed(new Unicolour(onLight))]);
}
