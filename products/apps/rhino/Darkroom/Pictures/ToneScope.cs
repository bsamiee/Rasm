using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using Darkroom.Grading;
using Darkroom.Grading.Masks;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.Skia;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Charts;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Darkroom.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class ScopeKind {
    private static readonly PixelExtent s_plot = PixelExtent.Validated(256, 256).ThrowIfFail();

    internal const int ContourInterval = 2;
    internal const float BurnStops = 3.4f;
    internal static Fraction HighlightQuantile { get; } = Fraction.Clamped(0.995f);

    public static AxisRange Stops { get; } = AxisRange.Validated(-8f, 6f).ThrowIfFail();

    internal const int BinsPerStop = 8;
    internal static AxisRange HistogramStops { get; } = AxisRange.Validated(Stops.Low, 16f).ThrowIfFail();
    internal static int VisibleBins { get; } = Count(Stops);
    internal static HistogramScale Bins { get; } = HistogramScale.Exposure(Count(HistogramStops), new LevelRange(HistogramStops.Low, HistogramStops.High)).ThrowIfFail();

    public static readonly ScopeKind Histogram = new(static _ => Option<VideoScope>.None);
    public static readonly ScopeKind Waveform = new(static _ => Some<VideoScope>(new VideoScope.Waveform(s_plot)));
    public static readonly ScopeKind Vectorscope = new(static _ => VideoScope.Vectorscope.Validated(s_plot, YbrConfiguration.Rec709, magnification: 1f)
        .Map(static scope => Some<VideoScope>(scope)));
    public static readonly ScopeKind Chromaticity = new(static working => Some<VideoScope>(new VideoScope.Chromaticity(s_plot, ColorEncoding.Linear(working))));

    [UseDelegateFromConstructor]
    public partial Fin<Option<VideoScope>> Scoped(Gamut working);

    private static int Count(AxisRange range) => int.CreateChecked(range.Span * BinsPerStop);
}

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

internal sealed record WaveformCell(int Index, WaveformSignal Signal, Fraction Left, Fraction Right, Option<Fraction> Lower, Option<Fraction> Upper, float Count, Seq<UnitRect> Footprints) {
    public bool FromPicture { get; init; }

    public Key Key => new Key.Ordinal((uint)Index).Under(new Key.Named(Signal.Caption));
}

internal sealed record ToneHistogram(ReadOnlyMemory<uint> Counts) {
    public Samples Visible { get; } = new(MemoryMarshal.ToEnumerable(Counts[..int.Min(Counts.Length, ScopeKind.VisibleBins)]).Select(static count => (float)count).ToArray());

    public Option<(double Share, double Darker)> At(int bin)
        => (bin < Counts.Length ? Total(Counts) : 0d) switch {
            > 0d and var total => Some((Counts.Span[bin] / total, Total(Counts[..bin]) / total)),
            _ => None,
        };

    private static double Total(ReadOnlyMemory<uint> counts) => MemoryMarshal.ToEnumerable(counts).Sum(static count => (double)count);
}

