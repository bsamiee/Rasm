using System.Globalization;
using Rasm.Editing.Quantities;
using Rasm.Skia;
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
            new TextStyle { Family = SKTypeface.Default.FamilyName },
            _fonts) {
            Repeat = NodaTime.Duration.FromMilliseconds(50),
            Format = new QuantityFormat(CultureInfo.InvariantCulture),
        };
        _theme = new(() => Host.Solved().ThrowIfFail());
    }

    internal HostAppearance Host { get; }
    internal SolvedTheme Solved => _theme.Value;
    internal BuildContext Context => new(Solved, ViewPhase.Of([]), Tier.Panel, Host.Format, 400f);

    public void Dispose() => _fonts.Dispose();
}
