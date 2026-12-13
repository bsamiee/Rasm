using System.Globalization;
using Microsoft.IO;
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

    private const string Font = "Rasm.UI.Benchmarks.Mansub-Regular.ttf";
    private const float Pitch = 24f;

    internal static SKTypeface Typeface { get; } = Embedded();
    internal static Shaping Shaping { get; } = new([Typeface]);
    internal static SKImageInfo Format { get; } = new(0, 0, SKColorType.Rgba8888, SKAlphaType.Premul, SKColorSpace.CreateSrgb());
    internal static CultureInfo Persian { get; } = CultureInfo.GetCultureInfo("fa-IR");
    internal static CultureInfo English { get; } = CultureInfo.GetCultureInfo("en-US");
    internal static StyleSheet Spacious { get; } = StyleSheet.Base.Combine(new(HashMap((StyleRole.ListRow, new ViewStyle { Metrics = HashMap((Metric.Gap, 8f), (Metric.Inset, 6f)) }))));

    private static Theme Theme { get; } =
        Theme.Validated(new Seeds(new Unicolour("#FFFFFF"), new Unicolour("#111111"), new Unicolour("#005FCC")), new TextFace { Family = "Mansub" }, 13f).ThrowIfFail();

    internal static CultureInfo Culture(TextCorpus script) =>
        script switch {
            TextCorpus.Latin => English,
            TextCorpus.PersoArabic or TextCorpus.MixedBidi => Persian,
        };

    internal static Host Host(int rows, CultureInfo culture) => new(new SKSize(1_024f, rows * Pitch), Theme, Visibility.Active, StyleRole.Window, culture);

    internal static Mount Mounted(int rows, TextCorpus script) => Mount.Create(Host(rows, Culture(script)), StyleSheet.Base, List(rows, script), Shaping).ThrowIfFail();

    private static SKTypeface Embedded() {
        using Stream font = typeof(MountFixtures).Assembly.GetManifestResourceStream(Font) ?? throw new InvalidDataException($"Embedded font {Font} is missing.");
        return SKTypeface.FromStream(font) ?? throw new InvalidDataException($"Embedded font {Font} is unreadable.");
    }

    // --- [VIEWS]

    internal static View List(int rows, TextCorpus script, int changed = 0) {
        Seq<int> indices = toSeq(Range(0, rows));
        Seq<Key> keys = indices.Map(Key (index) => new Key.Ordinal((uint)index)).Strict();
        return new Part.Choice(keys, keys.Head, static _ => IO.pure(unit)).Drawn(
            indices.Map(View (index) => new View.Flex(PhysicalAxis.Horizontal, [
                new View.Text([ProceduralFixtures.CreateTextCorpus(32, script, (uint)index + (changed > 0 && index % (rows / changed) is 0 ? 10_001u : 1u))]) { MaxLines = 1, Width = Sizing.Grow.Unit },
                new View.Text([string.Create(CultureInfo.InvariantCulture, $"{index * 17 % 100}%")]) { Role = StyleRole.Caption, MaxLines = 1 },
            ])).Strict(),
            static members => new View.Flex(PhysicalAxis.Vertical, members));
    }

    internal static SKRect Row(Mount mount, uint index) =>
        mount.Scene.Order.Find(layout => layout.View.Key == Some<Key>(new Key.Ordinal(index))).Bind(layout => mount.Scene.Bounds(layout.Path))
            .IfNone(static () => throw new InvalidOperationException("Row is missing from the scene."));

    // --- [ORACLES]

    internal static ulong Digest(string label, Mount mount) =>
        DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<SKRect>([.. mount.Scene.Order.Map(static layout => layout.Frame), .. mount.Output.Damage]));

    internal static ulong Digest(string label, SKPixmap pixels) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan(pixels.GetPixelSpan()));

    // --- [STREAMS]

    extension(RecyclableMemoryStream stream) {
        internal long Rewritten(Func<Stream, IO<Unit>> write) {
            stream.Position = 0L;
            stream.SetLength(0L);
            write(stream).Run();
            return stream.Length;
        }

        internal ulong Digest(string label) => DigestValidator.RequireNonZeroDigest(label, DigestValidator.HashSpan<byte>(stream.GetBuffer().AsSpan(0, (int)stream.Length)));
    }
}
