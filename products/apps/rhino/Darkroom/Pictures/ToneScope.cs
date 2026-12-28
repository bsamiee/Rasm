using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using Darkroom.Grading.Masks;
using Darkroom.Grading;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>]
internal sealed partial class WaveformSignal {
    internal string Caption { get; }
    internal Option<ColorValue> Color { get; }

    public static readonly WaveformSignal Red = new(0, "Levels.Red", Channel("#EF8E83", "#A32D21"));
    public static readonly WaveformSignal Green = new(1, "Levels.Green", Channel("#A4D092", "#39652C"));
    public static readonly WaveformSignal Blue = new(2, "Levels.Blue", Channel("#89B8EF", "#24588E"));
    public static readonly WaveformSignal Luma = new(3, "Levels.Signal", None);
    public static readonly WaveformSignal Rgb = new(4, "Levels.Rgb", None);

    private static ColorValue.Contrasting Channel(string onDark, string onLight)
        => new(new ColorValue.Ground(), [new ColorValue.Fixed(new Unicolour(onDark)), new ColorValue.Fixed(new Unicolour(onLight))]);
}

internal sealed record WaveformCell(Key Key, int Index, WaveformSignal Signal, Fraction Left, Fraction Right, Option<Fraction> Lower, Option<Fraction> Upper, float Count) {
    public Seq<UnitRect> Footprints { get; init; }
    public bool FromPicture { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToneScope {
    private static readonly Key s_picture = new Key.Named(nameof(LevelsReading.PictureHistogram));
    private static readonly Key s_source = new Key.Named(nameof(LevelsReading.Luma));
    private static readonly Key s_field = new Key.Named(nameof(LevelsReading.ScopePlot));
    private static readonly Notation s_stops = new Notation.Number(0) { Signed = true };
    private static readonly Notation s_probeStops = new Notation.Number(3) { Signed = true };
    private static readonly Notation s_count = new Notation.Number(0);
    private static readonly Notation s_signalPercent = new Notation.Physical(UnitsNet.Units.RatioUnit.Percent) { Places = 2 };
    private static readonly Seq<Key> s_bins = toSeq(Range(0, ScopeKind.VisibleBins)).Map<Key>(static bin => new Key.Ordinal((uint)bin)).Strict();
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
    private static readonly Seq<WaveformSignal> s_channels = toSeq(WaveformSignal.Items.Where(static signal => signal.Color.IsSome).OrderBy(static signal => signal.Key)).Strict();

    private static readonly Seq<(ScopeKind Kind, WaveformSignal Signal)> s_modes = [
        (ScopeKind.Histogram, WaveformSignal.Luma),
        (ScopeKind.Histogram, WaveformSignal.Rgb),
        (ScopeKind.Waveform, WaveformSignal.Luma),
        .. s_channels.Map(static signal => (ScopeKind.Waveform, signal)),
        (ScopeKind.Vectorscope, WaveformSignal.Luma),
        (ScopeKind.Chromaticity, WaveformSignal.Luma),
    ];
    private static readonly Func<Observer, Seq<Figure>> s_locus = memo(static (Observer observer) => observer.Locus
        .Map(static points => Seq<Figure>(new Figure.Path(toSeq(points).Strict()) { Closed = true })).IfFail([]));
    private static readonly StyleSheet s_styles = new([
        (s_plot, ViewStyle.Unpainted with {
            Clip = Clipping.Content,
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

    // --- [ROWS]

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

    internal static Seq<View> ClippingRows(PictureReading picture, CultureInfo culture, bool compact = false)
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

    internal static View Status(PictureReading picture, CultureInfo culture)
        => Status(culture, picture.Frame.IsNone ? "Levels.NoPicture" : picture.LevelsPending ? "Levels.Waiting" : "Levels.Unavailable");

    internal static View Status(CultureInfo culture, string key)
        => new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.Write(culture, key)) {
            Role = TypeRole.Note, MaxLines = 2,
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
        }) { Align = UnitPoint.Center };

    // --- [CHARTS]

    internal static Scale ExposureScale(Domain<float> domain)
        => (domain is Domain<float>.Measured measured ? measured.Scale : CoverageControls.LightStops) with {
            Notation = CoverageControls.Stops with { Decimals = 2 },
            Step = 0.01d,
        };

    internal static Chart Histogram(LevelsReading levels, Bound<float> exposure, bool compact, Option<IO<Unit>> activated = default,
        bool rgb = false) {
        CultureInfo culture = exposure.Format.Culture;
        AxisRange stops = ScopeKind.Stops;
        int bins = ScopeKind.VisibleBins;
        const float HalfBin = 0.5f / ScopeKind.BinsPerStop;
        AxisRange centers = AxisRange.Validated(stops.From + HalfBin, stops.To - HalfBin).ThrowIfFail();
        (Samples picture, Samples reference) = levels.Luma;
        Seq<(int Index, string Name, Samples Counts, Option<ColorValue> Color)> channels = rgb
            ? s_channels.Choose(signal => levels.PictureHistogram.At(signal.Key).Map(counts => (
                signal.Key, DarkroomWords.Write(culture, signal.Caption), counts, signal.Color))).Strict()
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
        }) { Role = s_channel, Color = channel.Color, Keys = s_bins }) : [
            new Series(s_picture, DarkroomWords.Write(culture, "Levels.Current"), density) { Role = s_density, Keys = s_bins },
            new Series(s_source, DarkroomWords.Write(culture, "Levels.Formation"), new Figure.Curve(centers, reference) {
                Interpolation = Interpolation.Monotone,
            }) { Role = s_sourceLine, Keys = s_bins },
        ];
        return new Chart(series) {
            Plane = plane,
            Guides = Some(Seq(new Guide(PhysicalAxis.Horizontal) {
                Ticks = toSeq(Range(int.CreateChecked(stops.Low), int.CreateChecked(stops.Span) + 1))
                    .Filter(static stop => stop is not 0).Map(stop => (Value: (float)stop, Major: stop % ScopeKind.ContourInterval is 0)),
                Format = Some<Func<float, string>>(at => exposure.Format.Write(s_stops, at)),
                Datums = [
                    new Datum(0f) { Role = s_reference, Label = compact ? exposure.Format.Write(s_stops, 0f) : DarkroomWords.Write(culture, "Strip.MiddleGrayAxis") },
                    new Datum(LevelsReading.DisplayWhite) { Role = s_white, Label = "" },
                ],
            })),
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
                Placed = static (value, _, _, _) => Some((value, Key.Slot.Handle)),
                Incremented = Some<Func<float, Key, int, Gear, KeyModifiers, Option<float>>>((value, _, steps, gear, _) => Some((float)light.Nudged(value, steps, gear))),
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

        string BinName(int bin) => bin is 0 ? Describe("Levels.BelowStop", stops.Low + 2f * HalfBin)
            : Describe("Levels.HistogramReading", centers.Low + (float)bin / ScopeKind.BinsPerStop);

        string Describe(string key, float stop) => DarkroomWords.Write(culture, key, ("stop", exposure.Format.Write(s_probeStops, stop)));

        Option<string> Label(string signal, int bin, Option<int> channel = default, bool formed = false)
            => levels.Count(bin, channel, formed)
                .Map(value => DarkroomWords.Write(culture, "Levels.Share", ("signal", signal),
                    ("share", exposure.Format.Write(Scale.Percent.Notation, value.Share)),
                    ("darker", exposure.Format.Write(Scale.Percent.Notation, value.Darker))));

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
                .At(held.Specification is Rasm.Imaging.Pixels.Scope.Waveform ? room.View.Waveform.Key : 0)
                .Map<View>(plot => FieldChart(room, levels, held.Specification, plot, exposure.Format)))
                .IfNone(() => Status(room.Picture, culture));
        Seq<View> info = [new View.Text(Title(culture, (scope, room.View.Waveform))) {
            Role = TypeRole.Note, MaxLines = 1,
        }.Stretched(PhysicalAxis.Horizontal), .. ClippingRows(room.Picture, culture)];
        View captions = new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, info) { Align = UnitPoint.Center, Gap = Gap.Inset },
            new View.Flex(PhysicalAxis.Vertical, info) { Gap = Gap.Inner }) { Along = PhysicalAxis.Horizontal };
        return new View.Flex(PhysicalAxis.Vertical,
            chart with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(size.Height)) }, captions) {
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(size.Width), Sizing.Content),
            Gap = Gap.Inner,
        };
    }

    private static Chart FieldChart(DarkroomState room, LevelsReading levels, Rasm.Imaging.Pixels.Scope scope, Figure.Field plot, QuantityFormat format) {
        Notation signed = new Notation.Number { Signed = true };
        Notation chroma = new Notation.Number(2);
        WaveformSignal signal = room.View.Waveform;
        (PlotPlane.Cartesian Plane, string X, string Y) read = scope switch {
            Rasm.Imaging.Pixels.Scope.Waveform => (new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Unit) { Notation = Scale.Percent.Notation },
                new Axis.Linear(AxisRange.Unit) { Notation = Scale.Percent.Notation }), "Levels.Position", signal.Caption),
            Rasm.Imaging.Pixels.Scope.Vectorscope vector => (
                new PlotPlane.Cartesian(new Axis.Linear(Symmetric(vector.Reach)) { Notation = signed }, new Axis.Linear(Symmetric(vector.Reach)) { Notation = signed }),
                "Levels.Cb", "Levels.Cr"),
            Rasm.Imaging.Pixels.Scope.Chromaticity xy => (
                new PlotPlane.Cartesian(new Axis.Linear(AxisRange.Unit) { Notation = chroma }, new Axis.Linear(AxisRange.Unit) { Notation = chroma }),
                "Levels.CieX", "Levels.CieY"),
            Rasm.Imaging.Pixels.Scope.Histogram => (PlotPlane.Cartesian.Unit, "Levels.Histogram", "Levels.Signal"),
        };
        string Words(string key) => DarkroomWords.Write(format.Culture, key);
        PlotPlane.Cartesian axes = scope is Rasm.Imaging.Pixels.Scope.Waveform ? read.Plane : read.Plane with { FrameAspect = Factor.Unit };
        Seq<Pinned> reference = scope switch {
            Rasm.Imaging.Pixels.Scope.Vectorscope vector => Targets(vector, axes),
            Rasm.Imaging.Pixels.Scope.Chromaticity xy => Primaries(xy.Signal.Gamut).Map(shape => Pin(axes, shape)),
            Rasm.Imaging.Pixels.Scope.Histogram or Rasm.Imaging.Pixels.Scope.Waveform => [],
        };
        ColorValue ink = signal.Color.Filter(_ => scope is Rasm.Imaging.Pixels.Scope.Waveform).IfNone(() => DarkroomInterface.Inked(Fraction.Create(0.74f)));
        PlotChannel channel = new(new Key.Named(signal.Caption).Under(s_field), PhysicalAxis.Horizontal);
        Option<MeasuredValue.ScopeCells> membership = levels.ScopeCells.Filter(cells => cells.Plot.Width == plot.Columns && cells.Plot.Height == plot.Rows);
        Option<PlotProbe> linked = from selected in room.View.ScopeColumn.Filter(static cell => cell.FromPicture)
                                   where !room.Picture.LevelsPending && selected.Signal == signal
                                   from cell in WaveformAt(levels, signal, room.View.Spot, includeFootprints: false)
                                   let place = new Vector2((cell.Index % plot.Columns + 0.5f) / plot.Columns, (cell.Index / plot.Columns + 0.5f) / plot.Rows)
                                   select new PlotProbe(place, channel, new SampleIdentity(s_field, cell.Index, place) { Key = cell.Key });
        return new Chart(new Series(s_field, Words(read.X) + " / " + Words(read.Y), plot) { Role = s_signal, Color = ink }) {
            Plane = axes,
            Channel = scope is Rasm.Imaging.Pixels.Scope.Waveform ? channel : None,
            LinkedProbe = linked.Map(probe => Bound.ReadOnly(channel.Id, Words("Levels.Waveform"), Some(probe))),
            Readout = Some<Func<PlotPlane, PlotProbe, View>>((plane, probe) =>
                probe.Sample.Map(sample => Reading(plane, sample.SampleIndex, probe.Data)).IfNone(View.Empty)),
            Guides = Some(Seq(Guided(PhysicalAxis.Horizontal, read.X), Guided(PhysicalAxis.Vertical, read.Y))),
            Annotations = reference,
            PlotStyle = new(s_plot) { Rules = s_styles },
            ShowLegend = false,
            Pointed = Conversions.Present<Func<Option<Nearest>, IO<Unit>>>(scope is Rasm.Imaging.Pixels.Scope.Waveform, nearest =>
                DarkroomState.Write(room.Document, view => view.Scope == ScopeKind.Waveform && view.Waveform == signal && view.Held<PictureTool.Stops>().IsSome
                    ? view with {
                        ScopeColumn = room.Picture.LevelsPending ? None
                        : nearest.Bind(point => point.Data.Find(s_field)).Bind(sample => Waveform(levels, signal, plot, sample.Index, membership))
                            .Filter(static cell => cell.Count > 0f) || view.ScopeColumn.Filter(static cell => cell.FromPicture)
                    }
                    : view)),
            Probe = Some<Func<PlotPlane, Nearest, View>>((plane, nearest) =>
                nearest.Data.Find(s_field).Map(sample => Reading(plane, sample.Index, sample.Value)).IfNone(View.Empty)),
        };

        Guide Guided(PhysicalAxis along, string title) => new(along) {
            Title = Words(title),
            Datums = scope is Rasm.Imaging.Pixels.Scope.Vectorscope ? [new Datum(0f) { Role = s_reference, Label = "" }] : [],
        };

        View Reading(PlotPlane plane, int index, Vector2 at) => plot.Cell(index)
            .Map(count => Readout(plane, at, new View.Text(DarkroomWords.Write(format.Culture, "Levels.Cell",
                ("coordinates", (from cell in scope is Rasm.Imaging.Pixels.Scope.Waveform ? Waveform(levels, signal, plot, index, None) : None
                                 from along in Interval(cell.Left, cell.Right)
                                 from across in Interval(cell.Lower, cell.Upper)
                                 select $"{along}, {across}").IfNone(() => plane.Spoken(at, format))),
                ("count", format.Write(s_count, count)))) {
                Role = TypeRole.Note, Style = new(StyleRole.Readout),
            }, horizontal: true)).IfNone(View.Empty);

        Option<string> Interval(Option<Fraction> low, Option<Fraction> high) {
            string Percent(Fraction share) => format.Write(s_signalPercent, (float)share);
            return low.Match(
                Some: first => Some(high.Match(Some: last => $"{Percent(first)}–{Percent(last)}", None: () => $"≥{Percent(first)}")),
                None: () => high.Map(last => $"<{Percent(last)}"));
        }
    }

    // --- [WAVEFORMS]

    internal static Option<WaveformCell> WaveformAt(LevelsReading levels, WaveformSignal signal, UnitPoint at, bool includeFootprints = true)
        => WaveformInput(levels, signal).Bind(held => {
            Vector2 pixel = at.Vector * new Vector2(held.Cells.Cells.Width, held.Cells.Cells.Height);
            int x = int.Min(held.Cells.Cells.Width - 1, (int)pixel.X);
            int y = int.Min(held.Cells.Cells.Height - 1, (int)pixel.Y);
            int index = (int)held.Cells.Cells.Span[y, x][signal.Key];
            return Waveform(levels, signal, held.Plot, index, includeFootprints ? Some(held.Cells) : None)
                .Map(static cell => cell with { FromPicture = true });
        });

    internal static Option<WaveformCell> WaveformAt(LevelsReading levels, WaveformSignal signal, int index, bool includeFootprints = true)
        => WaveformInput(levels, signal).Bind(held => Waveform(levels, signal, held.Plot, index, includeFootprints ? Some(held.Cells) : None));

    private static Option<(MeasuredValue.ScopeCells Cells, Figure.Field Plot)> WaveformInput(LevelsReading levels, WaveformSignal signal)
        => from cells in levels.ScopeCells
           from scopes in levels.ScopePlot.Filter(static scope => scope.Specification is Rasm.Imaging.Pixels.Scope.Waveform)
           from plot in scopes.Fields.At(signal.Key).Filter(field => field.Columns == cells.Plot.Width && field.Rows == cells.Plot.Height)
           select (cells, plot);

    private static Option<WaveformCell> Waveform(LevelsReading levels, WaveformSignal signal, Figure.Field plot, int index, Option<MeasuredValue.ScopeCells> membership) {
        int width = membership.Map(static cells => cells.Cells.Width).IfNone(levels.ProxyExtent.Width);
        return from count in plot.Cell(index)
               let column = index % plot.Columns
               let row = index / plot.Columns
               let first = Pixel(column)
               let last = Pixel(column + 1)
               select new WaveformCell(new Key.Ordinal((uint)index).Under(new Key.Named(signal.Caption)), index, signal, Share(first, width), Share(last, width),
                   row is 0 ? None : Some(Share(row, plot.Rows)),
                   row == plot.Rows - 1 ? None : Some(Share(row + 1, plot.Rows)), count) {
                   Footprints = membership.Map(cells => toSeq(Enumerable.Range(0, cells.Cells.Height).SelectMany(y => Runs(cells, y, first, last))).Strict()).IfNone([]),
               };

        int Pixel(int column) => (int)(((long)column * width + plot.Columns - 1) / plot.Columns);

        IEnumerable<UnitRect> Runs(MeasuredValue.ScopeCells cells, int y, int start, int last)
            => Enumerable.Range(start, last - start).Where(x => cells.Cells.Span[y, x][signal.Key] == index)
                .Select(static (x, position) => (Gap: x - position, X: x))
                .GroupAdjacent(static hit => hit.Gap, (_, hits) => new UnitRect(
                    new UnitPoint(Share(hits[0].X, width), Share(y, cells.Cells.Height)),
                    new UnitPoint(Share(hits[^1].X + 1, width), Share(y + 1, cells.Cells.Height))));

        static Fraction Share(int at, int length) => Fraction.Clamped((float)((double)at / length));
    }

    // --- [MARKS]

    private static Seq<Pinned> Targets(Rasm.Imaging.Pixels.Scope.Vectorscope scope, PlotPlane.Cartesian plane) {
        const float ReferenceSignal = 0.75f;
        Seq<(Vector2 At, string Label)> points = Seq(
            (Vector3.UnitX, "R"), (Vector3.One - Vector3.UnitZ, "Ye"), (Vector3.UnitY, "G"), (Vector3.One - Vector3.UnitX, "Cy"),
            (Vector3.UnitZ, "B"), (Vector3.One - Vector3.UnitY, "Mg")).Map(target => {
                Vector4 encoded = Vector4.Transform(new Vector4(ReferenceSignal * target.Item1, 1f), scope.ToYpbpr);
                return (new Vector2(encoded.Y, encoded.Z), target.Item2);
            }).Strict();
        return [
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
            ("signal", DarkroomWords.Write(culture, mode.Signal.Caption))),
        vectorscope: DarkroomWords.Write(culture, "Levels.Vectorscope"),
        chromaticity: DarkroomWords.Write(culture, "Levels.Chromaticity"));
}
