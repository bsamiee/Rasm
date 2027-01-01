using System.Globalization;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Panels;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Benchmarks.Sessions;

// --- [FIXTURES] ------------------------------------------------------------------------

public enum TextScript {
    Latin = 0,
    MixedBidi = 1,
}

public abstract class MountedPanel : IDisposable {
    private const string Font = "assets/fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf";
    private protected const uint TargetRow = 6u;

    private static readonly string[] s_latinWords = [
        "architecture", "elevation", "cantilever", "colonnade", "truss", "masonry", "pavilion", "fenestration",
        "section", "cladding", "daylight", "acoustic", "timber", "vault", "plan", "isometric",
    ];

    private static readonly string[] s_persoArabicWords = [
        "معماری", "قوس", "طاق\u200Cبندی", "رواق", "گنبد", "مقرنس", "کاشی\u200Cکاری", "نورگیر",
        "ایوان", "حیاط", "ستون", "پلان", "برش", "نما", "طراحی", "هندسه",
    ];

    private static readonly SKTypeface s_typeface = Optional(Environment.GetEnvironmentVariable("NX_WORKSPACE_ROOT"))
        .Bind(static root => Optional(SKTypeface.FromFile(Path.Combine(root, Font))))
        .IfNone(static () => throw new FileNotFoundException("The benchmark reads the Mansub font below the workspace root Nx states.", Font));

    private FontCatalog? _fonts;
    private Action? _verify;

    private protected static Key Pane { get; } = new Key.Named(nameof(Queue));
    private protected static SKSize Viewport { get; } = new(960f, 640f);
    private protected virtual TextScript Language => TextScript.MixedBidi;

    private protected abstract Action Begin(Mount mount);

    [GlobalSetup]
    public void Prepare() {
        _fonts = new([s_typeface]);
        try {
            HostAppearance appearance = new(
                new ColorScheme(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
                new TextStyle { Family = s_typeface.FamilyName }, _fonts) {
                Repeat = NodaTime.Duration.FromMilliseconds(50),
                Format = new QuantityFormat(CultureInfo.GetCultureInfo(Language switch {
                    TextScript.Latin => "en-US",
                    TextScript.MixedBidi => "fa-IR",
                })),
            };
            SKRect bounds = SKRect.Create(Viewport);
            Stage stage = new(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) };
            _verify = Begin(Mount.Over(stage, appearance.Solved().ThrowIfFail(), appearance.Fonts));
        } catch {
            Dispose();
            throw;
        }
    }

    // --- [CONTENT]

    private protected string Prose(int words, int seed) {
        TextScript script = Language;
        Random random = new(seed);
        return string.Concat(Enumerable.Range(0, words).Select(index => {
            string[] vocabulary = script switch {
                TextScript.Latin => s_latinWords,
                TextScript.MixedBidi => index % 3 is 1 ? s_persoArabicWords : s_latinWords,
            };
            return (index is 0 ? "" : index % 12 is 0 ? ". " : " ") + vocabulary[random.Next(vocabulary.Length)];
        }));
    }

    private protected static Seq<Key> Ordinals(int count) => toSeq(Enumerable.Range(0, count)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();

    private protected ImmutableArray<View> RenderQueue(int rows, int revision = 0)
        => [.. Enumerable.Range(0, rows).Select(index => index * 17 + revision).Select(seed => new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(Prose(words: 7, seed)) {
                MaxLines = 1,
                Width = Sizing.Fill,
            },
            new View.Text(string.Create(CultureInfo.InvariantCulture, $"{seed % 100}%")) {
                Style = StyleRole.Caption,
                MaxLines = 1,
            }))];

    private protected static Seq<PaneContent> Queue(ImmutableArray<View> rows) {
        Seq<Key> keys = Ordinals(rows.Length);
        Bound<Selection> selection = new(new Key.Named(nameof(Selection)), nameof(Selection), Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO);
        View list = new Interaction.Choose(keys, Some(selection)).Drawn(member =>
            new View.Flex(PhysicalAxis.Vertical, toSeq(rows).Zip(keys).Map(pair => member(pair.First, pair.Second)).Strict()));
        return [new PaneContent(Pane, new Place.Panel(), Tier.Panel, new View.Scroll(PhysicalAxis.Vertical, list)) { Width = Sizing.Fill }];
    }

    private protected (Mount Shown, SKRect Row) Target(Mount mount, int rows) {
        Mount shown = mount.Show(Queue(RenderQueue(rows)), NodaTime.Duration.Zero).ThrowIfFail().Next;
        return (shown, QueueRow(shown, TargetRow).Frame);
    }

    // --- [OBSERVATION]

    private protected static AccessibilityNode QueueRow(Mount mount, uint index)
        => mount.Accessibility.Find(Pane).Bind(tree => tree.Flattened.Find(node => node.Path.Last == Some<Key>(new Key.Ordinal(index))))
            .IfNone(static () => throw new InvalidDataException("The queue row has no accessible node."));

    private protected static bool Confined(Dispatch output) {
        Seq<SKRect> damage = toSeq(output.Damaged.Values).Bind(static damage => damage.Areas).Strict();
        return damage.Head.Map(first => damage.Tail.Fold(first, SKRect.Union)).Exists(static union => !union.IsEmpty && union.Height < Viewport.Height / 4f);
    }

    private protected static Action Observe(string operation, Func<(Mount Next, Dispatch Dispatch)> step, Func<Mount, Dispatch, bool> valid) {
        ulong expected = Digest();
        return () => DigestValidator.RequireEqual(operation, expected, Digest());

        ulong Digest() {
            (Mount next, Dispatch output) = step();
            DigestValidator.Require(operation, valid(next, output));
            return DigestValidator.HashSpan([
                .. toSeq(next.Accessibility.Values).Bind(static tree => tree.Flattened).Map(static node => node.Frame),
                .. toSeq(output.Damaged.Values).Bind(static damage => damage.Areas),
            ]);
        }
    }

    // --- [CLEANUP]

    [GlobalCleanup]
    public void Verify() {
        using MountedPanel panel = this;
        DigestValidator.Required(_verify)();
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        _verify = null;
        using FontCatalog? fonts = disposing ? Interlocked.Exchange(ref _fonts, value: null) : null;
    }
}
