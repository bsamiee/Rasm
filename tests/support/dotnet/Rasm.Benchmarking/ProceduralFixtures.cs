using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.IO;

namespace Rasm.Benchmarking;

// --- [TYPES] ---------------------------------------------------------------------------

public enum TextCorpus {
    Latin = 0,
    PersoArabic = 1,
    MixedBidi = 2,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NoisyAovBuffers(int Width, int Height, ImmutableArray<Vector4> Color, ImmutableArray<Vector4> Albedo, ImmutableArray<Vector4> Normal);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ProceduralFixtures {

    // --- [CONSTANTS]

    public const uint DefaultSeed = 42u;

    public static RecyclableMemoryStreamManager Streams { get; } = new();

    public static T Required<T>(T? value, [CallerArgumentExpression(nameof(value))] string name = "") where T : class =>
        value ?? throw new InvalidOperationException($"Benchmark fixture {name} has not been initialized.");

    private static readonly string[] s_latinWords = [
        "architecture", "elevation", "cantilever", "colonnade", "truss", "masonry", "pavilion", "fenestration",
        "section", "cladding", "daylight", "acoustic", "timber", "vault", "plan", "isometric",
    ];

    private static readonly string[] s_persoArabicWords = [
        "معماری", "قوس", "طاق\u200Cبندی", "رواق", "گنبد", "مقرنس", "کاشی\u200Cکاری", "نورگیر",
        "ایوان", "حیاط", "ستون", "پلان", "برش", "نما", "طراحی", "هندسه",
    ];

    // --- [IMAGES]

    public static Vector4[] CreateHdrPlate(int width, int height, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        Vector4[] pixels = GC.AllocateUninitializedArray<Vector4>(width * height);
        DeterministicLcg rng = new(seed);
        float invW = 1f / float.Max(1, width - 1);
        float invH = 1f / float.Max(1, height - 1);
        for (int y = 0; y < height; y++) {
            float fy = y * invH;
            int row = y * width;
            for (int x = 0; x < width; x++) {
                float fx = x * invW;
                (float jitter, rng) = rng.NextSingle();
                float specular = (x % 37 is 0 && y % 29 is 0) ? 4.5f : 0f;
                pixels[row + x] = new Vector4(
                    (fx * 1.4f) + (jitter * 0.08f) + specular,
                    (fy * 1.1f) + (float.Sin((fx + fy) * float.Pi) * 0.35f) + (jitter * 0.06f),
                    ((1f - fx) * 0.9f) + (fy * 0.5f) + (jitter * 0.05f),
                    0.25f + (0.75f * ((x + y) % 8 / 7f)));
            }
        }
        return pixels;
    }

    public static NoisyAovBuffers CreateNoisyAovSet(int width, int height, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(width);
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(height);
        int count = width * height;
        Vector4[] color = GC.AllocateUninitializedArray<Vector4>(count);
        Vector4[] albedo = GC.AllocateUninitializedArray<Vector4>(count);
        Vector4[] normal = GC.AllocateUninitializedArray<Vector4>(count);
        DeterministicLcg rng = new(seed);
        for (int y = 0; y < height; y++) {
            int row = y * width;
            for (int x = 0; x < width; x++) {
                bool leftHalf = x < width / 2;
                (float n1, rng) = rng.NextSingle();
                (float n2, rng) = rng.NextSingle();
                float noise = (n1 - n2) * 0.75f;
                Vector3 baseLight = leftHalf ? new Vector3(1.4f, 2.6f, 3.8f) : new Vector3(6.2f, 2.1f, 1.3f);
                color[row + x] = new Vector4(Vector3.Max(Vector3.Zero, baseLight + new Vector3(noise, -0.5f * noise, 0.7f * noise)), 1f);
                albedo[row + x] = leftHalf ? new Vector4(0.28f, 0.62f, 0.84f, 1f) : new Vector4(0.86f, 0.27f, 0.36f, 1f);
                normal[row + x] = leftHalf ? new Vector4(0f, 0f, 1f, 1f) : new Vector4(0.6f, 0f, 0.8f, 1f);
            }
        }
        return new NoisyAovBuffers(
            width,
            height,
            ImmutableCollectionsMarshal.AsImmutableArray(color),
            ImmutableCollectionsMarshal.AsImmutableArray(albedo),
            ImmutableCollectionsMarshal.AsImmutableArray(normal));
    }

    // --- [LUTS]

    public static byte[] CreateCubeLutBytes(int edge) {
        ArgumentOutOfRangeException.ThrowIfLessThan(edge, 2);
        StringBuilder builder = new(edge * edge * edge * 30);
        _ = builder.Append(CultureInfo.InvariantCulture, $"TITLE \"RasmBenchmark_{edge}\"\nLUT_3D_SIZE {edge}\nDOMAIN_MIN 0.0 0.0 0.0\nDOMAIN_MAX 1.0 1.0 1.0\n");
        float scale = 1f / (edge - 1);
        IEnumerable<string> rows = from b in Enumerable.Range(0, edge)
                                   let fb = b * scale
                                   from g in Enumerable.Range(0, edge)
                                   let fg = g * scale
                                   from r in Enumerable.Range(0, edge)
                                   let fr = r * scale
                                   let outR = float.Clamp((fr * 0.92f) + (fg * 0.06f) + (fb * 0.02f), 0f, 1f)
                                   let outG = float.Clamp((fr * 0.03f) + (fg * 0.94f) + (fb * 0.03f), 0f, 1f)
                                   let outB = float.Clamp((fr * 0.02f) + (fg * 0.05f) + (fb * 0.93f), 0f, 1f)
                                   select string.Create(CultureInfo.InvariantCulture, $"{outR:F6} {outG:F6} {outB:F6}\n");
        _ = builder.AppendJoin("", rows);
        return Encoding.UTF8.GetBytes(builder.ToString());
    }

    public static byte[] CreateSpi1dLutBytes(int length) {
        ArgumentOutOfRangeException.ThrowIfLessThan(length, 2);
        StringBuilder builder = new(length * 32);
        _ = builder.Append(CultureInfo.InvariantCulture, $"Version 1\nFrom 0.0 1.0\nLength {length}\nComponents 3\n{{\n");
        float scale = 1f / (length - 1);
        IEnumerable<string> rows = Enumerable.Range(0, length)
            .Select(index => float.Pow(index * scale, 1f / 2.2f))
            .Select(static y => string.Create(CultureInfo.InvariantCulture, $"  {y:F6} {y:F6} {y:F6}\n"));
        _ = builder.AppendJoin("", rows);
        _ = builder.Append("}\n");
        return Encoding.UTF8.GetBytes(builder.ToString());
    }

    // --- [TEXT]

    public static string CreateTextCorpus(int targetCharacters, TextCorpus corpus, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(targetCharacters);
        return string.Concat(LanguageExt.List.unfold((new DeterministicLcg(seed), 0, targetCharacters), (rng, wordCount, remaining) => {
            if (remaining is <= 0)
                return Option<(string, DeterministicLcg, int, int)>.None;
            string[] vocabulary = corpus switch {
                TextCorpus.Latin => s_latinWords,
                TextCorpus.PersoArabic => s_persoArabicWords,
                TextCorpus.MixedBidi => wordCount % 3 is 1 ? s_persoArabicWords : s_latinWords,
            };
            (int index, DeterministicLcg next) = rng.NextInt(0, vocabulary.Length);
            string prefix = wordCount is 0 ? "" : wordCount % 12 is 0 ? ". " : " ";
            string word = prefix + vocabulary[index];
            return Some((word, next, wordCount + 1, remaining - word.Length));
        }));
    }

    // --- [VECTOR]

    public static string CreateArchitecturalSvg(int elementCount, uint seed = DefaultSeed) {
        ArgumentOutOfRangeException.ThrowIfNegativeOrZero(elementCount);
        (ImmutableArray<string> elements, _) = new DeterministicLcg(seed).Generate(elementCount, static (rng, index) => {
            (double x, DeterministicLcg s1) = rng.NextRange(16d, 960d);
            (double y, DeterministicLcg s2) = s1.NextRange(16d, 960d);
            (double w, DeterministicLcg s3) = s2.NextRange(8d, 72d);
            (double h, DeterministicLcg next) = s3.NextRange(8d, 72d);
            string element = (index % 3) switch {
                0 => string.Create(CultureInfo.InvariantCulture, $"<rect x=\"{x:F1}\" y=\"{y:F1}\" width=\"{w:F1}\" height=\"{h:F1}\" rx=\"4\" fill=\"none\" stroke=\"#1f2937\" stroke-width=\"1.5\"/>"),
                1 => string.Create(CultureInfo.InvariantCulture, $"<circle cx=\"{x:F1}\" cy=\"{y:F1}\" r=\"{w * 0.4d:F1}\" fill=\"#3b82f6\" fill-opacity=\"0.25\" stroke=\"#1d4ed8\" stroke-width=\"1\"/>"),
                _ => string.Create(CultureInfo.InvariantCulture, $"<path d=\"M {x:F1} {y:F1} C {x + w:F1} {y - h:F1}, {x + (w * 1.5d):F1} {y + h:F1}, {x + (w * 2d):F1} {y:F1}\" fill=\"none\" stroke=\"#0f766e\" stroke-width=\"1.25\"/>"),
            };
            return (element, next);
        });
        return "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1024 1024\" width=\"1024\" height=\"1024\">" + string.Concat(elements) + "</svg>";
    }
}
