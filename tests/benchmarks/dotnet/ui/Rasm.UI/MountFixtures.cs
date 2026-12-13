using System.Globalization;
using Rasm.Benchmarking;
using Rasm.UI.Controls.Primitives;
using Rasm.UI.Hosting;
using Rasm.UI.Layout;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.UI.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MountFixtures {

    // --- [HOSTS]

    private const string Font = "assets/fonts/perso-arabic/naskh/Mansub/Mansub-Regular.ttf";
    private const float Pitch = 24f;

    private static SKTypeface Typeface { get; } = LoadTypeface();
    internal static Shaping Shaping { get; } = new([Typeface]);
    internal static SKImageInfo Format { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());
    internal static CultureInfo Persian { get; } = CultureInfo.GetCultureInfo("fa-IR");
    internal static CultureInfo English { get; } = CultureInfo.GetCultureInfo("en-US");
    internal static StyleSheet Spacious { get; } = StyleSheet.Base.Combine(new(HashMap((StyleRole.ListRow, new ViewStyle { Metrics = HashMap((Metric.Gap, 8f), (Metric.Inset, 6f)) }))));

    private static Theme Theme { get; } =
        Theme.Validated(new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")), new TextFace { Family = Typeface.FamilyName }, 13f).ThrowIfFail();

    internal static CultureInfo Culture(TextCorpus script)
        => script switch {
            TextCorpus.Latin => English,
            TextCorpus.PersoArabic or TextCorpus.MixedBidi => Persian,
        };

    internal static Host Host(int rows, CultureInfo culture) => new(new SKSize(1_024f, rows * Pitch), Theme, Visibility.Active, StyleRole.Window, culture);

    internal static Mount Mounted(int rows, TextCorpus script) => Mount.Create(Host(rows, Culture(script)), StyleSheet.Base, List(rows, script), Shaping).ThrowIfFail();

    private static SKTypeface LoadTypeface() {
        string path = FindFont(new DirectoryInfo(AppContext.BaseDirectory)) ?? FindFont(new DirectoryInfo(Environment.CurrentDirectory))
            ?? throw new FileNotFoundException("Running the UI benchmark requires the font from the assets submodule.", Font);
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
        Seq<int> indices = toSeq(Range(0, rows));
        Seq<Key> keys = indices.Map(static Key (index) => new Key.Ordinal((uint)index)).Strict();
        return new Part.Choice(keys, keys.Head, static _ => IO.pure(unit)).Drawn(
            indices.Map(View (index) => new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text([ProceduralFixtures.CreateTextCorpus(32, script, (uint)index + (changed > 0 && index % (rows / changed) is 0 ? 10_001u : 1u))]) { MaxLines = 1, Width = Sizing.Grow.Unit },
                new View.Text([string.Create(CultureInfo.InvariantCulture, $"{index * 17 % 100}%")]) { Role = StyleRole.Caption, MaxLines = 1 },
            ])).Strict(),
            static members => new View.Flex(PhysicalAxis.Vertical, members));
    }

    internal static SKRect Row(Mount mount, uint index)
        => mount.Scene.Order.Find(layout => layout.View.Key == Some<Key>(new Key.Ordinal(index))).Bind(layout => mount.Scene.Bounds(layout.Path))
            .IfNone(static () => throw new InvalidOperationException("Row is missing from the scene."));

    // --- [ORACLES]

    internal static ulong Digest(string label, Mount mount)
        => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan([.. mount.Scene.Order.Map(static layout => layout.Frame), .. mount.Output.Damage]));

    internal static ulong Digest(string label, SKPixmap pixels) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(pixels.GetPixelSpan()));
}
