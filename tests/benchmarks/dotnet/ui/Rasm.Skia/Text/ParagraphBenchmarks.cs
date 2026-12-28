using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Skia.Benchmarks.Mounting;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;

namespace Rasm.Skia.Benchmarks.Text;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum ParagraphMode {
    Wrap = 0,
    Elide = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Typography))]
public class ParagraphBenchmarks : IDisposable {
    private const float ColumnWidth = 240f;

    private MountedPanel? _panel;
    private TextLayout? _layout;
    private float _width = ColumnWidth;
    private int _codePoints;
    private ulong _expected;

    [Params(24, 96, 384)]
    public int Words { get; init; }

    [ParamsAllValues]
    public TextScript Script { get; init; }

    [ParamsAllValues]
    public ParagraphMode Mode { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(Script, MountedPanel.Viewport);
            _panel = panel;
            string text = MountedPanel.Prose(Script, Words, DeterministicLcg.DefaultSeed);
            _codePoints = text.EnumerateRunes().Count();
            View.Text view = new(text) {
                MaxLines = Mode switch {
                    ParagraphMode.Wrap => None,
                    ParagraphMode.Elide => Some(1),
                },
            };
            Cascade cascade = Cascade.Root(panel.SolvedTheme, panel.SolvedTheme.Over(Tier.Panel, None), Tier.Panel).Entered(view);
            (_layout, _) = Typesetting.Composed(panel.Fonts, cascade, view, None, panel.SolvedTheme.Host.Format.Culture);
            TextLayout set = Flowed(ColumnWidth);
            bool fitted = set.Lines.ForAll(static line => line.Width is > 0f and <= ColumnWidth + 0.5f);
            bool shaped = Mode switch {
                ParagraphMode.Wrap => !set.Truncated
                    && set.Lines.Count > 1
                    && set.Lines.Last.Exists(line => line.Range.End == _codePoints)
                    && set.Lines.Zip(set.Lines.Tail).ForAll(static pair => pair.Second.Top > pair.First.Top),
                ParagraphMode.Elide => set.Truncated
                    && set.Lines.Count is 1
                    && set.Boxes.Sum(static box => box.Range.End - box.Range.Start) < _codePoints,
            };
            DigestValidator.Require(nameof(Flow), fitted && shaped);
            _expected = LayoutDigest(set);
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public object Flow() => Flowed(_width = _width > ColumnWidth ? ColumnWidth : ColumnWidth + 1f);

    private TextLayout Flowed(float width) => DigestValidator.Required(_layout).At(width);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Flow), _expected, LayoutDigest(Flowed(ColumnWidth)));
        } finally {
            Dispose();
        }
    }

    private static ulong LayoutDigest(TextLayout set)
        => DigestValidator.HashSpan([
            set.Truncated ? 1 : 0,
            .. set.Lines.Bind(static line => Seq(
                line.Range.End,
                BitConverter.SingleToInt32Bits(line.Top),
                BitConverter.SingleToInt32Bits(line.Width),
                BitConverter.SingleToInt32Bits(line.Height))),
            .. set.Glyphs.Bind(static held => Seq(
                BitConverter.SingleToInt32Bits(held.Origin.X),
                BitConverter.SingleToInt32Bits(held.Run.Width),
                held.Run.Glyphs.Length)),
        ]);

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }
}
