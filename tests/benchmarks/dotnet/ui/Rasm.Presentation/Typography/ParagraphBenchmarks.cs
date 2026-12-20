using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Presentation.Benchmarks.Mounting;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;

namespace Rasm.Presentation.Benchmarks.Typography;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ParagraphMode {
    Wrap = 0,
    Elide = 1,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Typography))]
public class ParagraphBenchmarks : IDisposable {
    private const float ColumnWidth = 240f;

    private MountedPanel? _panel;
    private Paragraph? _paragraph;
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
            (Passage passage, _) = Typesetting.Composed(panel.Shaping, cascade, view, None, panel.SolvedTheme.Host.Format.Culture);
            _paragraph = new(passage);
            Typeset set = Flowed();
            bool fitted = set.Lines.ForAll(static line => line.Width is > 0f and <= ColumnWidth + 0.5f);
            bool shaped = Mode switch {
                ParagraphMode.Wrap => !set.Truncated
                    && set.Lines.Count > 1
                    && set.Lines.Last.Exists(line => line.End == _codePoints)
                    && set.Lines.Zip(set.Lines.Tail).ForAll(static pair => pair.Second.Y > pair.First.Y),
                ParagraphMode.Elide => set.Truncated
                    && set.Lines.Count is 1
                    && set.Lines[0].Runs.Sum(static held => held.Run.Carets.Length - 1) < _codePoints,
            };
            DigestValidator.Require(nameof(Flow), fitted && shaped);
            _expected = LayoutDigest(set);
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public object Flow() => Flowed();

    private Typeset Flowed() => DigestValidator.Required(_paragraph).At(ColumnWidth);

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Flow), _expected, LayoutDigest(Flowed()));
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }

    private static ulong LayoutDigest(Typeset set)
        => DigestValidator.HashSpan([
            set.Truncated ? 1 : 0,
            .. set.Lines.Bind(static line => Seq(
                line.End,
                BitConverter.SingleToInt32Bits(line.Y),
                BitConverter.SingleToInt32Bits(line.Width),
                BitConverter.SingleToInt32Bits(line.Metrics.Height),
                line.Runs.Count)
                + line.Runs.Bind(static held => Seq(
                    BitConverter.SingleToInt32Bits(held.X),
                    BitConverter.SingleToInt32Bits(held.Run.Width),
                    held.Run.Glyphs.Length))),
        ]);
}
