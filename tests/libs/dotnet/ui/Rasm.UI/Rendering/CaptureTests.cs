using System.Numerics;
using System.Text;
using System.Xml.Linq;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Media;
using Rasm.UI.Mounting;
using Rasm.UI.Plotting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Tests.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Xunit;

namespace Rasm.UI.Tests.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class CaptureTests {

    [Fact]
    public async Task ImagePdfSvgAndPictureDrawOneCompositionWithPlotSprites() {
        using Shaping shaping = new();
        SKRect bounds = SKRect.Create(120f, 80f);
        float[] sizes = [1f];
        Figure.Points points = new([new Vector2(0.5f, 0.5f)]) { Sizes = new Samples(sizes) };
        StyleSheet sheet = new(HashMap((StyleRole.Series, new ViewStyle { Strokes = Seq(new Stroke(new ColorValue.Ink(Ink.Strong))) })));
        View view = new View.Plotted(PlotPlane.Cartesian.Unit, new Pinned(PlotPlane.Cartesian.Unit.Center, new View.Mark(points) { Style = new(StyleRole.Series) })) {
            Style = Look.None with { Rules = sheet },
        };

        using SKColorSpace srgb = SKColorSpace.CreateSrgb();
        SKImageInfo format = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, srgb);

        Mount mounted = Mount.Over(new Stage(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) }, ThemeTests.Solved(ThemeTests.Appearance(shaping)), shaping)
            .Show([new PaneContent(new Key.Named("capture"), new Place.Panel(), Tier.Panel, view) { Entrance = Some<Entrance>(new Entrance.Cut()) }], NodaTime.Duration.Zero)
            .ThrowIfFail().Next;
        using SKImage raster = await Capture.Image(format).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal(120, raster.Width);
        Assert.Equal(80, raster.Height);
        using SKPixmap captured = raster.PeekPixels();
        Assert.NotEqual(captured.GetPixelColor(0, 0), captured.GetPixelColor(60, 40));

        await using MemoryStream pdfStream = new();
        await Capture.Pdf(pdfStream, SKDocumentPdfMetadata.Default).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.StartsWith("%PDF-", Encoding.ASCII.GetString(pdfStream.ToArray(), 0, 5), StringComparison.Ordinal);

        await using MemoryStream svgStream = new();
        await Capture.Svg(svgStream).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        svgStream.Position = 0;
        XElement svg = await XElement.LoadAsync(svgStream, LoadOptions.None, TestContext.Current.CancellationToken);
        Assert.Single(svg.Descendants(svg.GetDefaultNamespace() + "image"));

        using SKPicture picture = await Capture.Picture(format).Run(Composed(mounted), 1f).RunAsync(TestContext.Current.CancellationToken);
        Assert.False(picture.CullRect.IsEmpty);
    }

    private static Composition Composed(Mount mount) => new(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));
}
