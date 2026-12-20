using Rasm.RhinoCommon.Widgets.Drawing;
using System.Collections.Generic;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CoreGraphics;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rhino.ApplicationSettings;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record BoxShadow(double Blur, double Alpha, Option<System.Drawing.Color> Color, Corners Corners);

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class StyleEnvironment(
    Func<ThemeKey, Fin<Unicolour>> palette, Unicolour view, Unicolour alternate, LanguageExt.HashSet<DisplayChoice> choices,
    double pickboxRadius, string face, CultureInfo culture) {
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
            from color in RhinoTheme.Resolved(key.Binding, palette, key.On, key.Floor)
            let shown = key.Opaque ? key.On.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color
            select Native.Argb(RhinoTheme.ToColor(shown)));

    // --- [READING]

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    internal static IO<StyleEnvironment> Of(Option<Rasm.Skia.Styling.SolvedTheme> theme, Option<StyleEnvironment> prior) {
        LanguageExt.HashSet<DisplayChoice> choices = theme.Map(static held => held.Host.Choices).IfNone(HashSet<DisplayChoice>());
        return IO.lift(() => (Face: WidgetStyle.DefaultFace(theme), Culture: theme.Map(static held => held.Host.Format.Culture)
            .IfNone(static () => CultureInfo.GetCultureInfo(AppearanceSettings.LanguageIdentifier)))).Bind(text =>
                prior.Filter(held => held.Choices == choices && held.Culture.Equals(text.Culture) && string.Equals(held.Face, text.Face, StringComparison.Ordinal)).Match(
                    Some: static held => IO.pure(held),
                    None: () => from palette in RhinoTheme.HostPalette
                                from view in IO.lift(palette.Find(RhinoTheme.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, RhinoTheme.ViewportBackground)))
                                select new StyleEnvironment(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)), view,
                                    s_grounds(!ColorModifier.IsDark(view)), choices, ModelAidSettings.MousePickboxRadius, text.Face, text.Culture)));
    }

    internal IO<Seq<(BoxShadow Key, DisplayImage Image)>> Rasters(Seq<WidgetStyle> styles)
        => from begun in IO.lift(() => _colors.Advance().Return(_rasters.Advance()))
           from shadows in Choices.Contains(DisplayChoice.LessTransparency)
               ? IO.pure(Seq<BoxShadow>()) : IO.lift(styles.Traverse(Shadowed).As().Map(static found => found.Somes().Distinct().Strict()))
           from drawn in shadows.IsEmpty ? IO.pure(Seq<(BoxShadow Key, DisplayImage Image)>()) : IO.lift(() => {
               double scale = NSScreen.Screens.Select(static screen => (double)screen.BackingScaleFactor).DefaultIfEmpty(1d).Max();
               return shadows.Map(shadow => (Key: shadow, Image: (DisplayImage)_rasters.At((shadow, scale), static key => Blurred(key.Shadow, key.Scale)))).Strict();
           })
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
}
