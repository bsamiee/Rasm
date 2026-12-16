using NodaTime;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Rendering;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

[assembly: AssemblyFixture(typeof(RasterFixture))]

namespace Rasm.UI.Tests.Rendering;

public sealed class RasterFixture : IDisposable {
    private readonly SKColorSpace _srgb = SKColorSpace.CreateSrgb();
    private readonly Shaping _shaping = new();
    private readonly Lazy<SolvedTheme> _theme;

    public RasterFixture() {
        Host = ThemeTests.Appearance(_shaping);
        _theme = new(() => ThemeTests.Solved(Host));
    }

    internal HostAppearance Host { get; }
    internal SolvedTheme Theme => _theme.Value;
    internal SKImageInfo Format => new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, _srgb);

    internal Mount Over(Stage stage, SolvedTheme? theme = null)
        => Mount.Over(stage, theme ?? Theme, _shaping);

    internal Mount Stage(SKRect bounds, SolvedTheme? theme = null)
        => Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, theme);

    internal static PaneContent Panel(View view)
        => new(new Key.Named(nameof(Panel)), new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) };

    internal Composition Composed(View view, SKRect bounds, SolvedTheme? theme = null)
        => Composed(Stage(bounds, theme).Show([Panel(view)], Duration.Zero).ThrowIfFail().Next);

    internal static Composition Composed(Mount mount)
        => new(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));

    public void Dispose() {
        _shaping.Dispose();
        _srgb.Dispose();
    }
}
