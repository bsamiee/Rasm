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
public class CollectionViewBenchmarks : MountedPanel {
    private const uint Shelf = 50u;

    private Mount? _start;
    private Seq<Key> _materials;
    private ImmutableArray<string> _names = [];

    [Params(200, 2_000)]
    public int Materials { get; init; }

    [ParamsAllValues]
    public CollectionViewRegime Regime { get; init; }

    private protected override TextScript Language => TextScript.Latin;

    private protected override Action Begin(Mount mount) {
        _materials = Ordinals(Materials);
        _names = [.. Enumerable.Range(0, Materials).Select(index => Prose(words: 2, index))];
        _start = mount.Show(Library(), NodaTime.Duration.Zero).ThrowIfFail().Next;
        return Observe(nameof(Redrawn), Shown, static (next, _) => next.Accessibility[Pane].Flattened.Count is > 8 and < 400);
    }

    [Benchmark]
    public int Redrawn() => Shown().Next.Panes.Count;

    private (Mount Next, Dispatch Dispatch) Shown() => DigestValidator.Required(_start).Show(Library(), NodaTime.Duration.Zero).ThrowIfFail();

    // --- [CONTENT]

    private Seq<PaneContent> Library() {
        CollectionView<Key> gallery = new(new Bound<Seq<Key>>(new Key.Named("materials"), "Materials", Some(_materials), static _ => unitIO), Faced, identity) {
            Arrangement = new Arrangement.Gallery { Tile = new Sizing.Fixed(new StyleLength(96f)), FillOdd = false },
            Indexed = Some<Func<Key, IndexEntry>>(static key => new IndexEntry([key.Identifier]) { Section = $"Shelf {IndexOf(key) / Shelf}" }),
            Matched = Regime switch {
                CollectionViewRegime.Hovered => None,
                CollectionViewRegime.Ranked => Some<Func<Key, Option<SearchMatch>>>(static key => new SearchMatch(Fraction.Clamped(IndexOf(key) % 97u / 97f)) { Facts = [new SearchFact("moss")] }),
            },
        };
        return [new PaneContent(Pane, new Place.Panel(), Tier.Panel, gallery) { Width = Sizing.Fill, Height = Sizing.Fill }];
    }

    private Item<Key> Faced(Key key)
        => new(_names[(int)IndexOf(key)]) {
            Note = string.Create(CultureInfo.InvariantCulture, $"{IndexOf(key) + 1u} of {Materials}"),
            Actions = [Row.Run<Key>("Apply", static _ => unitIO), Row.Run<Key>("Compare", static _ => unitIO), Row.Run<Key>("Select Its Uses", static _ => unitIO)],
        };

    private static uint IndexOf(Key key) => ((Key.Ordinal)key).Index;
}
