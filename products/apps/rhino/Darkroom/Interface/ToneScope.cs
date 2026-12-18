using System.Globalization;
using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.UI;
using Rasm.UI.Accessibility;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Input;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Parts;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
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
}

internal static class ToneScope {
    private static readonly Key s_picture = new Key.Named(nameof(LevelsReading.PictureHistogram));
    private static readonly Key s_source = new Key.Named(nameof(LevelsReading.PlainHistogram));
    private static readonly Key s_field = new Key.Named(nameof(LevelsReading.ScopePlot));
    private static readonly Notation s_stops = new Notation.Number(0) { Signed = true };
    private static readonly Notation s_probeStops = new Notation.Number { Signed = true };
    private static readonly Notation s_count = new Notation.Number(0);
    private static readonly StyleRole s_plot = new();
    private static readonly StyleRole s_density = new(StyleRole.Series);
    private static readonly StyleRole s_signal = new(StyleRole.Series);
    private static readonly StyleRole s_sourceLine = new(StyleRole.Series);
    private static readonly StyleRole s_reference = new(StyleRole.Grid);
    private static readonly StyleRole s_white = new(StyleRole.Grid);
    private static readonly StyleRole s_exposure = new(StyleRole.Grid);
    private static readonly StyleRole s_probe = new(StyleRole.Crosshair);
    private static readonly StyleRole s_target = new();
    private static readonly Seq<(ScopeKind Kind, WaveformSignal Signal)> s_modes = [
        (ScopeKind.Histogram, WaveformSignal.Luma),
        (ScopeKind.Waveform, WaveformSignal.Luma),
        .. toSeq(WaveformSignal.Items).Filter(static signal => signal != WaveformSignal.Luma).Map(static signal => (ScopeKind.Waveform, signal)),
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
        (s_density, ViewStyle.Unpainted with {
            Fills = Seq<Material>(new Material.Solid(DarkroomInterface.Inked(Fraction.Create(0.4f)))),
        }),
        (s_signal, ViewStyle.Unpainted with { Fills = Seq<Material>(new Material.Solid(new ColorValue.Data())) }),
        (s_sourceLine, Line(0.81f, 1f)),
        (s_reference, Line(0.44f, 0.85f)),
        (s_white, Line(0.38f, 0.85f) with {
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.38f))) {
                Cap = SKStrokeCap.Butt, Patterns = [Seq<PathEffect>(PathEffect.Dash.Validated([1f, 2f]).ThrowIfFail())],
            }),
        }),
        (s_exposure, Line(0.78f, 1f) with {
            Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(0.78f))) {
                Cap = SKStrokeCap.Butt, Patterns = [Seq<PathEffect>(PathEffect.Dash.Validated([3f, 2f]).ThrowIfFail())],
            }),
        }),
        (s_probe, Line(0.68f, 1f)),
        (s_target, ViewStyle.Unpainted with { Text = DarkroomInterface.Inked(Fraction.Create(0.78f)) }),
    ]);

    private static ViewStyle Line(float opacity, float width) => ViewStyle.Unpainted with {
        Strokes = Seq(new Stroke(DarkroomInterface.Inked(Fraction.Create(opacity))) { Cap = SKStrokeCap.Butt }),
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
                    _ => Measuring(LocalText.Culture) with { BoxSizing = new BoxSizing(DarkroomInterface.Fixed(size.Width), DarkroomInterface.Fixed(size.Height)) })),
            Row.Change(DarkroomWords.Write(LocalText.Culture, "Pill.Done"), static (DarkroomState state) => state.Tooled(None)),
        ];

    internal static View HighlightSummary(LevelsReading levels, CultureInfo culture)
        => levels.Clipped.Map<View>(share => new View.Text(DarkroomWords.Write(culture, "Levels.Clipped",
            ("percent", double.Round(100d * (float)share, 1, MidpointRounding.AwayFromZero)))) {
            Role = TypeRole.Note,
            MaxLines = 1,
            Behavior = Behavior.None with {
                Help = new View.Text(DarkroomWords.Write(culture, "Levels.HighlightHint")),
            },
        }).IfNone(static () => new View.Layers());

    internal static Chart Histogram(LevelsReading levels, Bound<float> exposure, bool columns, Option<IO<Unit>> activated = default) {
        CultureInfo culture = exposure.Format.Culture;
        AxisRange stops = levels.Stops;
        Samples picture = levels.PictureHistogram;
        Samples reference = Smooth(levels.PlainHistogram);
        float peak = Peak(picture.Reach.Joined(reference.Reach));
        AxisRange heights = AxisRange.Validated(0f, peak).ThrowIfFail();
        PlotPlane.Cartesian plane = new(new Axis.Linear(stops) { Notation = s_stops },
            new Axis.Linear(heights) { Exponent = Factor.Clamped(0.5f), Notation = s_count });
        Scale light = exposure.Domain is Domain<float>.Measured measured
            ? measured.Scale with { Notation = PicturePart.LightStops.Notation, Step = PicturePart.LightStops.Step }
            : PicturePart.LightStops;
        Figure density = columns
            ? new Figure.Bars(Centers(picture), picture) { Width = Fraction.Create(0.7f), MinimumPixels = Factor.Clamped(1.5f) }
            : new Figure.Curve(Centers(picture), picture) { Fill = new Floor.Baseline(0f), Interpolation = Interpolation.Monotone };
        return new Chart(
            new Series(s_picture, DarkroomWords.Write(culture, "Strip.Picture"), density) { Role = s_density },
            new Series(s_source, DarkroomWords.Write(culture, "Strip.Render"),
                new Figure.Curve(Centers(reference), reference) { Interpolation = Interpolation.Monotone }) { Role = s_sourceLine }) {
            Plane = plane,
            Guides = Some(Seq(new Guide(PhysicalAxis.Horizontal) {
                Ticks = toSeq(Range(int.CreateChecked(stops.Low), int.CreateChecked(stops.Span) + 1))
                    .Map(static stop => (Value: (float)stop, Major: stop % ScopeKind.ContourInterval == 0)),
                Format = Some<Func<float, string>>(at => at is 0f && !columns ? DarkroomWords.Write(culture, "Strip.MiddleGrayAxis") : exposure.Format.Write(s_stops, at)),
            })),
            Annotations = [
                Pin(plane, Grid(PhysicalAxis.Horizontal, 0f, s_reference)),
                Pin(plane, Grid(PhysicalAxis.Horizontal, LevelsReading.DisplayWhite, s_white)),
                .. exposure.Value.Filter(at => float.Abs(at) >= stops.Span / int.Max(2, picture.Values.Length))
                    .Map(at => Pin(plane, Grid(PhysicalAxis.Horizontal, at, s_exposure))).ToSeq(),
            ],
            PlotStyle = new(s_plot) { Rules = s_styles },
            ShowLegend = false,
            Probe = Some<Func<PlotPlane, Nearest, View>>((frame, nearest) =>
                (nearest.Data.Find(s_picture).Map(static sample => sample.Value) || nearest.Data.Find(s_source).Map(static sample => sample.Value))
                    .Map<View>(at => Readout(frame, at, DarkroomWords.Write(culture, "Levels.HistogramReading",
                        ("stop", exposure.Format.Write(s_probeStops, at.X)),
                        ("picture", Count(picture, at.X, stops).Map(value => exposure.Format.Write(s_count, value)).IfNone("—")),
                        ("source", Count(levels.PlainHistogram, at.X, stops).Map(value => exposure.Format.Write(s_count, value)).IfNone("—"))), horizontal: false))
                    .IfNone(static () => new View.Layers())),
            Interaction = new Part.Drag<float>(exposure with { Domain = new Domain<float>.Measured(light) }, new Grips<float>(
                value => [new Grip(Key.Slot.Handle, new Vector2(float.Clamp(value, stops.Low, stops.High), heights.Mid))],
                (value, moved, _) => (moved.Head.Map(static grip => grip.At.X).IfNone(value), [])) {
                Placed = static (value, _, _) => Some((value, Key.Slot.Handle)),
                Incremented = Some<Func<float, Key, int, Gear, Option<float>>>((value, _, steps, gear) => Some((float)light.Nudged(value, steps, gear))),
                Assigned = Some<Func<float, Key, double, Option<float>>>((_, _, value) => Some((float)light.Nearest(value).At)),
            }) {
                Activated = activated.Map<Func<SKRect, IO<Unit>>>(run => _ => run),
                Ground = CursorShape.Resizing(PhysicalAxis.Horizontal),
                Face = static (_, _) => new View.Layers(),
            },
        };

        AxisRange Centers(Samples samples) {
            float half = stops.Span / (2f * int.Max(2, samples.Values.Length));
            return AxisRange.Validated(stops.From + half, stops.To - half).ThrowIfFail();
        }
    }

    private static Samples Smooth(Samples samples) {
        float Sample(int index) => samples.Values.Span[int.Clamp(index, 0, samples.Values.Length - 1)];
        return new Samples(Enumerable.Range(0, samples.Values.Length).Select(index =>
            (Sample(index - 2) + 2f * Sample(index - 1) + 3f * Sample(index) + 2f * Sample(index + 1) + Sample(index + 2)) / 9f).ToArray());
    }

    private static Option<float> Count(Samples samples, float stop, AxisRange stops)
        => samples.Values.IsEmpty ? None : Some(samples.Values.Span[int.Clamp(
            int.CreateSaturating((stop - stops.Low) / stops.Span * samples.Values.Length), 0, samples.Values.Length - 1)]);

    internal static Fin<Figure.Field> Density(int columns, int rows, ReadOnlyMemory<float> values) {
        Samples counts = new(values);
        return Figure.Field.Validated(columns, rows, counts)
            .Map(field => field with { Intensity = new Axis.Linear(AxisRange.Validated(0f, Peak(counts.Reach)).ThrowIfFail()) {
                Exponent = Factor.Clamped(0.3f), Notation = s_count,
            } });
    }

    private static View Expanded(DarkroomState room, LevelsReading levels, Bound<float> exposure, SKSize size) {
        ScopeKind scope = room.View.Scope;
        CultureInfo culture = exposure.Format.Culture;
        View chart = scope == ScopeKind.Histogram ? Histogram(levels, exposure, columns: false) with {
                Behavior = Behavior.None with { Help = new View.Text(DarkroomWords.Write(culture, "Levels.HistogramHint")) },
            }
            : levels.ScopePlot.Filter(held => held.Kind == scope).Bind(held => held.Fields
                .At(held.Specification is Scope.Waveform ? room.View.Waveform.Key : 0)
                .Map<View>(plot => FieldChart(room, held.Specification, plot, exposure.Format)))
                .IfNone(() => Measuring(culture));
        return new View.Flex(PhysicalAxis.Vertical,
            chart with { BoxSizing = new BoxSizing(Sizing.Fill, DarkroomInterface.Fixed(size.Height)) },
            new View.Flex(PhysicalAxis.Horizontal,
                new View.Text(Title(culture, (scope, room.View.Waveform))) { Role = TypeRole.Note, MaxLines = 1 }.Stretched(PhysicalAxis.Horizontal),
                HighlightSummary(levels, culture)) { Align = UnitPoint.Center, Gap = Gap.Inner }) {
            BoxSizing = new BoxSizing(DarkroomInterface.Fixed(size.Width), Sizing.Content),
            Gap = Gap.Inner,
        };
    }

    internal static View Measuring(CultureInfo culture)
        => new View.Flex(PhysicalAxis.Horizontal, new View.Text(DarkroomWords.Write(culture, "Levels.Measuring")) {
            Role = TypeRole.Note,
            Spoken = Accessible.Derived with { Role = AccessRole.Status, Live = AccessLive.Polite },
        }) { Align = UnitPoint.Center };

    private static View FieldChart(DarkroomState room, Scope scope, Figure.Field plot, QuantityFormat format) {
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
            _ => [],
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
                 select Readout(plane, sample.Value, DarkroomWords.Write(format.Culture, "Levels.Cell",
                     ("coordinates", plane.Spoken(sample.Value, format)), ("count", format.Write(s_count, count))), horizontal: true))
                    .IfNone(static () => new View.Layers())),
        };
    }

    private static Seq<Pinned> Targets(Scope.Vectorscope scope, PlotPlane.Cartesian plane) {
        const float ReferenceSignal = 0.75f;
        Seq<(Vector2 At, string Label)> points = Seq(
            (Vector3.UnitX, "R"), (Vector3.UnitY, "G"), (Vector3.UnitZ, "B"),
            (Vector3.One - Vector3.UnitX, "Cy"), (Vector3.One - Vector3.UnitY, "Mg"), (Vector3.One - Vector3.UnitZ, "Ye")).Map(target => {
            Vector4 encoded = Vector4.Transform(new Vector4(ReferenceSignal * target.Item1, 1f), scope.ToYpbpr);
            return (new Vector2(encoded.Y, encoded.Z), target.Item2);
        }).Strict();
        return [
            Pin(plane, Grid(PhysicalAxis.Horizontal, 0f, s_reference)),
            Pin(plane, Grid(PhysicalAxis.Vertical, 0f, s_reference)),
            Pin(plane, new Figure.Points(points.Map(static target => target.At).Add(Vector2.Zero))),
            .. points.Map(static target => new Pinned(target.At, new View.Text(target.Label) { Role = TypeRole.Note, Style = new(s_target) }) {
                Align = target.At.X >= 0f ? UnitPoint.BottomTrailing : UnitPoint.BottomLeading,
            }),
        ];
    }

    private static Seq<Figure> Primaries(Gamut gamut) {
        RgbConfiguration rgb = gamut.Configuration.Rgb;
        Vector2 At(Chromaticity xy) => new((float)xy.X, (float)xy.Y);
        return [
            .. s_locus(gamut.Configuration.Xyz.Observer),
            new Figure.Path([At(rgb.ChromaticityR), At(rgb.ChromaticityG), At(rgb.ChromaticityB)]) { Closed = true },
            new Figure.Points([At(rgb.WhitePoint.Chromaticity)]),
        ];
    }

    private static View Readout(PlotPlane plane, Vector2 at, string value, bool horizontal) {
        Axis x = plane.Dimension(PhysicalAxis.Horizontal).IfNone(PlotPlane.Cartesian.Unit.X);
        Axis y = plane.Dimension(PhysicalAxis.Vertical).IfNone(PlotPlane.Cartesian.Unit.Y);
        bool trailing = x.Fraction(at.X) < 0.5f;
        Vector2 corner = new(x.Value(trailing ? 0.98f : 0.02f), y.Value(0.94f));
        return new View.Plotted(plane, [
            Pin(plane, Grid(PhysicalAxis.Horizontal, at.X, s_probe)),
            .. horizontal ? Seq(Pin(plane, Grid(PhysicalAxis.Vertical, at.Y, s_probe))) : [],
            new Pinned(corner, new View.Text(value) { Role = TypeRole.Note, Style = new(StyleRole.Readout) }) {
                Align = trailing ? UnitPoint.TopTrailing : UnitPoint.Start,
            },
        ]) { Style = new(None) { Rules = s_styles } }.Grown();
    }

    private static Pinned Pin(PlotPlane plane, Figure shape)
        => new(plane.Center, new View.Mark(shape) { Style = new(s_reference), Inspect = false });

    private static Pinned Pin(PlotPlane plane, View.Mark mark) => new(plane.Center, mark);

    private static View.Mark Grid(PhysicalAxis axis, float at, StyleRole role)
        => new(new Figure.Grid(axis) { Ticks = [(at, true)] }) { Style = new(role), Inspect = false };

    private static float Peak(Reach reach) => reach.Range.Map(static range => range.High).Filter(static high => high > 0f).IfNone(1f);

    private static AxisRange Symmetric(float span) => AxisRange.Validated(-span, span).ThrowIfFail();

    private static string Title(CultureInfo culture, (ScopeKind Kind, WaveformSignal Signal) mode) => mode.Kind.Map(
        histogram: DarkroomWords.Write(culture, "Levels.Histogram"),
        waveform: DarkroomWords.Write(culture, "Levels.WaveformSignal", ("scope", DarkroomWords.Write(culture, "Levels.Waveform")),
            ("signal", DarkroomWords.Write(culture, SignalName(mode.Signal)))),
        vectorscope: DarkroomWords.Write(culture, "Levels.Vectorscope"),
        chromaticity: DarkroomWords.Write(culture, "Levels.Chromaticity"));

    private static string SignalName(WaveformSignal signal) => signal.Map(
        red: "Levels.Red", green: "Levels.Green", blue: "Levels.Blue", luma: "Levels.Signal");

    private static ColorValue SignalInk(WaveformSignal signal) => signal.Map<ColorValue>(
        red: ChannelInk("#EF8E83", "#A32D21"), green: ChannelInk("#A4D092", "#39652C"), blue: ChannelInk("#89B8EF", "#24588E"),
        luma: DarkroomInterface.Inked(Fraction.Create(0.74f)));

    private static ColorValue ChannelInk(string onDark, string onLight)
        => new ColorValue.Contrasting(new ColorValue.Ground(), [new ColorValue.Fixed(new Unicolour(onDark)), new ColorValue.Fixed(new Unicolour(onLight))]);
}
