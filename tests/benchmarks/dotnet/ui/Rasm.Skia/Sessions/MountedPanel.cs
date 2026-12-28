using System.Globalization;
using Rasm.Benchmarking;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Hosting;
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

internal sealed class MountedPanel : IDisposable {
    private const string Font = "assets/fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf";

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

    internal static Key Pane { get; } = new Key.Named(nameof(Queue));
    internal static SKSize Viewport { get; } = new(960f, 640f);
    internal static SKImageInfo RasterFormat { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    private MountedPanel(FontCollection fonts, SolvedTheme theme, Mount mount) => (Fonts, SolvedTheme, Mount) = (fonts, theme, mount);

    internal FontCollection Fonts { get; }
    internal SolvedTheme SolvedTheme { get; }
    internal Mount Mount { get; }

    internal static MountedPanel Open(TextScript script, SKSize size) {
        FontCollection fonts = new([s_typeface]);
        try {
            HostAppearance appearance = new(
                new ColorScheme(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
                new TextFace { Family = s_typeface.FamilyName }, 13f, 22f, Rounding.Standard.Share, NodaTime.Duration.FromMilliseconds(50),
                new QuantityFormat(CultureInfo.GetCultureInfo(script switch {
                    TextScript.Latin => "en-US",
                    TextScript.MixedBidi => "fa-IR",
                })), fonts);
            SKRect bounds = SKRect.Create(size);
            Stage stage = new(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) };
            SolvedTheme theme = Theme.Of(appearance).Solved(appearance).ThrowIfFail();
            return new(fonts, theme, Mount.Over(stage, theme, fonts));
        } catch {
            fonts.Dispose();
            throw;
        }
    }

    // --- [CONTENT]

    internal static string Prose(TextScript script, int words, uint seed)
        => string.Concat(new DeterministicLcg(seed).Generate(words, (rng, index) => {
            string[] vocabulary = script switch {
                TextScript.Latin => s_latinWords,
                TextScript.MixedBidi => index % 3 is 1 ? s_persoArabicWords : s_latinWords,
            };
            (int at, DeterministicLcg next) = rng.NextInt(0, vocabulary.Length);
            return ((index is 0 ? "" : index % 12 is 0 ? ". " : " ") + vocabulary[at], next);
        }).Items);

    internal static ImmutableArray<View> RenderQueue(int rows, TextScript script, uint revision = 0u)
        => [.. Enumerable.Range(0, rows).Select(index => new View.Flex(PhysicalAxis.Horizontal,
            new View.Text(Prose(script, words: 7, DeterministicLcg.DefaultSeed + (uint)index * 17u + revision)) {
                MaxLines = 1,
                BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            },
            new View.Text($"{((uint)index * 17u + revision) % 100u}%") {
                Style = StyleRole.Caption,
                MaxLines = 1,
            }))];

    internal static Seq<PaneContent> Queue(ImmutableArray<View> rows) {
        Seq<Key> keys = toSeq(Enumerable.Range(0, rows.Length)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
        Bound<Selection> selection = new(new Key.Named(nameof(Selection)), nameof(Selection), Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO);
        View list = new Interaction.Choose(keys, Some(selection)).Drawn(member =>
            new View.Flex(PhysicalAxis.Vertical, toSeq(rows).Zip(keys).Map(pair => member(pair.First, pair.Second)).Strict()));
        return [new PaneContent(Pane, new Place.Panel(), Tier.Panel, new View.Scroll(PhysicalAxis.Vertical, list)) { Width = Sizing.Fill }];
    }

    // --- [OBSERVATION]

    internal static AccessibilityNode Row(Mount mount, uint index)
        => mount.Accessibility.Find(Pane).Bind(tree => tree.Flattened.Find(node => node.Path.Last == Some<Key>(new Key.Ordinal(index))))
            .IfNone(static () => throw new InvalidDataException("The queue row has no accessible node."));

    internal static ulong LayoutDigest((Mount Next, Dispatch Dispatch) step)
        => DigestValidator.HashSpan([
            .. toSeq(step.Next.Accessibility.Values).Bind(static tree => tree.Flattened).Map(static node => node.Frame),
            .. toSeq(step.Dispatch.Damaged.Values).Bind(static damage => damage.Areas),
        ]);

    // --- [CLEANUP]

    public void Dispose() => Fonts.Dispose();
}
