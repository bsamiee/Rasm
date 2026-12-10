using System.Globalization;
using System.Text;
using BenchmarkDotNet.Attributes;
using GraphShape;
using GraphShape.Algorithms.Layout;
using HarfBuzzSharp;
using ICU4N.Text;
using QuikGraph;
using Rasm.Benchmarks.Harness;
using Rasm.UI;
using Rasm.UI.Hosting;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using RBush;
using SkiaSharp;
using SkiaSharp.HarfBuzz;
using Svg.Skia;
using Topten.RichTextKit;
using Wacton.Unicolour;

namespace Rasm.Core.Benchmarks.UI;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed class WidgetBox(int id, Envelope envelope) : ISpatialData {
    private readonly Envelope _envelope = envelope;

    public int Id { get; } = id;

    public ref readonly Envelope Envelope => ref _envelope;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("UI")]
public class UIRenderingAndTextBenchmarks : IDisposable {

    // --- [FIXTURES]

    private static readonly string s_latinEasy = ProceduralFixtures.CreateTextCorpus(240, persoArabic: false, mixedBidi: false, seed: 101u);
    private static readonly string s_latinHard = ProceduralFixtures.CreateTextCorpus(5_000, persoArabic: false, mixedBidi: false, seed: 102u);
    private static readonly string s_bidiHard = ProceduralFixtures.CreateTextCorpus(5_000, persoArabic: false, mixedBidi: true, seed: 103u);
    private static readonly byte[] s_svgEasyBytes = Encoding.UTF8.GetBytes(ProceduralFixtures.CreateArchitecturalSvg(24, seed: 104u));
    private static readonly byte[] s_svgHardBytes = Encoding.UTF8.GetBytes(ProceduralFixtures.CreateArchitecturalSvg(500, seed: 105u));

    private static readonly Theme s_theme = Theme.Validated(
        new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
        new TextFace { Family = "Helvetica" },
        13f).ThrowIfFail();

    private static readonly Host s_host = new(new SKSize(1_024f, 768f), s_theme, Visibility.Active, StyleRole.Window, CultureInfo.InvariantCulture);
    private static readonly StyleSheet s_sheet = StyleSheet.Empty;
    private static readonly View.Flex s_viewEasy = BuildViewTree(40);
    private static readonly View.Flex s_viewHard = BuildViewTree(400);
    private static readonly ImmutableArray<WidgetBox> s_widgetsEasy = BuildWidgets(1_000, seed: 111u);
    private static readonly ImmutableArray<WidgetBox> s_widgetsHard = BuildWidgets(10_000, seed: 112u);
    private static readonly ImmutableArray<Envelope> s_hitQueries = BuildQueryEnvelopes(2_000, seed: 113u);
    private static readonly BidirectionalGraph<string, Edge<string>> s_graphEasy = BuildDag(100, seed: 121u);
    private static readonly BidirectionalGraph<string, Edge<string>> s_graphHard = BuildDag(800, seed: 122u);

    private readonly Shaping _shaping = new();
    private readonly SKTypeface _typeface = SKTypeface.Default;
    private readonly SKSurface _offscreen = SKSurface.Create(new SKImageInfo(1_024, 1_024, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb()));
    private readonly RBush<WidgetBox> _treeEasy = new();
    private readonly RBush<WidgetBox> _treeHard = new();
    private Face? _hbFace;
    private Font? _hbFont;

