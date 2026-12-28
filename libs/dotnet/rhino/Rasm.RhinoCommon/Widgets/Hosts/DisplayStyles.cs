using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class DisplayStyles(DisplayRows rows, DisplayPrograms programs) {
    private readonly Pool<rhino_piece> _pieces = rows.Pool<rhino_piece>(rhino_display_pool.pieces);
    private readonly Pool<rhino_format> _formats = rows.Pool<rhino_format>(rhino_display_pool.formats);
    private readonly Pool<rhino_stop> _stops = rows.Pool<rhino_stop>(rhino_display_pool.stops);
    private readonly Pool<rhino_gradient> _gradients = rows.Pool<rhino_gradient>(rhino_display_pool.gradients);
    private readonly Pool<rhino_style> _styles = rows.Pool<rhino_style>(rhino_display_pool.styles);
    private readonly Pool<rhino_font> _fonts = rows.Pool<rhino_font>(rhino_display_pool.fonts);
    private readonly Pool<rhino_readout_run> _readoutRuns = rows.Pool<rhino_readout_run>(rhino_display_pool.readout_runs);
    private readonly Pool<rhino_range> _texts = rows.Pool<rhino_range>(rhino_display_pool.texts);
    private readonly Pool<char> _characters = rows.Pool<char>(rhino_display_pool.characters);
    private readonly Pool<double> _dashes = rows.Pool<double>(rhino_display_pool.dashes);

    private readonly OrderedDictionary<
        (WidgetStyleSheet Sheet, WidgetStyle Own, WidgetRole Role, Option<uint> Series, DisplayPrograms.Location Location, Option<Scalar> Extent),
        WidgetStyle> _requests = rows.Ordered<
        (WidgetStyleSheet Sheet, WidgetStyle Own, WidgetRole Role, Option<uint> Series, DisplayPrograms.Location Location, Option<Scalar> Extent),
        WidgetStyle>();
    private readonly Dictionary<string, rhino_range> _strings = rows.Cache<string, rhino_range>(StringComparer.Ordinal);
    private readonly Dictionary<DashPattern, rhino_range> _patterns = rows.Cache<DashPattern, rhino_range>();
    private readonly Dictionary<(ReadoutFormat Format, CultureInfo Language), uint> _formatted = rows.Cache<(ReadoutFormat, CultureInfo), uint>();
    private readonly Dictionary<(string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch), uint> _fonted =
        rows.Cache<(string, Font.FontWeight, Font.FontStyle, Font.FontStretch), uint>();
    private DimensionStyle.AngleDisplayFormat _angles;
    private CultureInfo _culture = CultureInfo.InvariantCulture;

    internal WidgetStyle this[uint index] => _requests.GetAt((int)index).Value;

    internal void FormatWith(DimensionStyle.AngleDisplayFormat angles, CultureInfo culture) => (_angles, _culture) = (angles, culture);

    internal uint Rows(StyleEnvironment environment) {
        (rhino_range shown, rhino_range alternate) = _styles.AddAlternates([.. _requests.Select(request =>
            programs.In(request.Key.Location, () => Style(request.Value, environment)))]);
        return alternate.first == shown.first ? 0u : alternate.first;
    }

    internal rhino_range Text(string text) => text.Length is 0 ? default : DisplayRows.Intern(_strings, text, key => _characters.Add(key.AsSpan()));

    private uint FontRow((string Family, Font.FontWeight Weight, Font.FontStyle Slant, Font.FontStretch Stretch) font)
        => DisplayRows.Intern(_fonted, font, key => _fonts.Add(new rhino_font { family = Text(key.Family), weight = key.Weight, style = key.Slant, stretch = key.Stretch }));

    internal uint Requested(WidgetStyleSheet sheet, WidgetRole role, Option<uint> series, WidgetStyle own, Option<Scalar> extent = default)
        => DisplayRows.Index(_requests, (Sheet: sheet, Own: own, Role: role, Series: series, Location: programs.LocationOf, Extent: extent), static key => {
            WidgetStyle style = key.Sheet[key.Role, key.Series].Combine(key.Own);
            return style with { Extent = style.Extent || key.Extent };
        });

    internal rhino_range Text(Limit limit) => limit.Refusal.Map(static reason => LocalText.Of(reason.Message).Local).Map(Text).IfNone(default(rhino_range));

    internal uint Format(ReadoutFormat format, Option<CultureInfo> language = default)
        => DisplayRows.Intern(_formatted, (Format: format, Language: language.IfNone(_culture)), key => _formats.Add((key.Format switch {
            ReadoutFormat.Measured { Notation: Notation.Number { Decimals: var places, Suffix: var suffix } }
                => new rhino_format { kind = rhino_format_kind.number, factor = 1d, dimension = 1, digits = places, suffix = Text(suffix) },
            ReadoutFormat.Measured { Notation: Notation.Spatial { Power: var power, Places: var places } }
                => new rhino_format { kind = rhino_format_kind.length, dimension = power, digits = places.IfNone(-1) },
            ReadoutFormat.Measured { Notation: Notation.Angle { Unit: var unit, Places: var places } } => new rhino_format {
                kind = rhino_format_kind.angle,
                dimension = 1,
                digits = places.IfNone(-1),
                angle = unit switch {
                    UnitsNet.Units.AngleUnit.Radian => DimensionStyle.AngleDisplayFormat.Radians,
                    UnitsNet.Units.AngleUnit.Gradian => DimensionStyle.AngleDisplayFormat.Grads,
                    _ => _angles,
                },
            },
            ReadoutFormat.Measured { Notation: Notation.Time } => _formats.Rows[(int)Format(ReadoutFormat.Clock, key.Language)],
            ReadoutFormat.Measured { Notation: Notation.Physical { Unit: var unit, Places: var places } } => new rhino_format {
                kind = rhino_format_kind.number,
                factor = UnitsNet.UnitsNetSetup.Default.Quantities.GetUnitInfo(unit).ConversionFromBase switch {
                    { NestedFunction: null, Exponent: 1 } conversion when conversion.ConstantTerm.ToDouble() is 0d => conversion.Coefficient.ToDouble(),
                    var conversion => rows.Failing(Fault.Of(RhinoReason.Unsupported, (unit, conversion)), 1d),
                },
                dimension = 1,
                digits = places.IfNone(-1),
                suffix = Text(UnitsNet.UnitsNetSetup.Default.UnitAbbreviations.GetDefaultAbbreviation(unit, key.Language)),
            },
            ReadoutFormat.Split { Pieces: var pieces } => Split(pieces),
            ReadoutFormat.Named { Labels: var labels } => new rhino_format {
                kind = rhino_format_kind.item,
                dimension = 1, digits = -1, items = _texts.Add(labels, Text),
            },
        }) with { zero = key.Language.NumberFormat.NativeDigits[0] is [not '0' and var zero] ? zero : default(ushort) }));

    private rhino_format Split(Seq<(double Radix, string Separator, int Padding)> pieces)
        => new() {
            kind = rhino_format_kind.split,
            dimension = 1,
            digits = -1,
            pieces = _pieces.Add(pieces, piece => new rhino_piece { radix = piece.Radix, separator = Text(piece.Separator), padding = piece.Padding }),
        };

    internal rhino_range Readout(Readout readout, WidgetStyle style, StyleEnvironment environment)
        => _readoutRuns.Add(readout.Runs, run => (run switch {
            ReadoutRun.Text { Content: var content } => new rhino_readout_run { kind = rhino_readout_kind.text, text = Text(content) },
            ReadoutRun.Value { Of: var value, Format: var format } => new rhino_readout_run { kind = rhino_readout_kind.value, value = programs.Lowered(value), format = Format(format, run.Language) },
            ReadoutRun.Field field => new rhino_readout_run {
                kind = rhino_readout_kind.value, value = programs.Lowered(field.Of.Number()), format = Format(field.Format, run.Language),
                field = new() { first = programs.First(field.Of), count = 1u }, accelerator = field.Accelerator.Map(char.ToUpperInvariant).IfNone(default(char)),
            },
            ReadoutRun.Displacement => new rhino_readout_run { kind = rhino_readout_kind.displacement },
        }) with {
            unless = programs.Lowered(run.When <= 0d),
            size = run.Size.Map(programs.Lowered).IfNone(default(rhino_scalar)),
            accent = programs.Lowered(run.Accent),
            refused = run is ReadoutRun.Field { Of.Refused.IsSome: true } ? DisplayPrograms.Whole : programs.Lowered(run.Refused),
            font = DisplayRows.Indexed(run.Weight, weight => Lettered(style with { Weight = weight }, environment)),
        });

    private uint Lettered(WidgetStyle style, StyleEnvironment environment)
        => FontRow((
            style.Face.IfNone(environment.Face),
            style.Weight.Filter(static weight => weight is not Font.FontWeight.Unset).IfNone(Font.FontWeight.Normal),
            style.Slant.Filter(static slant => slant is not Font.FontStyle.Unset).IfNone(Font.FontStyle.Upright),
            style.Stretch.Filter(static stretch => stretch is not Font.FontStretch.Unset).IfNone(Font.FontStretch.Medium)));

    internal rhino_range Gradient(Option<Gradient> fill, StyleEnvironment environment) => DisplayRows.Indexed(fill, gradient => _gradients.Add(Fill(gradient, environment)));

    private static readonly ImmutableArray<(rhino_style_state State, Option<WidgetStyleState> Of)> s_entered =
        [.. Enum.GetValues<rhino_style_state>().Select(static state => (state, toSeq(WidgetStyleState.Items).Find(held => held.Lowered == state)))];

    private (rhino_style Shown, rhino_style Alternate) Style(WidgetStyle style, StyleEnvironment environment) {
        WidgetStyle idle = style.ForState(None);
        uint baseFont = Lettered(idle, environment);
        bool lessMotion = environment.Choices.Contains(DisplayChoice.LessMotion);
        bool withoutColor = environment.Choices.Contains(DisplayChoice.WithoutColor);
        (rhino_paint preview, rhino_paint alternatePreview) = Paint(style.Preview, idle: None, environment, environment.Floor(4.5d), opaque: false);
        (rhino_state_style Shown, rhino_state_style Alternate) resting = Stated(idle, idle, resting: None, marked: false, baseFont, environment);
        rhino_style lowered = new() {
            preview = preview,
            shadow = (from cast in style.Shadow
                      from box in rows.Settled(environment.Shadowed(style))
                      from image in environment.Shadows.Find(box)
                      select new rhino_shadow { image = image, offset = cast.Offset, blur = cast.Blur }).IfNone(default(rhino_shadow)),
            leave = Transition(style.Leave, lessMotion, fadesOnly: true),
            font = baseFont,
            inset = style.Inset.IfNone(Vector2d.Zero),
            fade = style.Fade.IfNone(default(Interval)),
            approach = style.Reveal.Map(static reveal => reveal.Approach).IfNone(default(Interval)),
            cover = style.Cover.IfNone(0d),
            gap = style.Gap.IfNone(0d),
            pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
            occluded_opacity = style.OccludedOpacity.IfNone(style.Depth.Exists(static depth => depth == WidgetDepth.XRay) ? 0.30d : 0d),
            occluded_dash = Dashes(style.OccludedDash),
            inactive_opacity = style.InactiveOpacity.IfNone(1d),
            inactive_width = style.InactiveWidth.IfNone(1d),
            ghosted_opacity = style.GhostedOpacity.IfNone(0d),
            tracking = style.Tracking.IfNone(0d),
            point_style = style.Point.IfNone(PointStyle.Simple),
            point_rotation = style.PointRotation.IfNone(0f),
            taper_position = style.Taper.Map(static taper => taper.Position).IfNone(0f),
            taper_thickness = style.Taper.Map(static taper => taper.Thickness).IfNone(0f),
            end_thickness = style.Taper.Map(static taper => taper.End).IfNone(0f),
            flags = (style.Uppercase.IfNone(noneValue: false) ? rhino_style_flags.uppercase : rhino_style_flags.none)
                | (style.Taper.IsSome ? rhino_style_flags.taper : rhino_style_flags.none)
                | (style.Blend.Exists(static blend => blend is SKBlendMode.Plus) ? rhino_style_flags.add : rhino_style_flags.none)
                | style.Depth.Map(static depth => depth.Lowered).IfNone(rhino_style_flags.none),
            reveal = style.Reveal.Map(static reveal => reveal.Lowered).IfNone(rhino_reveal.always),
        };
        rhino_style alternate = lowered with { preview = alternatePreview };
        ImmutableArray<(rhino_state_style Shown, rhino_state_style Alternate)> states = ImmutableArray.CreateRange(s_entered, row => (
            Styled: row.Of.Exists(style.States.ContainsKey),
            Marked: withoutColor && row.State is rhino_style_state.hover or rhino_style_state.pressed
                or rhino_style_state.selected or rhino_style_state.focused or rhino_style_state.faulted) switch {
                    (false, false) => resting,
                    var (_, marked) => Stated(idle, style.ForState(row.Of), Some(resting.Shown), marked, baseFont, environment),
                });
        ImmutableArray.CreateRange(states, static state => state.Shown).AsSpan().CopyTo(lowered.states);
        ImmutableArray.CreateRange(states, static state => state.Alternate).AsSpan().CopyTo(alternate.states);
        return (lowered, alternate);
    }

    private rhino_gradient Fill(Gradient gradient, StyleEnvironment environment)
        => new() {
            from = programs.Lowered(gradient.From),
            to = programs.Lowered(gradient.To),
            repeat = programs.Lowered(gradient.Repeat),
            stops = _stops.Add(gradient.Stops, stop => Stop(stop, environment, environment.Floor(4.5d), opaque: false).Shown),
            type = gradient.Type,
        };

    private (rhino_state_style Shown, rhino_state_style Alternate) Stated(WidgetStyle idle, WidgetStyle state,
        Option<rhino_state_style> resting, bool marked, uint baseFont, StyleEnvironment environment) {
        double widthFloor = environment.Floor(0.5d);
        (rhino_paint fill, rhino_paint alternateFill) = Paint(state.Fill, idle.Fill, environment, environment.Floor(4.5d), environment.Solid && state.Ink.IsSome);
        (rhino_paint stroke, rhino_paint alternateStroke) = Paint(state.Stroke, idle.Stroke, environment, environment.Floor(4.5d), opaque: false);
        (rhino_paint ink, rhino_paint alternateInk) = Paint(state.Ink, idle.Ink, environment, environment.Floor(7d), opaque: false);
        (rhino_paint halo, rhino_paint alternateHalo) = Paint(marked ? state.Halo | Some<WidgetPaint>(WidgetStyleSheet.GroundHalo)
            : state.Halo, idle.Halo, environment, environment.Floor(4.5d), opaque: environment.Choices.Contains(DisplayChoice.MoreContrast));
        Scalar width = state.Width.IfNone(0d) * double.Max(state.WidthFactor.IfNone(1d), marked ? 1.5d : 0d);
        double haloBase = double.Max(state.HaloWidth.IfNone(0d), marked ? 1d : 0d);
        uint stateFont = Lettered(state, environment);
        rhino_state_style shown = Cornered(new rhino_state_style {
            fill = fill,
            stroke = stroke,
            ink = ink,
            halo = halo,
            width = programs.Lowered(widthFloor > 0d ? (width > 0d).Choose(width + widthFloor, width) : width),
            opacity = programs.Lowered(state.Opacity.IfNone(1d)),
            extent = programs.Lowered(state.Extent.IfNone(0d)),
            inner = programs.Lowered(state.Inner.IfNone(0d)),
            font_size = programs.Lowered(state.FontSize.IfNone(0d)),
            font = stateFont == baseFont ? 0u : stateFont + 1u,
            halo_width = haloBase > 0d ? haloBase + widthFloor : 0d,
            dash = Dashes(state.Dash),
        }, state.Corners.IfNone(default(Corners)));
        bool fadesOnly = resting.ForAll(baseline => Pool.Equal(in baseline.width, in shown.width)
            && Pool.Equal(in baseline.extent, in shown.extent)
            && Pool.Equal(in baseline.inner, in shown.inner)
            && Pool.Equal(in baseline.font_size, in shown.font_size)
            && baseline.halo_width == shown.halo_width
            && Pool.Equal(in baseline.dash, in shown.dash)
            && Pool.Equal(in baseline.corners, in shown.corners));
        rhino_state_style timed = shown with {
            transition = Transition(state.Transition, environment.Choices.Contains(DisplayChoice.LessMotion), fadesOnly),
        };
        return (timed, timed with { fill = alternateFill, stroke = alternateStroke, ink = alternateInk, halo = alternateHalo });
    }

    private rhino_transition Transition(Option<TimingCurve> timing, bool lessMotion, bool fadesOnly)
        => timing.Filter(_ => !lessMotion || fadesOnly)
            .Map(curve => rows.Settled(PartMotion.Timed(lessMotion && curve is TimingCurve.Eased { Easing: { Y1: < 0d or > 1d } or { Y2: < 0d or > 1d } } eased
                ? eased with { Easing = Easing.EaseOut } : curve, lessMotion)))
            .IfNone(default(rhino_transition));

    private static rhino_state_style Cornered(rhino_state_style row, Corners corners) {
        ReadOnlySpan<float> radii = [corners.TopLeft, corners.TopRight, corners.BottomRight, corners.BottomLeft];
        radii.CopyTo(row.corners);
        return row;
    }

    private (rhino_paint Shown, rhino_paint Alternate) Paint(Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, double floor, bool opaque)
        => paint.Map(held => held switch {
            WidgetPaint.Fixed { Color: var color } => Each(Colors(color, environment, floor, opaque), default(rhino_paint), static (row, lowered) => row with { color = lowered }),
            WidgetPaint.Hsv hsv => Shared(new rhino_paint { color_components = Hued(hsv) }),
            WidgetPaint.Ramp { At: var at, Stops: var stops } => Each(StopRows(stops, environment, floor, opaque),
                new rhino_paint { at = programs.Lowered(at) }, static (row, rows) => row with { stops = rows }),
            WidgetPaint.Shifted { By: var by } => Paint(rows.Settled(idle.Traverse(prior => by.FoldM(prior,
                static (current, modifier) => current.Modified(modifier)).As()).As()), idle: None, environment, floor, opaque),
        }).IfNone(default((rhino_paint Shown, rhino_paint Alternate)));

    internal (rhino_color Shown, rhino_color Alternate) Colors(ColorBinding binding, StyleEnvironment environment, double floor, bool opaque) {
        (Fin<rhino_color> shown, Fin<rhino_color> alternate) = environment.Colors(binding, floor, opaque: false);
        (Fin<rhino_color> solidShown, Fin<rhino_color> solidAlternate) = opaque && (Visible(shown) || Visible(alternate))
            ? environment.Colors(binding, floor, opaque: true) : (shown, alternate);
        return (rows.Settled(Visible(shown) ? solidShown : shown), rows.Settled(Visible(alternate) ? solidAlternate : alternate));

        static bool Visible(Fin<rhino_color> color) => color.Exists(static held => held.argb >> 24 is not 0u);
    }

    private (rhino_range Shown, rhino_range Alternate) StopRows(Seq<GradientStop> stops, StyleEnvironment environment, double floor, bool opaque)
        => _stops.AddAlternates([.. stops.AsEnumerable().Select(stop => Stop(stop, environment, floor, opaque))]);

    private (rhino_stop Shown, rhino_stop Alternate) Stop(GradientStop stop, StyleEnvironment environment, double floor, bool opaque)
        => stop.Color switch {
            WidgetPaint.Fixed { Color: var binding } => Each(Colors(binding, environment, floor, opaque),
                new rhino_stop { position = programs.Lowered(stop.Position) }, static (row, color) => row with { color = color }),
            WidgetPaint.Hsv hsv => Shared(new rhino_stop { position = programs.Lowered(stop.Position), color_components = Hued(hsv) }),
            WidgetPaint.Ramp or WidgetPaint.Shifted => rows.Failing(Fault.Of(RhinoReason.Unsupported, stop), default((rhino_stop Shown, rhino_stop Alternate))),
        };

    private rhino_range Hued(WidgetPaint.Hsv paint) => programs.Lowered(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha));

    private rhino_range Dashes(Option<DashPattern> dash)
        => dash.Map(pattern => pattern.Lengths.IsEmpty ? new rhino_range { first = 1u }
            : DisplayRows.Intern(_patterns, pattern, key => _dashes.Add(key.Cycle.AsSpan()))).IfNone(default(rhino_range));

    private static (TRow Shown, TRow Alternate) Shared<TRow>(TRow row) => (row, row);

    private static (TRow Shown, TRow Alternate) Each<T, TRow>((T Shown, T Alternate) pair, TRow row, Func<TRow, T, TRow> write) => (write(row, pair.Shown), write(row, pair.Alternate));
}

