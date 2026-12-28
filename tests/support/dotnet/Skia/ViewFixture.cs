using System.Globalization;
using Rasm.Editing.Quantities;
using Rasm.Skia;
using Rasm.Skia.Hosting;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Testing;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class ViewFixture : IDisposable {
    private readonly FontCollection _fonts = new();
    private readonly Lazy<SolvedTheme> _theme;

    public ViewFixture() {
        Host = new HostAppearance(
            new ColorScheme(Css.White, new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = SKTypeface.Default.FamilyName },
            13f,
            22f,
            Rounding.Standard.Share,
            NodaTime.Duration.FromMilliseconds(50),
            new QuantityFormat(CultureInfo.InvariantCulture),
            _fonts);
        _theme = new(() => Theme.Of(Host).Solved(Host).ThrowIfFail());
    }

    internal HostAppearance Host { get; }
    internal SolvedTheme Solved => _theme.Value;
    internal BuildContext Context => new(Solved, Phase.Of([]), Tier.Panel, Host.Format, 400f);

    public void Dispose() => _fonts.Dispose();
}