    [GlobalSetup]
    public void PrepareNativeResources() {
        using Blob blob = _typeface.OpenStream(out int index).ToHarfBuzzBlob();
        _hbFace = new Face(blob, index);
        _hbFont = new Font(_hbFace);
        _treeEasy.BulkLoad(s_widgetsEasy);
        _treeHard.BulkLoad(s_widgetsHard);

        int easyGlyphs = ShapeAndLayoutText(regime: 0);
        int hardGlyphs = ShapeAndLayoutText(regime: 1);
        int bidiGlyphs = ShapeAndLayoutText(regime: 2);
        DigestValidator.Require("UI.TextShaping.Sensitivity", hardGlyphs > easyGlyphs * 5 && bidiGlyphs > easyGlyphs * 5);

        ulong easySvg = RenderSvgOffscreen(hard: false);
        ulong hardSvg = RenderSvgOffscreen(hard: true);
        DigestValidator.RequireNonZeroDigest("UI.Svg.Easy", easySvg);
        DigestValidator.RequireNonZeroDigest("UI.Svg.Hard", hardSvg);

        ulong easyMount = MountAndCaptureScene(hard: false);
        ulong hardMount = MountAndCaptureScene(hard: true);
        DigestValidator.RequireNonZeroDigest("UI.MountCapture.Easy", easyMount);
        DigestValidator.RequireNonZeroDigest("UI.MountCapture.Hard", hardMount);

        int hitsEasy = SpatialHitTestQueries(hard: false);
        int hitsHard = SpatialHitTestQueries(hard: true);
        DigestValidator.Require("UI.RBush.Sensitivity", hitsHard > hitsEasy);

        double layoutEasy = SugiyamaNodeGraphLayout(hard: false);
        double layoutHard = SugiyamaNodeGraphLayout(hard: true);
        DigestValidator.Require("UI.GraphShape.Sensitivity", layoutHard > layoutEasy);
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _hbFont?.Dispose();
        _hbFace?.Dispose();
        _offscreen.Dispose();
        _shaping.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(0)]
    [Arguments(1)]
    [Arguments(2)]
    public int ShapeAndLayoutText(int regime) {
        string text = regime switch {
            0 => s_latinEasy,
            1 => s_latinHard,
            _ => s_bidiHard,
        };
        Font font = Optional(_hbFont).ToFin(Error.New("HarfBuzz font not initialized.")).ThrowIfFail();
        using HarfBuzzSharp.Buffer buffer = new();
        buffer.AddUtf16(text);
        buffer.GuessSegmentProperties();
        font.Shape(buffer);
        int shapedGlyphs = buffer.Length;

        BreakIterator breaks = BreakIterator.GetLineInstance(CultureInfo.InvariantCulture);
        breaks.SetText(text);
        int breakCount = 0;
        for (int pos = breaks.Next(); pos is not BreakIterator.Done; pos = breaks.Next())
            breakCount++;

        TextBlock block = new() { MaxWidth = 520f };
        block.AddText(text, new Style { FontFamily = _typeface.FamilyName, FontSize = 14f });
        return shapedGlyphs + breakCount + block.Lines.Count;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public ulong RenderSvgOffscreen(bool hard) {
        byte[] svgBytes = hard ? s_svgHardBytes : s_svgEasyBytes;
        using MemoryStream stream = new(svgBytes, writable: false);
        using SKSvg svg = new();
        _ = svg.Load(stream);
        SKCanvas canvas = _offscreen.Canvas;
        canvas.Clear(SKColors.White);
        if (svg.Picture is { } picture)
            canvas.DrawPicture(picture);
        using SKPixmap pixmap = _offscreen.PeekPixels();
        return DigestValidator.HashBytes(pixmap.GetPixelSpan()[..4_096]);
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public ulong MountAndCaptureScene(bool hard) {
        View root = hard ? s_viewHard : s_viewEasy;
        SKImageInfo format = new(1_024, 768, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());
        using SKImage image = Capture.Image(s_host, s_sheet, root, scale: 1f, _shaping, format).ThrowIfFail();
        using SKPixmap pixmap = image.PeekPixels();
        return DigestValidator.HashBytes(pixmap.GetPixelSpan()[..4_096]);
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public int SpatialHitTestQueries(bool hard) {
        RBush<WidgetBox> tree = hard ? _treeHard : _treeEasy;
        ReadOnlySpan<Envelope> queries = s_hitQueries.AsSpan();
        int hits = 0;
        for (int index = 0; index < queries.Length; index++)
            hits += tree.Search(queries[index]).Count;
        return hits;
    }

    [Benchmark]
    [Arguments(false)]
    [Arguments(true)]
    public double SugiyamaNodeGraphLayout(bool hard) {
        BidirectionalGraph<string, Edge<string>> graph = hard ? s_graphHard : s_graphEasy;
        SugiyamaLayoutAlgorithm<string, Edge<string>, BidirectionalGraph<string, Edge<string>>> layout = new(graph, new SugiyamaLayoutParameters { MinimizeEdgeLength = false }) { Rand = new Random(0) };
        layout.Compute();
        double checksum = 0d;
        foreach (Point point in layout.VerticesPositions.Values)
            checksum += double.Abs(point.X) + double.Abs(point.Y);
        return checksum;
    }

    // --- [GENERATORS]

    private static View.Flex BuildViewTree(int rowCount) {
        Seq<View> rows = toSeq(Range(0, rowCount)).Map(static index => (View)new View.Flex(PhysicalAxis.Horizontal, [
            new View.Text([string.Create(CultureInfo.InvariantCulture, $"Layer {index:D3}")]) { Role = StyleRole.Caption, MaxLines = 1 },
            new View.Text([string.Create(CultureInfo.InvariantCulture, $"{index * 17 % 100}%")]) { Role = StyleRole.Label, MaxLines = 1 },
        ]) { Key = new Key.Ordinal((uint)index), Role = StyleRole.Stack }).Strict();
        return new View.Flex(PhysicalAxis.Vertical, rows) { Role = StyleRole.Window };
    }

    private static ImmutableArray<WidgetBox> BuildWidgets(int count, uint seed) {
        ImmutableArray<WidgetBox>.Builder builder = ImmutableArray.CreateBuilder<WidgetBox>(count);
        DeterministicRng rng = new(seed);
        for (int index = 0; index < count; index++) {
            (double x, rng) = rng.NextRange(0d, 2_000d);
            (double y, rng) = rng.NextRange(0d, 2_000d);
            (double w, rng) = rng.NextRange(12d, 96d);
            (double h, rng) = rng.NextRange(12d, 48d);
            builder.Add(new WidgetBox(index, new Envelope(x, y, x + w, y + h)));
        }
        return builder.MoveToImmutable();
    }

    private static ImmutableArray<Envelope> BuildQueryEnvelopes(int count, uint seed) {
        ImmutableArray<Envelope>.Builder builder = ImmutableArray.CreateBuilder<Envelope>(count);
        DeterministicRng rng = new(seed);
        for (int index = 0; index < count; index++) {
            (double x, rng) = rng.NextRange(0d, 1_960d);
            (double y, rng) = rng.NextRange(0d, 1_960d);
            builder.Add(new Envelope(x, y, x + 40d, y + 40d));
        }
        return builder.MoveToImmutable();
    }

    private static BidirectionalGraph<string, Edge<string>> BuildDag(int nodeCount, uint seed) {
        BidirectionalGraph<string, Edge<string>> graph = new();
        string[] names = [.. toSeq(Range(0, nodeCount)).Map(static node => string.Create(CultureInfo.InvariantCulture, $"n{node}"))];
        for (int node = 0; node < nodeCount; node++)
            _ = graph.AddVertex(names[node]);
        DeterministicRng rng = new(seed);
        for (int node = 0; node < nodeCount - 1; node++) {
            int maxJump = int.Min(12, nodeCount - node - 1);
            (int jump1, rng) = rng.NextInt(1, maxJump + 1);
            _ = graph.AddEdge(new Edge<string>(names[node], names[node + jump1]));
            if (node + 2 < nodeCount && node % 2 is 0) {
                (int jump2, rng) = rng.NextInt(1, maxJump + 1);
                if (jump2 != jump1)
                    _ = graph.AddEdge(new Edge<string>(names[node], names[node + jump2]));
            }
        }
        return graph;
    }
}