internal sealed record BoxShadow(double Blur, double Alpha, Option<System.Drawing.Color> Color, Corners Corners);

[SupportedOSPlatform("macos")]
internal sealed class StyleEnvironment(
    HashMap<ThemeKey, Unicolour> palette, Unicolour view, Unicolour alternate, LanguageExt.HashSet<DisplayChoice> choices,
    double pickboxRadius, string face, CultureInfo culture) {
    private sealed class FrameCache<TKey, TValue> where TKey : notnull where TValue : notnull {
        private Dictionary<TKey, TValue> _current = [];
        private Dictionary<TKey, TValue> _previous = [];

        internal Unit Advance() {
            (_current, _previous) = (_previous, _current);
            _current.Clear();
            return unit;
        }

        internal TValue At(TKey key, Func<TKey, TValue> create)
            => _current.TryGetValue(key, out TValue? value) ? value : _current[key] = _previous.TryGetValue(key, out TValue? previous) ? previous : create(key);
    }

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    private readonly FrameCache<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rhino_color>> _colors = new();
    private readonly FrameCache<(BoxShadow Shadow, double Scale), DisplayImage.Pixels> _rasters = new();

    public LanguageExt.HashSet<DisplayChoice> Choices { get; } = choices;
    public double PickboxRadius { get; } = pickboxRadius;
    public string Face { get; } = face;
    public CultureInfo Culture { get; } = culture;
    public bool Dark { get; } = ColorModifier.IsDark(view);
    public bool Solid => Choices.Contains(DisplayChoice.LessTransparency) || Choices.Contains(DisplayChoice.MoreContrast);
    public HashMap<BoxShadow, rhino_handle> Shadows { get; private set; }

    public double Floor(double raised) => Choices.Contains(DisplayChoice.MoreContrast) ? raised : 0d;

    public void Installed(HashMap<BoxShadow, rhino_handle> shadows) => Shadows = shadows;

    public (Fin<rhino_color> Shown, Fin<rhino_color> Alternate) Colors(ColorBinding binding, double floor, bool opaque)
        => (Color(binding, view, floor, opaque), Color(binding, alternate, floor, opaque));

    private Fin<rhino_color> Color(ColorBinding binding, Unicolour ground, double floor, bool opaque)
        => _colors.At((binding, ground, floor, opaque), key =>
            from color in key.Binding.Resolved(palette, key.On, key.Floor)
            let shown = key.Opaque ? key.On.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color
            select Native.Argb(RhinoTheme.ToColor(shown)));

    internal static IO<StyleEnvironment> Of(Option<SolvedTheme> theme, Option<StyleEnvironment> prior) {
        LanguageExt.HashSet<DisplayChoice> choices = theme.Map(static held => held.Host.Choices).IfNone(HashSet<DisplayChoice>());
        return IO.lift(() => (Face: WidgetStyle.DefaultFace(theme), Pickbox: ModelAidSettings.MousePickboxRadius,
            Culture: theme.Map(static held => held.Host.Format.Culture).IfNone(static () => CultureInfo.GetCultureInfo(AppearanceSettings.LanguageIdentifier)))).Bind(current =>
                prior.Filter(held => held.Choices == choices && held.Culture.Equals(current.Culture) && held.PickboxRadius == current.Pickbox
                    && string.Equals(held.Face, current.Face, StringComparison.Ordinal)).Match(
                    Some: static held => IO.pure(held),
                    None: () => from palette in RhinoTheme.HostPalette
                                from view in IO.lift(palette.Find(RhinoTheme.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, RhinoTheme.ViewportBackground)))
                                select new StyleEnvironment(palette, view,
                                    s_grounds(!ColorModifier.IsDark(view)), choices, current.Pickbox, current.Face, current.Culture)));
    }

    internal IO<Seq<(BoxShadow Key, DisplayImage Image)>> Rasters(Seq<WidgetStyle> styles, IO<double> density)
        => from begun in IO.lift(() => _colors.Advance().Return(_rasters.Advance()))
           from shadows in Choices.Contains(DisplayChoice.LessTransparency)
               ? IO.pure(Seq<BoxShadow>()) : IO.lift(styles.Traverse(Shadowed).As().Map(static found => found.Somes().Distinct().Strict()))
           from drawn in shadows.IsEmpty ? IO.pure(Seq<(BoxShadow Key, DisplayImage Image)>()) : density.Map(scale =>
               shadows.Map(shadow => (Key: shadow, Image: (DisplayImage)_rasters.At((shadow, scale), static key => Blurred(key.Shadow, key.Scale)))).Strict())
           select drawn;

    internal Fin<Option<BoxShadow>> Shadowed(WidgetStyle style)
        => style.Shadow.Traverse(cast => cast.Color.Traverse(binding => Color(binding, view, 0d, opaque: false).Map(Native.Argb)).As()
            .Map(color => new BoxShadow(cast.Blur, cast.Alpha, color, style.Corners.IfNone(default(Corners))))).As();

    private static DisplayImage.Pixels Blurred(BoxShadow box, double scale) {
        (double blur, double alpha, Option<System.Drawing.Color> color, Corners corners) = box;
        double corner = corners.Largest;
        int slice = (int)double.Ceiling((blur + corner) * scale);
        int side = 2 * slice + 1;
        NFloat round = (NFloat)(corner * scale);
        double edge = slice - round;
        double reach = side + 6d * blur * scale;
        double away = 2d * side + reach;
        byte[] pixels = new byte[side * side * 4];
        using CGColorSpace? space = CGColorSpace.CreateSrgb();
        using CGBitmapContext context = new(pixels, side, side, 8, (nint)side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
        using NSColor shadow = color.Match(
            Some: argb => NSColor.FromSrgb(argb.R / (float)byte.MaxValue, argb.G / (float)byte.MaxValue, argb.B / (float)byte.MaxValue, (NFloat)(alpha * argb.A / byte.MaxValue)),
            None: () => NSColor.Shadow.ColorWithAlphaComponent((NFloat)alpha));
        Seq((false, false), (true, false), (false, true), (true, true)).Iter(quadrant => {
            (bool right, bool far) = quadrant;
            using CGPath shape = new();
            shape.AddRoundedRect(new CGRect((right ? side - edge - reach : edge) + away, far ? side - edge - reach : edge, reach, reach), round, round);
            context.SaveState();
            context.ClipToRect(new CGRect(right ? slice + 1d : 0d, far ? slice + 1d : 0d, right ? slice : slice + 1d, far ? slice : slice + 1d));
            context.SetShadow(new CGSize(-away, 0d), (NFloat)(blur * scale), shadow.CGColor);
            context.AddPath(shape);
            context.FillPath();
            context.RestoreState();
        });
        return new DisplayImage.Pixels(pixels, new System.Drawing.Size(side, side));
    }
}
