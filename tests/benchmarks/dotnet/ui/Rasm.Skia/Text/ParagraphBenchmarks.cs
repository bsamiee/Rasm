using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Sessions;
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
public class ParagraphBenchmarks : MountedPanel {
    private const float ColumnWidth = 240f;
    private const float ExpandedWidth = ColumnWidth + 1f;

    private TextLayout? _layout;
    private float _width = ColumnWidth;

    [Params(24, 96, 384)]
    public int Words { get; init; }

    [ParamsAllValues]
    public TextScript Script { get; init; }

    [ParamsAllValues]
    public ParagraphMode Mode { get; init; }

    private protected override TextScript Language => Script;

    private protected override Action Begin(Mount mount) {
        SolvedTheme theme = mount.Theme;
        string text = Prose(Words, seed: 0);
        View.Text view = new(text) {
            MaxLines = Mode switch {
                ParagraphMode.Wrap => None,
                ParagraphMode.Elide => Some(1),
            },
        };
        Cascade cascade = Cascade.Root(theme, theme.Over(Tier.Panel, None), Tier.Panel).Entered(view);
        (_layout, _) = Typesetting.Composed(theme.Host.Fonts, cascade, view, None, theme.Host.Format.Culture);
        (ulong, ulong) expected = (Digest(ExpandedWidth), Digest(ColumnWidth));
        return () => DigestValidator.RequireEqual(nameof(Flow), expected, (Digest(ExpandedWidth), Digest(ColumnWidth)));

        ulong Digest(float width) {
            TextLayout set = Flowed(width);
            DigestValidator.RequireEqual(nameof(Flow), width, set.Width);
            DigestValidator.RequireEqual(nameof(Flow), text, set.Text);
            bool fitted = set.Lines.ForAll(line => line.Width > 0f && line.Width <= width + 0.5f);
            bool shaped = Mode switch {
                ParagraphMode.Wrap => !set.Truncated
                    && set.Lines.Count > 1
                    && set.Lines.Head.Exists(static line => line.Range.Start is 0)
                    && set.Lines.Last.Exists(line => line.Range.End == text.Length)
                    && set.Lines.Zip(set.Lines.Tail).ForAll(static pair => pair.Second.Top > pair.First.Top && pair.First.Range.End == pair.Second.Range.Start)
                    && !set.Glyphs.IsEmpty && set.Glyphs.ForAll(static held => held.Run.Source.IsSome),
                ParagraphMode.Elide => set.Truncated
                    && set.Lines.Count is 1
                    && set.Glyphs.Exists(static held => held.Run.Source.IsNone)
                    && !set.Boxes.IsEmpty
                    && set.Boxes.Sum(static box => box.Range.End - box.Range.Start) < text.Length,
            };
            DigestValidator.Require(nameof(Flow), fitted && shaped);
            return DigestValidator.HashSpan([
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
        }
    }

    [Benchmark]
    public object Flow() => Flowed(_width = _width > ColumnWidth ? ColumnWidth : ExpandedWidth);

    private TextLayout Flowed(float width) => DigestValidator.Required(_layout).At(width);
}
