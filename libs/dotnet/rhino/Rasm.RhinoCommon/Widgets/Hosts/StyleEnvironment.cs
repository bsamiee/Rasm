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
using Rasm.UI.Hosting;
using Rhino.ApplicationSettings;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

[SupportedOSPlatform("macos")]
internal sealed class StyleEnvironment(Func<ThemeKey, Fin<Unicolour>> palette, Unicolour view, Unicolour alternate, LanguageExt.HashSet<DisplayChoice> choices, double pickboxRadius, string face, CultureInfo culture) {
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rhino_color>> _colors = [];
    private Dictionary<(ColorBinding Binding, Unicolour On, double Floor, bool Opaque), Fin<rhino_color>> _earlier = [];

    public LanguageExt.HashSet<DisplayChoice> Choices { get; } = choices;
    public double PickboxRadius { get; } = pickboxRadius;
    public string Face { get; } = face;
    public CultureInfo Culture { get; } = culture;
    public bool Dark { get; } = ColorModifier.IsDark(view);
    public bool Solid => Choices.Contains(DisplayChoice.LessTransparency) || Choices.Contains(DisplayChoice.MoreContrast);
    public HashMap<(double Blur, double Alpha, Option<uint> Color, Corners Corners), rhino_handle> Shadows { get; private set; }

    public (Unicolour Shown, Unicolour Alternate) Grounds => (view, alternate);

    public double Floor(double raised) => Choices.Contains(DisplayChoice.MoreContrast) ? raised : 0d;

    public StyleEnvironment Renewed(HashMap<(double Blur, double Alpha, Option<uint> Color, Corners Corners), rhino_handle> shadows) {
        (_colors, _earlier, Shadows) = (_earlier, _colors, shadows);
        _colors.Clear();
        return this;
    }

    public Fin<rhino_color> Color(ColorBinding binding, Unicolour ground, double floor, bool opaque)
        => _colors.TryGetValue((binding, ground, floor, opaque), out Fin<rhino_color>? held) ? held
        : _colors[(binding, ground, floor, opaque)] = _earlier.TryGetValue((binding, ground, floor, opaque), out Fin<rhino_color>? earlier) ? earlier
        : from color in RhinoTheme.Resolved(binding, palette, ground, floor)
          let shown = opaque ? ground.Mix(new Unicolour(ColourSpace.Rgb, color.Rgb.R, color.Rgb.G, color.Rgb.B), ColourSpace.Rgb, color.Alpha.A) : color
          select Native.Argb(RhinoTheme.ToColor(shown));

    // --- [READING]

    private static readonly Func<bool, Unicolour> s_grounds =
        memoUnsafe<bool, Unicolour>(static dark => RhinoTheme.ToUnicolour(AppearanceSettings.GetDefaultState(dark).ViewportBackgroundColor));

    private static readonly System.Collections.Concurrent.ConcurrentDictionary<(double Blur, double Alpha, Option<uint> Color, Corners Corners, double Scale), Lazy<DisplayImage.Pixels>> s_shadows = [];

    internal static IO<StyleEnvironment> Of(Option<Rasm.UI.Styling.SolvedTheme> theme, Option<StyleEnvironment> prior)
        => prior.Filter(held => held.Choices == Chosen(theme) && held.Culture.Equals(Cultured(theme))).Match(Some: static held => IO.pure(held), None: () => Read(theme));

    private static IO<StyleEnvironment> Read(Option<Rasm.UI.Styling.SolvedTheme> theme)
        => RhinoTheme.HostPalette.Bind(palette => IO.lift(() => palette.Find(RhinoTheme.ViewportBackground).ToFin(Fault.Of(RhinoReason.Missing, RhinoTheme.ViewportBackground)).Map(view => new StyleEnvironment(
            key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)),
            view,
            s_grounds(!ColorModifier.IsDark(view)),
            Chosen(theme),
            ModelAidSettings.MousePickboxRadius,
            AppearanceSettings.DefaultFontFaceName,
            Cultured(theme)))));

    private static LanguageExt.HashSet<DisplayChoice> Chosen(Option<Rasm.UI.Styling.SolvedTheme> theme) => theme.Map(static held => held.Host.Choices).IfNone(HashSet<DisplayChoice>());

    private static CultureInfo Cultured(Option<Rasm.UI.Styling.SolvedTheme> theme)
        => theme.Map(static held => held.Host.Format.Culture).IfNone(static () => CultureInfo.GetCultureInfo(AppearanceSettings.LanguageIdentifier));

    internal static IO<Seq<((double Blur, double Alpha, Option<uint> Color, Corners Corners) Key, DisplayImage Image)>> Rasters(Seq<WidgetStyle> styles, StyleEnvironment environment)
        => toSeq(styles.AsEnumerable().SelectMany(static style => style.Shadow.Map(cast => (cast.Blur, cast.Alpha, Color: environment.ShadowColor(cast), Corners: style.Corners.IfNone(default(Corners)))).AsEnumerable()).Distinct().ToArray()) switch {
            { IsEmpty: true } => IO.pure(Seq<((double, double, Option<uint>, Corners), DisplayImage)>()),
            _ when environment.Choices.Contains(DisplayChoice.LessTransparency) => IO.pure(Seq<((double, double, Option<uint>, Corners), DisplayImage)>()),
            var cast => from scale in IO.lift(static () => (double)NSScreen.Screens.Max(static screen => screen.BackingScaleFactor))
                        select cast.Map(key => (key, (DisplayImage)s_shadows.GetOrAdd((key.Blur, key.Alpha, key.Color, key.Corners, scale), static held => new Lazy<DisplayImage.Pixels>(() => Blurred(held.Blur, held.Alpha, held.Color, held.Corners, held.Scale))).Value)),
        };

    internal Option<uint> ShadowColor(WidgetShadow cast)
        => cast.Color.Map(binding => Color(binding, view, 0d, opaque: false).ThrowIfFail().argb);

    private static DisplayImage.Pixels Blurred(double blur, double alpha, Option<uint> color, Corners corners, double scale) {
        double corner = double.Max(double.Max(corners.TopLeft, corners.TopRight), double.Max(corners.BottomRight, corners.BottomLeft));
        int slice = (int)double.Ceiling((blur + corner) * scale);
        int side = 2 * slice + 1;
        NFloat round = (NFloat)(corner * scale);
        double edge = slice - round;
        double reach = side + 6d * blur * scale;
        double away = 2d * side + reach;
        byte[] pixels = new byte[side * side * 4];
        using CGColorSpace? space = CGColorSpace.CreateSrgb();
        using CGBitmapContext context = new(pixels, side, side, 8, side * 4, space, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little);
        using NSColor shadow = color.Match(
            Some: argb => NSColor.FromSrgb(((argb >> 16) & 255u) / 255f, ((argb >> 8) & 255u) / 255f, (argb & 255u) / 255f, (NFloat)(alpha * (argb >> 24) / 255d)),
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