internal sealed record LevelsReading(Seq<ToneHistogram> Histograms, ToneHistogram Formed, Option<(Fraction Shadows, Fraction Highlights)> Clipping,
    Seq<(UnitPoint At, int Stops)> StopLabels, Option<(ScopeKind Kind, VideoScope Specification, Seq<Figure.Field> Fields, ScopeCells Cells)> Scope) {
    public static float DisplayWhite { get; } = Metering.Stops(1f);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ToneScope {
    private static readonly Key s_picture = new Key.Named(nameof(LevelsReading.Histograms));
    private static readonly Key s_source = new Key.Named(nameof(LevelsReading.Formed));
    private static readonly Key s_field = new Key.Named(nameof(LevelsReading.Scope));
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
            Clips = true,
            Within = [
                (StyleRole.Grid, Line(0.16f, 0.75f)),
                (StyleRole.GridFine, Line(0.08f, 0.65f)),
                (StyleRole.Tick, ViewStyle.Unpainted with {
                    Text = PanelInterface.Inked(Fraction.Create(0.78f)),
                    Lengths = [(LengthProperty.Spacing, new StyleLength { Controls = 0.85f }), (LengthProperty.Gap, Gap.Inner)],
                }),
            ],
        }),
        (s_density, ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Solid(PanelInterface.Inked(Fraction.Create(0.52f)))) }),
        (s_channel, ViewStyle.Unpainted with { Strokes = Seq(new Stroke(new ColorValue.Data())), Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = 1.5f })] }),
        (s_signal, ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Data())) }),
        (s_sourceLine, Line(0.81f, 1f)),
        (s_reference, Line(0.44f, 0.85f)),
        (s_white, Line(0.38f, 0.85f) with {
            Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Create(0.38f))) {
                Cap = SKStrokeCap.Butt, Patterns = [Seq<PathEffect>(PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail() with { Fits = true })],
            }),
        }),
        (s_probe, Line(0.68f, 1f)),
        (s_target, ViewStyle.Unpainted with { Text = PanelInterface.Inked(Fraction.Create(0.78f)) }),
        (s_targetGamut, Line(0.29f, 1f)),
    ]);

    private static ViewStyle Line(float opacity, float width) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(PanelInterface.Inked(Fraction.Clamped(opacity))) { Cap = SKStrokeCap.Butt }),
        Lengths = [(LengthProperty.Stroke, new StyleLength { Stems = width })],
    };

    // --- [ROWS]

    internal static Seq<Row<Workspace>> Rows(Workspace workspace, SKSize size)
        => [
            Row.Choose<Workspace, (ScopeKind Kind, WaveformSignal Signal)>(Wording.Write(LocalText.Culture, "Strip.Scope"), static _ => s_modes,
                static (state, mode) => state with { View = state.View with { Scope = mode.Kind, Waveform = mode.Signal, ScopeColumn = None } })
                .Styled(icon: Overlays.IconFor("Levels")) with {
                Name = None,
                Help = Title(LocalText.Culture, (workspace.View.Scope, workspace.View.Waveform)),
                Face = static (_, mode) => new Item<(ScopeKind, WaveformSignal)>(Title(LocalText.Culture, mode)),
            },
            workspace.Picture.Levels.Match<Row<Workspace>>(
                Some: levels => new Field<Workspace, float>(BaseAdjustments.Light) {
                    Name = None,
                }.Styled(arrangement: new Arrangement.Frames()).Drawn(exposure => Expanded(workspace, levels, exposure, size)),
                None: () => Row.Show<Workspace>(Title(LocalText.Culture, (workspace.View.Scope, workspace.View.Waveform)),
                    _ => Status(workspace.Picture, LocalText.Culture) with { Width = PanelInterface.Fixed(size.Width), Height = PanelInterface.Fixed(size.Height) })),
            Row.Change(Wording.Write(LocalText.Culture, "Pill.Done"), static (Workspace state) => state.Tooled(None)),
        ];

    internal static Seq<View> ClippingRows(PictureReading picture, CultureInfo culture, bool compact = false)
        => picture.LevelsPending ? [Status(picture, culture)]
            : picture.Levels.Bind(static levels => levels.Clipping).Map(clipped =>
                compact ? Seq<View>(Clipped("Levels.Highlights", clipped.Highlights, culture))
                    : Seq<View>(Clipped("Levels.Shadows", clipped.Shadows, culture), Clipped("Levels.Highlights", clipped.Highlights, culture))).IfNone([]);

    private static View.Text Clipped(string key, Fraction share, CultureInfo culture) {
        double percent = 100d * (float)share;
        return new View.Text(Wording.Write(culture, key, ("percent", percent is > 0d and < 0.1d
            ? Wording.Write(culture, "Levels.LessThan", ("limit", 0.1d))
            : double.Round(percent, 1, MidpointRounding.AwayFromZero).ToString("0.#", culture)))) {
            Role = TypeRole.Note, MaxLines = 1,
            Behavior = Behavior.None with { Help = new View.Text(Wording.Write(culture, "Levels.ClippingHint")) },
        };
    }

    internal static View Status(PictureReading picture, CultureInfo culture)
        => Status(culture, picture.Frame.IsNone ? "Levels.NoPicture" : picture.LevelsPending ? "Levels.Waiting" : "Levels.Unavailable");

    internal static View Status(CultureInfo culture, string key)
        => new View.Flex(PhysicalAxis.Horizontal, new View.Text(Wording.Write(culture, key)) {
            Role = TypeRole.Note, MaxLines = 2,
            Accessibility = new() { Role = AccessibilityRole.Status, Live = LiveRegion.Polite },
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
        Seq<(Series Series, string Label, ToneHistogram Counts)> rows = rgb
            ? s_channels.Choose(signal => levels.Histograms.At(signal.Key).Map(counts => {
                string name = Wording.Write(culture, signal.Caption);
                return (Lined(name, counts) with { Key = new Key.Ordinal((uint)signal.Key), Role = s_channel, Color = signal.Color }, name, counts);
            })).Strict()
            : [
                .. levels.Histograms.Last.Map(counts => (new Series(Wording.Write(culture, "Levels.Current"), Filled(counts.Visible)) { Key = s_picture, Role = s_density, Keys = s_bins },
                    Wording.Write(culture, "Levels.Look"), counts)).ToSeq(),
                (Lined(Wording.Write(culture, "Levels.Formation"), levels.Formed) with { Key = s_source, Role = s_sourceLine }, Wording.Write(culture, "Levels.Source"), levels.Formed),
            ];
        float peak = rows.Map(static row => Peak(row.Counts.Visible.Extent)).DefaultIfEmpty(1f).Max();
        AxisRange heights = AxisRange.Validated(0f, peak).ThrowIfFail();
        PlotPlane.Cartesian plane = new(new Axis.Continuous(stops, s_stops),
            Axis.Continuous.Validated(heights, Scale.Count with { Curve = new ScaleCurve.Power(0.5d) }).ThrowIfFail());
        Scale light = ExposureScale(exposure.Domain);
        return new Chart(rows.Map(static row => row.Series)) {
            Plane = plane,
            Guides = Some(Seq(new Guide(PhysicalAxis.Horizontal) {
                Ticks = toSeq(Range(int.CreateChecked(stops.Low), int.CreateChecked(stops.Span) + 1))
                    .Filter(static stop => stop is not 0).Map(static stop => new Tick(stop, stop % ScopeKind.ContourInterval is 0)),
                Format = Some<Func<float, string>>(at => exposure.Format.Write(s_stops, at)),
                References = [
                    new ReferenceLine(0f) { Role = s_reference, Label = compact ? exposure.Format.Write(s_stops, 0f) : Wording.Write(culture, "Strip.MiddleGrayAxis") },
                    new ReferenceLine(LevelsReading.DisplayWhite) { Role = s_white, Label = "" },
                ],
            })),
            PlotStyle = new(s_plot) { Rules = s_styles },
            Legend = None,
            Readout = Some<Func<PlotPlane, Nearest, View>>((frame, nearest) =>
                (nearest.Position || rows.Choose(row => nearest.Data.Find(row.Series.Key).Map(static sample => sample.Value)).Head)
                .Map(at => int.Clamp(int.CreateSaturating((at.X - stops.Low) * ScopeKind.BinsPerStop), 0, bins - 1))
                .Map(bin => Readout(frame, new Vector2(centers.Low + (float)bin / ScopeKind.BinsPerStop, 0f), Reading(bin), horizontal: false))
                .IfNone(static () => new View.Layers())),
            Tools = (exposure with { Domain = new Domain<float>.Measured(light) }).Measured().Map<ChartTool>(held => {
                double start = held.Values.Bind(static numbers => numbers.Head).IfNone(light.Origin);
                Interaction.Drag<float> drag = held.Drag(stop => new Vector2((float)(stop - start), heights.Mid), (at, _) => start + at.X);
                return drag with {
                    Grips = drag.Grips.Grasped(),
                    Activated = activated.Map<Func<SKRect, IO<Unit>>>(run => _ => run),
                    Ground = CursorShape.Resizing(PhysicalAxis.Horizontal),
                };
            }).ToSeq(),
        };

        Figure Filled(Samples counts)
            => compact ? new Figure.Bars(centers, counts) { MinimumPixels = Factor.Clamped(1.4f) }
                : new Figure.Curve(centers, counts) { Fill = Some<Floor>(0f), Interpolation = Interpolation.Monotone };

        Series Lined(string name, ToneHistogram counts) => new(name, new Figure.Curve(centers, counts.Visible) { Interpolation = Interpolation.Monotone }) { Keys = s_bins };

        View Reading(int bin) => new View.Flex(PhysicalAxis.Vertical, [
            Note(bin is 0 ? Described("Levels.BelowStop", stops.Low + 2f * HalfBin) : Described("Levels.HistogramReading", centers.Low + (float)bin / ScopeKind.BinsPerStop)),
            .. rows.Choose(row => row.Counts.At(bin).Map(held => Note(Wording.Write(culture, "Levels.Share", ("signal", row.Label),
                ("share", exposure.Format.Write(Scale.Percent.Notation, held.Share)), ("darker", exposure.Format.Write(Scale.Percent.Notation, held.Darker)))))),
        ]) { Style = StyleRole.Readout, Gap = Gap.Inner };

        string Described(string key, float stop) => Wording.Write(culture, key, ("stop", exposure.Format.Write(s_probeStops, stop)));

        static View Note(string text) => new View.Text(text) { Role = TypeRole.Note, MaxLines = 1 };
    }

    internal static Fin<Figure.Field> Density(int columns, int rows, ReadOnlyMemory<float> values) {
        Samples counts = new(values);
        return Figure.Field.Validated(columns, rows, counts)
            .Map(field => field with {
                Intensity = Axis.Continuous.Validated(AxisRange.Validated(0f, Peak(counts.Extent)).ThrowIfFail(), Scale.Count with { Curve = new ScaleCurve.Power(0.3d) }).ThrowIfFail(),
            });
    }

    private static View.Flex Expanded(Workspace workspace, LevelsReading levels, Bound<float> exposure, SKSize size) {
        ScopeKind scope = workspace.View.Scope;
        CultureInfo culture = exposure.Format.Culture;
        bool rgb = workspace.View.Waveform == WaveformSignal.Rgb;
        View chart = scope == ScopeKind.Histogram ? Histogram(levels, exposure, compact: false, rgb: rgb) with {
            Behavior = Behavior.None with { Help = new View.Text(Wording.Write(culture, rgb ? "Levels.RgbHint" : "Levels.HistogramHint")) },
        }
            : levels.Scope.Filter(held => held.Kind == scope).Bind(held => held.Fields
                .At(held.Specification is VideoScope.Waveform ? workspace.View.Waveform.Key : 0)
                .Map<View>(plot => FieldChart(workspace, levels, held.Specification, plot, held.Cells, exposure.Format)))
                .IfNone(() => Status(workspace.Picture, culture));
        Seq<View> info = [new View.Text(Title(culture, (scope, workspace.View.Waveform))) {
            Role = TypeRole.Note, MaxLines = 1,
        }.Stretched(PhysicalAxis.Horizontal), .. ClippingRows(workspace.Picture, culture)];
        View captions = new View.Fitted(new View.Flex(PhysicalAxis.Horizontal, info) { Align = UnitPoint.Center, Gap = Gap.Inset },
            new View.Flex(PhysicalAxis.Vertical, info) { Gap = Gap.Inner }) { Along = PhysicalAxis.Horizontal };
        return new View.Flex(PhysicalAxis.Vertical,
            chart with { Width = Sizing.Fill, Height = PanelInterface.Fixed(size.Height) }, captions) {
            Width = PanelInterface.Fixed(size.Width),
            Gap = Gap.Inner,
        };
    }

    private static Chart FieldChart(Workspace workspace, LevelsReading levels, VideoScope scope, Figure.Field plot, ScopeCells cells, QuantityFormat format) {
        Notation signed = new Notation.Number { Signed = true };
        Notation chroma = new Notation.Number(2);
        WaveformSignal signal = workspace.View.Waveform;
        (PlotPlane.Cartesian Plane, string X, string Y) read = scope switch {
            VideoScope.Waveform => (new PlotPlane.Cartesian(new Axis.Continuous(AxisRange.Unit, Scale.Percent.Notation),
                new Axis.Continuous(AxisRange.Unit, Scale.Percent.Notation)), "Levels.Position", signal.Caption),
            VideoScope.Vectorscope vector => (
                new PlotPlane.Cartesian(new Axis.Continuous(Symmetric(vector.Reach), signed), new Axis.Continuous(Symmetric(vector.Reach), signed)),
                "Levels.Cb", "Levels.Cr"),
            VideoScope.Chromaticity xy => (
                new PlotPlane.Cartesian(new Axis.Continuous(AxisRange.Unit, chroma), new Axis.Continuous(AxisRange.Unit, chroma)),
                "Levels.CieX", "Levels.CieY"),
        };
        string Words(string key) => Wording.Write(format.Culture, key);
        PlotPlane.Cartesian axes = scope is VideoScope.Waveform ? read.Plane : read.Plane with { FrameAspect = Factor.Unit };
        Seq<Positioned> reference = scope switch {
            VideoScope.Vectorscope vector => Targets(vector),
            VideoScope.Chromaticity xy => Primaries(xy.Signal.Gamut).Map(Reference),
            VideoScope.Waveform => [],
        };
        ColorValue ink = signal.Color.Filter(_ => scope is VideoScope.Waveform).IfNone(() => PanelInterface.Inked(Fraction.Create(0.74f)));
        PlotChannel channel = new(new Key.Named(signal.Caption).Under(s_field), PhysicalAxis.Horizontal);
        Option<LinkedCursor> linked = from selected in workspace.View.ScopeColumn.Filter(static cell => cell.FromPicture)
                                      where !workspace.Picture.LevelsPending && selected.Signal == signal
                                      from cell in WaveformAt(levels, signal, held => held.At(workspace.View.Spot, signal.Key))
                                      let place = new Vector2((cell.Index % plot.Columns + 0.5f) / plot.Columns, (cell.Index / plot.Columns + 0.5f) / plot.Rows)
                                      select new LinkedCursor { At = place, Channel = channel, Point = Some((s_field, new DataPoint(cell.Index, place), Some(cell.Key))) };
        return new Chart(new Series(Words(read.X) + " / " + Words(read.Y), plot) { Key = s_field, Role = s_signal, Color = ink }) {
            Plane = axes,
            Channel = scope is VideoScope.Waveform ? channel : None,
            Cursor = linked.Map(cursor => Bound.ReadOnly(channel.Id, Words("Levels.Waveform"), Some(cursor))),
            Guides = Some(Seq(Guided(PhysicalAxis.Horizontal, read.X), Guided(PhysicalAxis.Vertical, read.Y))),
            Backgrounds = reference,
            PlotStyle = new(s_plot) { Rules = s_styles },
            Legend = None,
            Pointed = Conversions.Present<Func<Option<Nearest>, IO<Unit>>>(scope is VideoScope.Waveform, nearest =>
                Workspace.Write(workspace.Document, view => view.Scope == ScopeKind.Waveform && view.Waveform == signal && view.Held<PictureTool.Stops>().IsSome
                    ? view with {
                        ScopeColumn = workspace.Picture.LevelsPending ? None
                        : nearest.Bind(point => point.Data.Find(s_field)).Bind(sample => Waveform(signal, plot, cells, sample.Index))
                            .Filter(static cell => cell.Count > 0f) || view.ScopeColumn.Filter(static cell => cell.FromPicture)
                    }
                    : view)),
            Readout = Some<Func<PlotPlane, Nearest, View>>((plane, nearest) =>
                nearest.Data.Find(s_field).Map(sample => Reading(plane, sample.Index, sample.Value)).IfNone(View.Empty)),
        };

        Guide Guided(PhysicalAxis along, string title) => new(along) {
            Title = Words(title),
            References = scope is VideoScope.Vectorscope ? [new ReferenceLine(0f) { Role = s_reference, Label = "" }] : [],
        };

        View Reading(PlotPlane plane, int index, Vector2 at) => plot.Cell(index)
            .Map(count => Readout(plane, at, new View.Text(Wording.Write(format.Culture, "Levels.Cell",
                ("coordinates", (from cell in scope is VideoScope.Waveform ? Waveform(signal, plot, cells, index) : None
                                 from along in Interval(cell.Left, cell.Right)
                                 from across in Interval(cell.Lower, cell.Upper)
                                 select $"{along}, {across}").IfNone(() => plane.Spoken(at, format))),
                ("count", format.Write(s_count, count)))) {
                Role = TypeRole.Note, Style = StyleRole.Readout,
            }, horizontal: true)).IfNone(View.Empty);

        Option<string> Interval(Option<Fraction> low, Option<Fraction> high) {
            string Percent(Fraction share) => format.Write(s_signalPercent, (float)share);
            return low.Match(
                Some: first => Some(high.Match(Some: last => $"{Percent(first)}–{Percent(last)}", None: () => $"≥{Percent(first)}")),
                None: () => high.Map(last => $"<{Percent(last)}"));
        }
    }

    // --- [WAVEFORMS]

    internal static Option<WaveformCell> WaveformAt(LevelsReading levels, WaveformSignal signal, Func<ScopeCells, int> at)
        => from scope in levels.Scope.Filter(static held => held.Specification is VideoScope.Waveform)
           from plot in scope.Fields.At(signal.Key)
           from cell in Waveform(signal, plot, scope.Cells, at(scope.Cells))
           select cell;

    private static Option<WaveformCell> Waveform(WaveformSignal signal, Figure.Field plot, ScopeCells cells, int index) {
        int width = cells.Cells.Width;
        return from count in plot.Cell(index)
               let column = index % plot.Columns
               let row = index / plot.Columns
               let first = Pixel(column)
               let last = Pixel(column + 1)
               select new WaveformCell(index, signal, Share(first, width), Share(last, width), row is 0 ? None : Some(Share(row, plot.Rows)),
                   row == plot.Rows - 1 ? None : Some(Share(row + 1, plot.Rows)), count, cells.Parts(index, signal.Key, (first, last)));

        int Pixel(int column) => (int)(((long)column * width + plot.Columns - 1) / plot.Columns);

        static Fraction Share(int at, int length) => Fraction.Clamped((float)((double)at / length));
    }

    // --- [MARKS]

    private static Seq<Positioned> Targets(VideoScope.Vectorscope scope) {
        const float ReferenceSignal = 0.75f;
        Seq<(Vector2 At, string Label)> points = Seq(
            (Vector3.UnitX, "R"), (Vector3.One - Vector3.UnitZ, "Ye"), (Vector3.UnitY, "G"), (Vector3.One - Vector3.UnitX, "Cy"),
            (Vector3.UnitZ, "B"), (Vector3.One - Vector3.UnitY, "Mg")).Map(target => {
                Vector4 encoded = Vector4.Transform(new Vector4(ReferenceSignal * target.Item1, 1f), scope.ToYpbpr);
                return (new Vector2(encoded.Y, encoded.Z), target.Item2);
            }).Strict();
        return [
            new View.Mark(new Figure.Path(points.Map(static target => target.At)) { Closed = true }) { Style = s_targetGamut, Inspect = false },
            Reference(new Figure.Points(points.Map(static target => target.At).Add(Vector2.Zero))),
            .. points.Map(static target => new Positioned(target.At, new View.Text(target.Label) { Role = TypeRole.Note, Style = s_target }) {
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
            Probe(PhysicalAxis.Horizontal, at.X),
            .. horizontal ? Seq(Probe(PhysicalAxis.Vertical, at.Y)) : [],
            new Positioned(corner, value) {
                Align = trailing ? UnitPoint.TopTrailing : UnitPoint.Start,
            },
        ]) { Style = new(None) { Rules = s_styles } }.Grown();

        static Positioned Probe(PhysicalAxis axis, float at) => new View.Mark(Figure.Grid.At(axis, at)) { Style = s_probe, Inspect = false };
    }

    private static Positioned Reference(Figure shape) => new View.Mark(shape) { Style = s_reference, Inspect = false };

    private static float Peak(DataExtent extent) => extent.Range.Map(static range => range.High).Filter(static high => high > 0f).IfNone(1f);

    private static AxisRange Symmetric(float span) => AxisRange.Validated(-span, span).ThrowIfFail();

    private static string Title(CultureInfo culture, (ScopeKind Kind, WaveformSignal Signal) mode) => mode.Kind.Map(
        histogram: Wording.Write(culture, mode.Signal == WaveformSignal.Rgb ? "Levels.RgbHistogram" : "Levels.Histogram"),
        waveform: Wording.Write(culture, "Levels.WaveformSignal", ("scope", Wording.Write(culture, "Levels.Waveform")),
            ("signal", Wording.Write(culture, mode.Signal.Caption))),
        vectorscope: Wording.Write(culture, "Levels.Vectorscope"),
        chromaticity: Wording.Write(culture, "Levels.Chromaticity"));
}
