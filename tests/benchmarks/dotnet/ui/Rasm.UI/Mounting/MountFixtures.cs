using System.Globalization;
using Rasm.Benchmarking;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Hosting;
using Rasm.UI.Interfaces;
using Rasm.UI.Layout;
using Rasm.UI.Mounting;
using Rasm.UI.Parts;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Benchmarks.Mounting;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MountFixtures {

    // --- [HOSTS]

    private const string Font = "assets/fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf";

    private static readonly TextLayout s_line = new() { MaxLines = 1 };

    private static SKTypeface Typeface { get; } = LoadTypeface();
    internal static Shaping Shaping { get; } = new([Typeface]);
    internal static Key Pane { get; } = new Key.Named("pane");
    internal static SKImageInfo Format { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());
    internal static CultureInfo Persian { get; } = CultureInfo.GetCultureInfo("fa-IR");
    internal static CultureInfo English { get; } = CultureInfo.GetCultureInfo("en-US");
    internal static StyleSheet Spacious { get; } =
        new(HashMap((StyleRole.ListRow, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(8f)), (StyleLength.Inset, new Metric.Points(6f))] })));

    internal static CultureInfo Culture(TextCorpus script)
        => script switch {
            TextCorpus.Latin => English,
            TextCorpus.PersoArabic or TextCorpus.MixedBidi => Persian,
        };

    internal static HostAppearance Appearance(CultureInfo culture)
        => new(
            new Palette(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")),
            new TextFace { Family = Typeface.FamilyName },
            13f,
            22f,
            Rounding.Standard.Share,
            NodaTime.Duration.FromMilliseconds(50),
            new QuantityFormat(culture),
            Shaping);

    internal static SolvedTheme Solved(HostAppearance host) => Theme.Of(host).Solved(host).ThrowIfFail();

    internal static Stage Staged(int rows) => new(SKRect.Create(1_024f, rows * 24f), 1f);

    internal static PaneContent Content(View view) => new(Pane, new Place.Panel(), Tier.Panel, view) { Width = Sizing.Fill };

    internal static (Mount Next, Output Output) Mounted(Stage stage, SolvedTheme theme, View view)
        => Mount.Over(stage, theme, Shaping).Show([Content(view)], NodaTime.Duration.Zero).ThrowIfFail();

    internal static (Mount Next, Output Output) Mounted(int rows, TextCorpus script) => Mounted(Staged(rows), Solved(Appearance(Culture(script))), List(rows, script));

    private static SKTypeface LoadTypeface() {
        string path = FindFont(new DirectoryInfo(AppContext.BaseDirectory)) ?? FindFont(new DirectoryInfo(Environment.CurrentDirectory))
            ?? throw new FileNotFoundException("Running the UI benchmark requires the font from the assets repository.", Font);
        using FileStream font = File.OpenRead(path);
        return SKTypeface.FromStream(font) ?? throw new InvalidDataException($"Benchmark font '{path}' is unreadable.");
    }

    private static string? FindFont(DirectoryInfo? directory)
        => directory switch {
            null => null,
            _ when Path.Combine(directory.FullName, Font) is var path && File.Exists(path) => path,
            _ => FindFont(directory.Parent),
        };

    // --- [VIEWS]

    internal static View List(int rows, TextCorpus script, int changed = 0) {
        Seq<Key> keys = toSeq(Range(0, rows)).Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
        return new Part.Choose(keys, Some(new Bound<Selection>(new Key.Named("rows"), "Rows", Some<Selection>(new Selection.One(keys.Head)), static _ => unitIO))).Drawn(member =>
            new View.Flex(PhysicalAxis.Vertical, keys.Map((key, index) => member(new View.Flex(PhysicalAxis.Horizontal,
                new View.Text(ProceduralFixtures.CreateTextCorpus(32, script, (uint)index + (changed > 0 && index % (rows / changed) is 0 ? 10_001u : 1u))) {
                    Layout = s_line,
                    BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
                },
                new View.Text(string.Create(CultureInfo.InvariantCulture, $"{index * 17 % 100}%")) { Style = new Look(StyleRole.Caption), Layout = s_line }), key))));
    }

    internal static SKRect Row(Mount mount, uint index)
        => toSeq(mount.Spoken.Values).Bind(static tree => tree.Flattened).Find(node => node.Path.Last == Some<Key>(new Key.Ordinal(index)))
            .Map(static node => node.Frame).IfNone(static () => throw new InvalidOperationException("Missing accessible row."));

    internal static Composition Composed(Mount mount) => new(mount.Stage.Bounds.Size, mount.Panes.Map(static pane => (pane.Painting, pane.Frame, pane.Opacity)));

    // --- [ORACLES]

    internal static ulong Digest(string label, (Mount Next, Output Output) step)
        => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<SKRect>([
            .. toSeq(step.Next.Spoken.Values).Bind(static tree => tree.Flattened).Map(static node => node.Frame),
            .. toSeq(step.Output.Changes.OfType<PaneChange.Painted>()).Bind(static painted => painted.Damage),
        ]));

    internal static ulong Digest(string label, SKPixmap pixels) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(pixels.GetPixelSpan()));
}
