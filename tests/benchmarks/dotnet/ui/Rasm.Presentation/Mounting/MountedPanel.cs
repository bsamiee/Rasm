using System.Globalization;
using Rasm.Benchmarking;
using Rasm.Presentation.Accessibility;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Properties;
using Rasm.Presentation.Editing.Quantities;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Hosting;
using Rasm.Presentation.Interfaces;
using Rasm.Presentation.Layout;
using Rasm.Presentation.Mounting;
using Rasm.Presentation.Parts;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Presentation.Benchmarks.Mounting;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextScript {
    Latin = 0,
    MixedBidi = 1,
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class MountedPanel : IDisposable {

    // --- [STATE]

    private const string Font = "assets/fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf";

    private static readonly string[] s_latinWords = [
        "architecture", "elevation", "cantilever", "colonnade", "truss", "masonry", "pavilion", "fenestration",
        "section", "cladding", "daylight", "acoustic", "timber", "vault", "plan", "isometric",
    ];

    private static readonly string[] s_persoArabicWords = [
        "معماری", "قوس", "طاق\u200Cبندی", "رواق", "گنبد", "مقرنس", "کاشی\u200Cکاری", "نورگیر",
        "ایوان", "حیاط", "ستون", "پلان", "برش", "نما", "طراحی", "هندسه",
    ];

    private static readonly SKTypeface s_typeface = SKTypeface.FromFile(FontPath(new DirectoryInfo(AppContext.BaseDirectory))
        ?? FontPath(new DirectoryInfo(Environment.CurrentDirectory))
        ?? throw new FileNotFoundException("The benchmark needs the Mansub font from the assets checkout.", Font))
        ?? throw new InvalidDataException("The Mansub benchmark font is unreadable.");

    internal static Key Pane { get; } = new Key.Named(nameof(Queue));
    internal static SKSize Viewport { get; } = new(960f, 640f);
    internal static SKImageInfo RasterFormat { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());

    // --- [LIFETIME]

    private MountedPanel(Shaping shaping, SolvedTheme theme, Mount mount) => (Shaping, SolvedTheme, Mount) = (shaping, theme, mount);

    internal Shaping Shaping { get; }
    internal SolvedTheme SolvedTheme { get; }
    internal Mount Mount { get; }

    internal static MountedPanel Open(TextScript script, SKSize size) {
        Shaping shaping = new([s_typeface]);
        try {
            HostAppearance appearance = new(
                new Palette(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
                new TextFace { Family = s_typeface.FamilyName }, 13f, 22f, Rounding.Standard.Share, NodaTime.Duration.FromMilliseconds(50),
                new QuantityFormat(CultureInfo.GetCultureInfo(script switch {
                    TextScript.Latin => "en-US",
                    TextScript.MixedBidi => "fa-IR",
                })), shaping);
            SKRect bounds = SKRect.Create(size);
            Stage stage = new(bounds, 1f) { Panel = Some((UnitPoint.Start, bounds)) };
            SolvedTheme theme = Theme.Of(appearance).Solved(appearance).ThrowIfFail();
            return new(shaping, theme, Mount.Over(stage, theme, shaping));
        } catch {
            shaping.Dispose();
            throw;
        }
    }

    public void Dispose() => Shaping.Dispose();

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
                Style = new Look(StyleRole.Caption),
                MaxLines = 1,
            }))];

    internal static Seq<PaneContent> Queue(ImmutableArray<View> rows) {
        Seq<Key> keys = toSeq(Enumerable.Range(0, rows.Length)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
        Bound<Selection> selection = new(new Key.Named(nameof(Selection)), nameof(Selection), Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO);
        View list = new Part.Choose(keys, Some(selection)).Drawn(member =>
            new View.Flex(PhysicalAxis.Vertical, toSeq(rows).Zip(keys).Map(pair => member(pair.First, pair.Second)).Strict()));
        return [new PaneContent(Pane, new Place.Panel(), Tier.Panel, new View.Scroll(PhysicalAxis.Vertical, list)) { Width = Sizing.Fill }];
    }

    // --- [OBSERVATION]

    internal static AccessibilityNode Row(Mount mount, uint index)
        => mount.Spoken.Find(Pane).Bind(tree => tree.Flattened.Find(node => node.Path.Last == Some<Key>(new Key.Ordinal(index))))
            .IfNone(static () => throw new InvalidDataException("The queue row has no accessible node."));

    internal static ulong LayoutDigest((Mount Next, Dispatch Dispatch) step)
        => DigestValidator.HashSpan([
            .. toSeq(step.Next.Spoken.Values).Bind(static tree => tree.Flattened).Map(static node => node.Frame),
            .. toSeq(step.Dispatch.Changes.OfType<PaneChange.Painted>()).Bind(static paint => paint.Damage),
        ]);

    private static string? FontPath(DirectoryInfo? directory)
        => directory switch {
            null => null,
            _ when Path.Combine(directory.FullName, Font) is var path && File.Exists(path) => path,
            _ => FontPath(directory.Parent),
        };
}
