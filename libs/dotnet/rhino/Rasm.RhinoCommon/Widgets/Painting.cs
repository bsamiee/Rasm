using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreAnimation;
using CoreGraphics;
using Rasm.RhinoCommon.Display;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;
using static Rasm.RhinoCommon.Widgets.WidgetStyleSheet;

namespace Rasm.RhinoCommon.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class StyleEnvironment(HashMap<ThemeKey, Unicolour> palette, Unicolour view, Unicolour alternate, Unicolour panel, AccessibilityDisplay accessibility, double pickboxRadius, string face) {
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> _colors = [];
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rasm_rhino_color>> _earlier = [];

    public AccessibilityDisplay Accessibility { get; } = accessibility;
    public double PickboxRadius { get; } = pickboxRadius;
    public string Face { get; } = face;
    public bool Dark { get; } = ColorModifier.IsDark(view);
    public HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle> Shadows { get; private set; }

    public (Unicolour Shown, Unicolour Alternate) Grounds(bool onPanel) => onPanel ? (panel, panel) : (view, alternate);

    public StyleEnvironment Renewed(HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle> shadows) {
        (_colors, _earlier, Shadows) = (_earlier, _colors, shadows);
        _colors.Clear();
        return this;
    }

    public Fin<rasm_rhino_color> Color(ColorBinding binding, Unicolour ground, double floor, bool opaque)
        => _colors.TryGetValue((binding, ground, floor, opaque), out Fin<rasm_rhino_color>? held) ? held
        : _colors[(binding, ground, floor, opaque)] = _earlier.TryGetValue((binding, ground, floor, opaque), out Fin<rasm_rhino_color>? earlier) ? earlier
        : from color in RhinoTheme.Resolved(binding, palette, ground, floor)
          let shown = opaque ? ground.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color
          select new rasm_rhino_color { argb = unchecked((uint)RhinoTheme.ToColor(shown).ToArgb()) };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal static class Styles {

    // --- [ENVIRONMENT]

    private static readonly Atom<HashMap<((double Blur, double Alpha, double Corner) Shape, double Scale), rasm_rhino_handle>> s_shadows = Atom(HashMap<((double, double, double), double), rasm_rhino_handle>());

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    internal static IO<StyleEnvironment> Environment(Atom<Option<StyleEnvironment>> latest, Seq<WidgetStyle> styles)
        => from held in latest.Value.Match(Some: static environment => IO.pure(environment), None: static () => Current)
           from shadows in Shadows(held.Accessibility.ReduceTransparency ? [] : styles)
           from renewed in IO.lift(() => held.Renewed(shadows))
           from kept in writeIO(latest, Some(renewed))
           select renewed;

    private static IO<StyleEnvironment> Current
        => from palette in RhinoTheme.HostPalette
           from accessibility in IHostPlatform.Current.Accessibility
           from environment in IO.lift(() => (Ground(palette, RhinoTheme.ViewportBackground), Ground(palette, PanelBackground))
               .Apply((view, panel) => new StyleEnvironment(palette, view, s_grounds(!ColorModifier.IsDark(view)), panel, accessibility, ModelAidSettings.MousePickboxRadius, AppearanceSettings.DefaultFontFaceName))
               .As())
           select environment;

    private static Fin<Unicolour> Ground(HashMap<ThemeKey, Unicolour> palette, ThemeKey key) => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key));

    private static IO<HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle>> Shadows(Seq<WidgetStyle> styles)
        => toSeq(styles.AsEnumerable().SelectMany(static style => style.Shadow.Bind(cast => CornerOf(style).ToOption().Map(corner => (cast.Blur, cast.Alpha, Corner: corner))).AsEnumerable()).Distinct().ToArray()) switch {
            { IsEmpty: true } => IO.pure(HashMap<(double Blur, double Alpha, double Corner), rasm_rhino_handle>()),
            var cast => from scale in IO.lift(static () => (double)NSScreen.Screens.Max(static screen => screen.BackingScaleFactor))
                        from held in cast.Traverse(key => Shadowed(key, scale)).As()
                        select toHashMap(held),
        };

    private static IO<((double Blur, double Alpha, double Corner) Key, rasm_rhino_handle Image)> Shadowed((double Blur, double Alpha, double Corner) key, double scale)
        => s_shadows.Value.Find((key, scale)).Match(
            Some: image => IO.pure((key, image)),
            None: () => (from shape in Blurred(key.Blur, key.Alpha, key.Corner, scale)
                         from image in shape.Acquire()
                         from held in IO.lift(() => s_shadows.Swap(known => known.AddOrUpdate((key, scale), image)))
                         from forgotten in Products.Released(IO.lift(() => ignore(s_shadows.Swap(known => known.Remove((key, scale))))))
                         select (key, image)).Scoped());

    private static IO<DisplayImage> Blurred(double blur, double alpha, double corner, double scale)
        => IO.lift(() => {
            int slice = (int)double.Ceiling((blur + corner) * scale);
            int side = 2 * slice + 1;
            NFloat round = (NFloat)(corner * scale);
            double edge = slice - round;
            double reach = side + 6d * blur * scale;
            double away = 2d * side + reach;
            byte[] pixels = new byte[side * side * 4];
            using CGColorSpace? space = CGColorSpace.CreateSrgb();
            using CGBitmapContext context = new(pixels, side, side, 8, side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
            using NSColor shadow = NSColor.Shadow.ColorWithAlphaComponent((NFloat)alpha);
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

            return (DisplayImage)new DisplayImage.Pixels(pixels, new(side, side));
        });

    private static readonly (double X1, double Y1, double X2, double Y2) s_ease = Eased();

    private static (double X1, double Y1, double X2, double Y2) Eased() {
        using CAMediaTimingFunction curve = CAMediaTimingFunction.FromName(CAMediaTimingFunction.EaseOut);
        (CGPoint first, CGPoint second) = (curve.GetControlPoint(1), curve.GetControlPoint(2));
        return (first.X, first.Y, second.X, second.Y);
    }

    internal static rasm_rhino_transition Transition(WidgetTransition transition, StyleEnvironment environment) {
        (double x1, double y1, double x2, double y2) = transition.Curve.IfNone(s_ease);
        return new() { seconds = environment.Accessibility.ReduceMotion ? 0d : transition.Over.TotalSeconds, x1 = x1, y1 = y1, x2 = x2, y2 = y2 };
    }

    private static Fin<double> CornerOf(WidgetStyle style)
        => style.Corner.Traverse(static corner => corner is Scalar.Constant(var value) ? Fin.Succ(value) : Fault.Of(RhinoReason.Unsupported, corner)).As().Map(static corner => corner.IfNone(0d));

    // --- [ROWS]

    private static readonly ImmutableArray<(rasm_rhino_style_state State, Option<WidgetStyleState> Of)> s_entered =
        [.. Enum.GetValues<rasm_rhino_style_state>().Select(static state => (state, toSeq(WidgetStyleState.Items).Find(held => held.Lowered == state)))];

    extension(DisplayList list) {
        internal (rasm_rhino_style Shown, rasm_rhino_style Alternate) Style(WidgetStyle style, StyleEnvironment environment, (Unicolour Shown, Unicolour Alternate) on) {
            WidgetStyle idle = style with { States = [] };
            (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) preview = list.Paint(style.Preview, idle: None, environment, on, Floor(environment, 4.5d), opaque: false);
            (rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate) resting = list.Surface(idle, idle, marked: false, environment, on);
            rasm_rhino_style lowered = new() {
                preview = preview.Shown,
                shadow = style.Shadow.Bind(cast => environment.Shadows.Find((cast.Blur, cast.Alpha, list.Settled(CornerOf(style)))).Map(image =>
                    new rasm_rhino_shadow { image = image, offset = cast.Offset, blur = cast.Blur })).IfNone(default(rasm_rhino_shadow)),
                font = list.Lowered((
                    style.Face.IfNone(environment.Face),
                    style.Weight.IfNone(Font.FontWeight.Normal),
                    style.Slant.IfNone(Font.FontStyle.Upright),
                    style.Stretch.IfNone(Font.FontStretch.Medium))),
                inset = style.Inset.IfNone(Vector2d.Zero),
                fade = style.Fade.IfNone(default(Interval)),
                gap = style.Gap.IfNone(0d),
                pickbox_radius = style.PickboxRadius.IfNone(environment.PickboxRadius),
                occluded_opacity = style.OccludedOpacity.IfNone(0d),
                inactive_opacity = style.InactiveOpacity.IfNone(1d),
                inactive_width = style.InactiveWidth.IfNone(1d),
                ghosted_opacity = style.GhostedOpacity.IfNone(0d),
                tracking = style.Tracking.IfNone(0d),
                point_style = style.Point.IfNone(PointStyle.Simple),
                flags = style.Uppercase.IfNone(noneValue: false) ? rasm_rhino_style_flags.uppercase : default,
            };
            rasm_rhino_style alternate = lowered with { preview = preview.Alternate };
            ImmutableArray<(rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate)> states = ImmutableArray.CreateRange(s_entered, row => (
                Own: row.Of.Bind(style.States.Find),
                Marked: environment.Accessibility.DifferentiateWithoutColor && row.State is rasm_rhino_style_state.hover or rasm_rhino_style_state.pressed or rasm_rhino_style_state.selected) switch {
                    ( { IsNone: true }, false) => resting,
                    var (own, marked) => list.Surface(idle, own.Map(idle.Combine).IfNone(idle), marked, environment, on),
                });
            ImmutableArray.CreateRange(states, static state => state.Shown).AsSpan().CopyTo(lowered.states);
            ImmutableArray.CreateRange(states, static state => state.Alternate).AsSpan().CopyTo(alternate.states);
            return (lowered, alternate);
        }

        internal rasm_rhino_gradient Fill(Gradient gradient, StyleEnvironment environment, Unicolour on)
            => new() {
                from = list.Lowered(gradient.From),
                to = list.Lowered(gradient.To),
                repeat = list.Lowered(gradient.Repeat),
                stops = list.StopRows(gradient.Stops, environment, (on, on), Floor(environment, 4.5d), opaque: false).Shown,
                type = gradient.Type,
            };

        private (rasm_rhino_state_style Shown, rasm_rhino_state_style Alternate) Surface(
            WidgetStyle idle, WidgetStyle state, bool marked, StyleEnvironment environment, (Unicolour Shown, Unicolour Alternate) on) {
            bool solid = environment.Accessibility.ReduceTransparency || environment.Accessibility.IncreaseContrast;
            (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) fill = list.Paint(state.Fill, idle.Fill, environment, on, Floor(environment, 4.5d), solid && state.Ink.IsSome);
            (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) stroke = list.Paint(state.Stroke, idle.Stroke, environment, on, Floor(environment, 4.5d), opaque: false);
            (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) ink = list.Paint(state.Ink, idle.Ink, environment, on, Floor(environment, 7d), opaque: false);
            (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) halo =
                list.Paint(marked ? state.Halo | Some<WidgetPaint>(GroundHalo) : state.Halo, idle.Halo, environment, on, Floor(environment, 4.5d), opaque: false);
            rasm_rhino_state_style shown = new() {
                fill = fill.Shown,
                stroke = stroke.Shown,
                ink = ink.Shown,
                halo = halo.Shown,
                width = list.Lowered(state.Width.IfNone(0d) * Math.Max(state.WidthFactor.IfNone(1d), marked ? 1.5d : 0d) + Floor(environment, 0.5d)),
                opacity = list.Lowered(state.Opacity.Map(stated => solid && stated is Scalar.Constant(> 0d and < 1d) ? 1d : stated).IfNone(1d)),
                extent = list.Lowered(state.Extent.IfNone(0d)),
                inner = list.Lowered(state.Inner.IfNone(0d)),
                corner = list.Lowered(state.Corner.IfNone(0d)),
                font_size = list.Lowered(state.FontSize.IfNone(0d)),
                transition = state.Transition.Map(timing => Transition(timing, environment)).IfNone(default(rasm_rhino_transition)),
                halo_width = state.HaloWidth.IfNone(marked ? 1d : 0d) + Floor(environment, 0.5d),
                dash_on = state.Dash.Map(static dash => dash.On).IfNone(0d),
                dash_off = state.Dash.Map(static dash => dash.Off).IfNone(0d),
            };
            return (shown, shown with { fill = fill.Alternate, stroke = stroke.Alternate, ink = ink.Alternate, halo = halo.Alternate });
        }

        private (rasm_rhino_paint Shown, rasm_rhino_paint Alternate) Paint(
            Option<WidgetPaint> paint, Option<WidgetPaint> idle, StyleEnvironment environment, (Unicolour Shown, Unicolour Alternate) on, double floor, bool opaque)
            => paint.Map(held => held.Switch<(DisplayList List, Option<WidgetPaint> Idle, StyleEnvironment Environment, (Unicolour Shown, Unicolour Alternate) On, double Floor, bool Opaque), (rasm_rhino_paint Shown, rasm_rhino_paint Alternate)>(
                (list, idle, environment, on, floor, opaque),
                @fixed: static (state, painted) => Each(
                    state.List.Colors(painted.Color, state.Environment, state.On, state.Floor, state.Opaque), default(rasm_rhino_paint), static (row, color) => row with { color = color }),
                hsv: static (state, painted) => Shared(new rasm_rhino_paint { color_components = state.List.Hued(painted) }),
                ramp: static (state, painted) => Each(
                    state.List.StopRows(painted.Stops, state.Environment, state.On, state.Floor, state.Opaque),
                    new rasm_rhino_paint { at = state.List.Lowered(painted.At) },
                    static (row, stops) => row with { stops = stops }),
                shifted: static (state, painted) => state.List.Paint(
                    state.List.Settled(state.Idle.Traverse(prior => painted.By.FoldM(prior, static (paint, modifier) => paint.Modified(modifier)).As()).As()),
                    idle: None,
                    state.Environment,
                    state.On,
                    state.Floor,
                    state.Opaque))).IfNone(default((rasm_rhino_paint Shown, rasm_rhino_paint Alternate)));

        private (rasm_rhino_color Shown, rasm_rhino_color Alternate) Colors(
            ColorBinding binding, StyleEnvironment environment, (Unicolour Shown, Unicolour Alternate) on, double floor, bool opaque)
            => (list.Settled(environment.Color(binding, on.Shown, floor, opaque)), list.Settled(environment.Color(binding, on.Alternate, floor, opaque)));

        private (rasm_rhino_range Shown, rasm_rhino_range Alternate) StopRows(
            Seq<GradientStop> stops, StyleEnvironment environment, (Unicolour Shown, Unicolour Alternate) on, double floor, bool opaque) {
            (rasm_rhino_stop Shown, rasm_rhino_stop Alternate)[] rows = [.. stops.AsEnumerable().Select(stop => stop.Color.Match(
                Left: binding => Each(list.Colors(binding, environment, on, floor, opaque), new rasm_rhino_stop { position = list.Lowered(stop.Position) }, static (row, color) => row with { color = color }),
                Right: hsv => Shared(new rasm_rhino_stop { position = list.Lowered(stop.Position), color_components = list.Hued(hsv) })))];
            rasm_rhino_range lowered = list.Stops.Add(System.Array.ConvertAll(rows, static row => row.Shown));
            return (lowered, System.Array.TrueForAll(rows, static row => row.Shown.color.argb == row.Alternate.color.argb)
                ? lowered
                : list.Stops.Add(System.Array.ConvertAll(rows, static row => row.Alternate)));
        }

        private rasm_rhino_range Hued(WidgetPaint.Hsv paint) => list.Scalars.Add(Seq(paint.Hue, paint.Saturation, paint.Value, paint.Alpha), list.Lowered);
    }

    private static (TRow Shown, TRow Alternate) Shared<TRow>(TRow row) => (row, row);

    private static (TRow Shown, TRow Alternate) Each<T, TRow>((T Shown, T Alternate) pair, TRow row, Func<TRow, T, TRow> write) => (write(row, pair.Shown), write(row, pair.Alternate));

    private static double Floor(StyleEnvironment environment, double raised) => environment.Accessibility.IncreaseContrast ? raised : 0d;
}
