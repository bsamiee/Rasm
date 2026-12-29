using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Benchmarks.Sessions;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;

namespace Rasm.Skia.Benchmarks.Controls.Collections;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum CollectionViewRegime {
    Hovered = 0,
    Ranked = 1,
}

// --- [BENCHMARKS] ----------------------------------------------------------------------

[BenchmarkCategory(nameof(Controls))]
public class CollectionViewBenchmarks : IDisposable {
    private const uint Shelf = 50u;

    private MountedPanel? _panel;
    private Mount? _start;
    private Seq<Key> _materials;
    private ImmutableArray<string> _names = [];
    private ulong _expected;

    [Params(200, 2_000)]
    public int Materials { get; init; }

    [ParamsAllValues]
    public CollectionViewRegime Regime { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            MountedPanel panel = MountedPanel.Open(TextScript.Latin, MountedPanel.Viewport);
            _panel = panel;
            _materials = toSeq(Enumerable.Range(0, Materials)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
            _names = [.. Enumerable.Range(0, Materials).Select(static index => MountedPanel.Prose(TextScript.Latin, words: 2, index))];
            Mount start = panel.Mount.Show(Library(), NodaTime.Duration.Zero).ThrowIfFail().Next;
            _start = start;
            (Mount next, Dispatch output) = Shown();
            DigestValidator.Require(nameof(Redrawn), next.Accessibility[MountedPanel.Pane].Flattened.Count is > 8 and < 400);
            _expected = MountedPanel.LayoutDigest((next, output));
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public int Redrawn() => Shown().Next.Panes.Count;

    private (Mount Next, Dispatch Dispatch) Shown() => DigestValidator.Required(_start).Show(Library(), NodaTime.Duration.Zero).ThrowIfFail();

    [GlobalCleanup]
    public void Verify() {
        try {
            DigestValidator.RequireEqual(nameof(Redrawn), _expected, MountedPanel.LayoutDigest(Shown()));
        } finally {
            Dispose();
        }
    }

    // --- [CONTENT]

    private Seq<PaneContent> Library() {
        CollectionView<Key> gallery = new(new Bound<Seq<Key>>(new Key.Named("materials"), "Materials", Some(_materials), static _ => unitIO), Faced, identity) {
            Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(96f)), FillOdd = false },
            Indexed = Some<Func<Key, IndexEntry>>(static key => new IndexEntry([key.Identifier]) { Section = string.Create(CultureInfo.InvariantCulture, $"Shelf {IndexOf(key) / Shelf}") }),
            Matched = Regime switch {
                CollectionViewRegime.Hovered => None,
                CollectionViewRegime.Ranked => Some<Func<Key, Option<SearchMatch>>>(static key => new SearchMatch(Fraction.Clamped(IndexOf(key) % 97u / 97f)) { Facts = [new SearchFact("moss")] }),
            },
        };
        return [new PaneContent(MountedPanel.Pane, new Place.Panel(), Tier.Panel, gallery) { Width = Sizing.Fill, Height = Sizing.Fill }];
    }

    private static uint IndexOf(Key key) => ((Key.Ordinal)key).Index;

    private Item<Key> Faced(Key key)
        => new(_names[(int)IndexOf(key)]) {
            Note = string.Create(CultureInfo.InvariantCulture, $"{IndexOf(key) + 1u} of {Materials}"),
            Actions = [Row.Run<Key>("Apply", static _ => unitIO), Row.Run<Key>("Compare", static _ => unitIO), Row.Run<Key>("Select Its Uses", static _ => unitIO)],
        };

    // --- [CLEANUP]

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using MountedPanel? panel = disposing ? Interlocked.Exchange(ref _panel, value: null) : null;
    }
}
