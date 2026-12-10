using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using BenchmarkDotNet.Attributes;
using GraphShape.Algorithms.Layout;
using HarfBuzzSharp;
using QuikGraph;
using Rasm.Benchmarks.Harness;
using Rasm.UI;
using Rasm.UI.Automation;
using Rasm.UI.Hosting;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using RBush;
using SkiaSharp;
using SkiaSharp.HarfBuzz;
using Svg.Skia;
using Wacton.Unicolour;

namespace Rasm.Core.Benchmarks.UI;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextRegime { LatinShort = 0, LatinLong = 1, MixedBidiLong = 2 }
public enum SvgRegime { Elements24 = 0, Elements500 = 1 }
public enum SceneRegime { Rows40 = 0, Rows400 = 1 }
public enum WidgetRegime { Widgets1000 = 0, Widgets10000 = 1 }
public enum GraphRegime { Nodes100 = 0, Nodes800 = 1 }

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

    private static readonly string s_latinEasy = ProceduralFixtures.CreateTextCorpus(240, TextCorpus.Latin, seed: 101u);
    private static readonly string s_latinHard = ProceduralFixtures.CreateTextCorpus(5_000, TextCorpus.Latin, seed: 102u);
    private static readonly string s_bidiHard = ProceduralFixtures.CreateTextCorpus(5_000, TextCorpus.MixedBidi, seed: 103u);
    private static readonly byte[] s_svgEasyBytes = Encoding.UTF8.GetBytes(ProceduralFixtures.CreateArchitecturalSvg(24, seed: 104u));
    private static readonly byte[] s_svgHardBytes = Encoding.UTF8.GetBytes(ProceduralFixtures.CreateArchitecturalSvg(500, seed: 105u));
    private static readonly Theme s_theme = Theme.Validated(
        new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
        new TextFace { Family = "Mansub" },
        13f).ThrowIfFail();
    private static readonly Host s_host = new(new SKSize(1_024f, 768f), s_theme, Visibility.Active, StyleRole.Window, CultureInfo.InvariantCulture);
    private static readonly Host s_textHost = s_host with { Size = new SKSize(520f, 4_096f) };
    private static readonly StyleSheet s_sheet = StyleSheet.Base.Combine(new(HashMap(
        (StyleRole.Window, new ViewStyle { Fills = Solid("#FFFFFF"), Metrics = HashMap((Metric.Inset, 6f), (Metric.Gap, 2f)) }),
        (StyleRole.ListRow, new ViewStyle {
            Fills = Solid("#F0F3F7"), Metrics = HashMap((Metric.Gap, 4f), (Metric.Inset, 2f)),
            States = HashMap((StyleState.Selected, new ViewStyle { Fills = Solid("#CEDFF4"), Metrics = HashMap((Metric.Inset, 3f)) })),
            Within = HashMap((StyleRole.Caption, new ViewStyle { Text = new ColorValue.Fixed(new Unicolour("#344561")) })),
        }),
        (StyleRole.Label, new ViewStyle { Text = new ColorValue.Fixed(new Unicolour("#182439")) }))));
    private static readonly StyleSheet s_restyle = s_sheet.Combine(new(HashMap(
        (StyleRole.ListRow, new ViewStyle { Metrics = HashMap((Metric.Gap, 9f), (Metric.Inset, 5f)) }),
        (StyleRole.Caption, new ViewStyle { Metrics = HashMap((Metric.FontSize, 1.15f)) }))));
    private static readonly View.Flex s_viewEasy = BuildViewTree(40);
    private static readonly View.Flex s_viewHard = BuildViewTree(400);
    private static readonly ImmutableArray<WidgetBox> s_widgetsEasy = BuildWidgets(1_000, seed: 111u);
    private static readonly ImmutableArray<WidgetBox> s_widgetsHard = BuildWidgets(10_000, seed: 112u);
    private static readonly ImmutableArray<Envelope> s_hitQueries = BuildQueryEnvelopes(2_000, seed: 113u);
    private static readonly BidirectionalGraph<string, Edge<string>> s_graphEasy = BuildDag(100, seed: 121u);
    private static readonly BidirectionalGraph<string, Edge<string>> s_graphHard = BuildDag(800, seed: 122u);

    private readonly SKColorSpace _space = SKColorSpace.CreateSrgb();
    private readonly RBush<WidgetBox> _treeEasy = new();
    private readonly RBush<WidgetBox> _treeHard = new();
    private Shaping? _shaping;
    private SKTypeface? _typeface;
    private SKSurface? _offscreen;
    private Mount? _mountEasy;
    private Mount? _mountHard;

    [GlobalSetup]
    public void PrepareNativeResources() {
        using Stream fontStream = typeof(UIRenderingAndTextBenchmarks).Assembly.GetManifestResourceStream("Rasm.Core.Benchmarks.Mansub-Regular.ttf")
            ?? throw new InvalidDataException("Embedded benchmark font missing.");
        _typeface = SKTypeface.FromStream(fontStream) ?? throw new InvalidDataException("Benchmark font unreadable.");
        _shaping = new([ProceduralFixtures.Required(_typeface)]);
        _offscreen = SKSurface.Create(new SKImageInfo(1_024, 1_024, SKColorType.Rgba8888, SKAlphaType.Premul, _space));
        _treeEasy.BulkLoad(s_widgetsEasy);
        _treeHard.BulkLoad(s_widgetsHard);
        _mountEasy = Mount.Create(s_host, s_sheet, s_viewEasy, ProceduralFixtures.Required(_shaping)).ThrowIfFail();
        _mountHard = Mount.Create(s_host, s_sheet, s_viewHard, ProceduralFixtures.Required(_shaping)).ThrowIfFail();

        VerifyGlyphCoverage();
        float easyText = ShapeAndLayoutText(TextRegime.LatinShort);
        float hardText = ShapeAndLayoutText(TextRegime.LatinLong);
        float bidiText = ShapeAndLayoutText(TextRegime.MixedBidiLong);
        DigestValidator.Require("UI.TextShaping.Sensitivity", easyText > 0f && hardText > easyText * 5f && bidiText > easyText * 5f);
        using SKPixmap easySvg = RenderSvg(SvgRegime.Elements24).PeekPixels();
        ulong easySvgDigest = ValidateRaster(easySvg, "UI.Svg.Easy");
        using SKPixmap hardSvg = RenderSvg(SvgRegime.Elements500).PeekPixels();
        ulong hardSvgDigest = ValidateRaster(hardSvg, "UI.Svg.Hard");
        DigestValidator.Require("UI.Svg.Distinct", easySvgDigest != hardSvgDigest);
        using SKImage easyMount = CaptureScene(SceneRegime.Rows40);
        using SKPixmap easyPixels = easyMount.PeekPixels();
        using SKImage hardMount = CaptureScene(SceneRegime.Rows400);
        using SKPixmap hardPixels = hardMount.PeekPixels();
        DigestValidator.Require("UI.MountCapture.Distinct", ValidateRaster(easyPixels, "UI.MountCapture.Easy") != ValidateRaster(hardPixels, "UI.MountCapture.Hard"));
        DigestValidator.Require("UI.Cascade.Resolved", ResolveStylesAfterRehost(SceneRegime.Rows40) != LayoutExtent(ProceduralFixtures.Required(_mountEasy).Tree));
        DigestValidator.Require("UI.RBush.Sensitivity", SpatialHitTestQueries(WidgetRegime.Widgets10000) > SpatialHitTestQueries(WidgetRegime.Widgets1000));
        DigestValidator.Require("UI.GraphShape.Sensitivity", SugiyamaNodeGraphLayout(GraphRegime.Nodes800) > SugiyamaNodeGraphLayout(GraphRegime.Nodes100));
    }

    [GlobalCleanup]
    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        if (!disposing)
            return;
        _offscreen?.Dispose();
        _shaping?.Dispose();
        _typeface?.Dispose();
        _space.Dispose();
    }

    // --- [BENCHMARKS]

    [Benchmark]
    [Arguments(TextRegime.LatinShort)]
    [Arguments(TextRegime.LatinLong)]
    [Arguments(TextRegime.MixedBidiLong)]
    public float ShapeAndLayoutText(TextRegime regime) {
        string text = regime switch {
            TextRegime.LatinShort => s_latinEasy,
            TextRegime.LatinLong => s_latinHard,
            TextRegime.MixedBidiLong => s_bidiHard,

        };
        View view = new View.Flex(PhysicalAxis.Vertical, [new View.Text([text]) { Width = new Rasm.UI.Layout.Sizing.Fixed(520f) }]);
        Mount mount = Mount.Create(s_textHost, s_sheet, view, ProceduralFixtures.Required(_shaping)).ThrowIfFail();
        return TextExtent(mount.Tree);
    }

    [Benchmark]
    [Arguments(SvgRegime.Elements24)]
    [Arguments(SvgRegime.Elements500)]
    public SKSurface RenderSvgOffscreen(SvgRegime regime) => RenderSvg(regime);

    [Benchmark]
    [Arguments(SceneRegime.Rows40)]
    [Arguments(SceneRegime.Rows400)]
    public int MountAndCaptureScene(SceneRegime regime) {
        using SKImage image = CaptureScene(regime);
        return image.Width * image.Height;
    }

    [Benchmark]
    [Arguments(SceneRegime.Rows40)]
    [Arguments(SceneRegime.Rows400)]
    public float ResolveStylesAfterRehost(SceneRegime regime) {
        Mount initial = ProceduralFixtures.Required(regime is SceneRegime.Rows400 ? _mountHard : _mountEasy);
        return LayoutExtent(initial.Rehost(s_host, s_restyle, Duration.Zero).Tree);
    }

    [Benchmark]
    [Arguments(WidgetRegime.Widgets1000)]
    [Arguments(WidgetRegime.Widgets10000)]
    public int SpatialHitTestQueries(WidgetRegime regime) {
        RBush<WidgetBox> tree = regime is WidgetRegime.Widgets10000 ? _treeHard : _treeEasy;
        return s_hitQueries.Sum(query => tree.Search(in query).Count);
    }

    [Benchmark]
    [Arguments(GraphRegime.Nodes100)]
    [Arguments(GraphRegime.Nodes800)]
    public double SugiyamaNodeGraphLayout(GraphRegime regime) {
        BidirectionalGraph<string, Edge<string>> graph = regime is GraphRegime.Nodes800 ? s_graphHard : s_graphEasy;
        (int seed, _) = new DeterministicLcg((uint)graph.VertexCount).NextInt(0, int.MaxValue);
        SugiyamaLayoutAlgorithm<string, Edge<string>, BidirectionalGraph<string, Edge<string>>> layout = new(graph, new SugiyamaLayoutParameters { MinimizeEdgeLength = false }) { Rand = new Random(seed) };
        layout.Compute();
        return layout.VerticesPositions.Values.Sum(static point => double.Abs(point.X) + double.Abs(point.Y));
    }

    // --- [RENDERING]

    private SKSurface RenderSvg(SvgRegime regime) {
        using MemoryStream stream = new(regime is SvgRegime.Elements500 ? s_svgHardBytes : s_svgEasyBytes, writable: false);
        using SKSvg svg = new();
        _ = svg.Load(stream);
        SKCanvas canvas = ProceduralFixtures.Required(_offscreen).Canvas;
        canvas.Clear(SKColors.White);
        canvas.DrawPicture(svg.Picture ?? throw new InvalidDataException("SVG picture not decoded."));
        canvas.Flush();
        return ProceduralFixtures.Required(_offscreen);
    }

    private SKImage CaptureScene(SceneRegime regime) =>
        Capture.Image(s_host, s_sheet, regime is SceneRegime.Rows400 ? s_viewHard : s_viewEasy, scale: 1f, ProceduralFixtures.Required(_shaping), new SKImageInfo(1_024, 768, SKColorType.Rgba8888, SKAlphaType.Premul, _space)).ThrowIfFail();

    private static ulong ValidateRaster(SKPixmap pixmap, string label) {
        ReadOnlySpan<byte> bytes = pixmap.GetPixelSpan();
        ReadOnlySpan<uint> pixels = MemoryMarshal.Cast<byte, uint>(bytes);
        DigestValidator.Require(label + ".NonUniform", pixels.Length > 0 && pixels.ContainsAnyExcept(pixels[0]));
        return DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<byte>(bytes));
    }

    private void VerifyGlyphCoverage() {
        using Blob blob = ProceduralFixtures.Required(_typeface).OpenStream(out int index).ToHarfBuzzBlob();
        using Face face = new(blob, index);
        using Font font = new(face);
        foreach (string word in (s_latinHard + " " + s_bidiHard).Split(' ', StringSplitOptions.RemoveEmptyEntries).Distinct(StringComparer.Ordinal)) {
            using HarfBuzzSharp.Buffer buffer = new();
            buffer.AddUtf16(word);
            buffer.GuessSegmentProperties();
            font.Shape(buffer);
            DigestValidator.Require("UI.EmbeddedFont.Notdef", buffer.GlyphInfos.All(static glyph => glyph.Codepoint is not 0));
        }
    }

    private static float TextExtent(Seq<AutomationElement> tree) =>
        tree.Fold(0f, static (sum, node) => sum + node.Frame.Height + TextExtent(node.Children));

    private static float LayoutExtent(Seq<AutomationElement> tree) =>
        tree.Fold(0f, static (sum, node) => sum + node.Frame.Left + node.Frame.Top + node.Frame.Width + node.Frame.Height + LayoutExtent(node.Children));

    // --- [GENERATORS]

    private static Seq<Material> Solid(string color) => [new Material.Solid(new ColorValue.Fixed(new Unicolour(color)))];

    private static View.Flex BuildViewTree(int rowCount) {
        Seq<View> rows = toSeq(Range(0, rowCount)).Map(index => (View)new View.Flex(PhysicalAxis.Horizontal, [
            new View.Text([string.Create(CultureInfo.InvariantCulture, $"Layer {index + 1:D3}/{rowCount}")]) { Role = StyleRole.Caption, MaxLines = 1 },
            new View.Text([string.Create(CultureInfo.InvariantCulture, $"{index * 17 % 100}%")]) { Role = StyleRole.Label, MaxLines = 1 },
        ]) { Key = new Key.Ordinal((uint)index), Role = StyleRole.ListRow, States = index % 5 is 0 ? [StyleState.Selected] : [] }).Strict();
        return new View.Flex(PhysicalAxis.Vertical, rows) { Role = StyleRole.Window };
    }

    private static ImmutableArray<WidgetBox> BuildWidgets(int count, uint seed) =>
        new DeterministicLcg(seed).Generate(count, static (rng, index) => {
            (double x, rng) = rng.NextRange(0d, 2_000d);
            (double y, rng) = rng.NextRange(0d, 2_000d);
            (double w, rng) = rng.NextRange(12d, 96d);
            (double h, rng) = rng.NextRange(12d, 48d);
            return (new WidgetBox(index, new Envelope(x, y, x + w, y + h)), rng);
        }).Items;

    private static ImmutableArray<Envelope> BuildQueryEnvelopes(int count, uint seed) =>
        new DeterministicLcg(seed).Generate(count, static (rng, _) => {
            (double x, rng) = rng.NextRange(0d, 1_960d);
            (double y, rng) = rng.NextRange(0d, 1_960d);
            return (new Envelope(x, y, x + 40d, y + 40d), rng);
        }).Items;

    private static BidirectionalGraph<string, Edge<string>> BuildDag(int nodeCount, uint seed) {
        BidirectionalGraph<string, Edge<string>> graph = new();
        string[] names = [.. Range(0, nodeCount).Select(static node => string.Create(CultureInfo.InvariantCulture, $"n{node}"))];
        graph.AddVertexRange(names);
        ImmutableArray<Seq<Edge<string>>> edges = new DeterministicLcg(seed).Generate(nodeCount - 1, (rng, node) => {
            int maxJump = int.Min(12, nodeCount - node - 1);
            (int jump1, rng) = rng.NextInt(1, maxJump + 1);
            (int jump2, rng) = rng.NextInt(1, maxJump + 1);
            Seq<Edge<string>> outgoing = [new(names[node], names[node + jump1])];
            return (node + 2 < nodeCount && node % 2 is 0 && jump2 != jump1 ? outgoing.Add(new(names[node], names[node + jump2])) : outgoing, rng);
        }).Items;
        graph.AddEdgeRange(edges.SelectMany(static group => group));
        return graph;
    }
}
